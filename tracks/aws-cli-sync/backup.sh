#!/usr/bin/env bash
#
# tracks/aws-cli-sync/backup.sh — reference implementation.
#
# Backs up a small app to the versioned + Object-Locked S3 bucket created by
# infra/bucket-setup.sh (or infra/bucket.cfn.yaml):
#
#   1. Dump the database         (sqlite3 .backup, or pg_dump for Postgres)
#   2. Sync uploads/ to S3       (stable prefix; versioning carries history)
#   3. Write manifest.json       (sizes + sha256 + row counts + S3 VersionIds)
#   4. Upload dump + manifest    (deterministic key: backups/{date}/{db}-{ts}.dump)
#
# Idempotent: re-running creates a NEW timestamped backup (never clobbers an
# existing one), and the uploads/ sync only transfers changed files.
#
# Usage:
#   ./backup.sh --bucket BUCKET [options]
#
# Options:
#   --bucket NAME       Target S3 bucket (required)
#   --db PATH           SQLite DB file            (default ../../sample-app/app.db)
#   --uploads PATH      uploads/ directory        (default ../../sample-app/uploads)
#   --db-name NAME      Name used in the key      (default: basename of --db, sans ext)
#   --pg-service NAME   Use Postgres: NAME is an entry in pg_service.conf (PGSERVICE)
#   --postgres          Use Postgres with PGHOST/PGUSER/PGDATABASE from the environment
#                       Put the password in a PGPASSFILE. Never pass it in a URL.
#   --dry-run           Do everything locally, skip all S3 calls
#   --help
#
# Examples:
#   ./backup.sh --bucket amzn-s3-demo-backup-bucket
#   ./backup.sh --bucket amzn-s3-demo-backup-bucket --dry-run
#   PGPASSFILE=~/.pgpass ./backup.sh --bucket amzn-s3-demo-backup-bucket --pg-service app-prod
#
# See README.md in this directory for an explanation of every AWS call.

set -euo pipefail

# --------------------------------------------------------------------------
# Defaults + argument parsing
# --------------------------------------------------------------------------
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${HERE}/../.." && pwd)"

BUCKET=""
DB_PATH="${REPO_ROOT}/sample-app/app.db"
UPLOADS_DIR="${REPO_ROOT}/sample-app/uploads"
DB_NAME=""
PG_MODE=0
DRY_RUN=0
REGION="${AWS_REGION:-us-east-1}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bucket)   BUCKET="${2:?}"; shift 2 ;;
    --db)       DB_PATH="${2:?}"; shift 2 ;;
    --uploads)  UPLOADS_DIR="${2:?}"; shift 2 ;;
    --db-name)  DB_NAME="${2:?}"; shift 2 ;;
    --pg-service)  export PGSERVICE="${2:?}"; PG_MODE=1; shift 2 ;;
    --postgres)  PG_MODE=1; shift ;;
    --dry-run)  DRY_RUN=1; shift ;;
    --help|-h)  sed -n '2,42p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
done

if [[ ${DRY_RUN} -eq 0 && -z "${BUCKET}" ]]; then
  echo "ERROR: --bucket is required (or use --dry-run)" >&2; exit 2
fi

# --------------------------------------------------------------------------
# Portable helpers.
# WHY: a published sample must run on macOS and Linux. `stat` and the sha256
# tool differ between them, so detect once instead of assuming.
#   macOS/BSD: stat -f%z   +  shasum -a 256
#   Linux/GNU: stat -c%s   +  sha256sum
# --------------------------------------------------------------------------
# sql_ident NAME: NAME with each " doubled, for use inside a double-quoted SQL identifier.
sql_ident() { printf '%s' "$1" | sed 's/"/""/g'; }
file_size() {
  stat -f%z "$1" 2>/dev/null || stat -c%s "$1"
}

if command -v sha256sum >/dev/null 2>&1; then
  sha256_of() { sha256sum "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
  sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }
else
  echo "ERROR: need sha256sum or shasum on PATH" >&2; exit 1
fi

# A relative --uploads path breaks the manifest step, which runs from inside
# the directory. Resolve it once, here.
if [[ -d "${UPLOADS_DIR}" ]]; then UPLOADS_DIR="$(cd "${UPLOADS_DIR}" && pwd)"; fi

need() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: missing required tool: $1" >&2; exit 1; }; }
need jq
[[ ${DRY_RUN} -eq 1 ]] || need aws

# --------------------------------------------------------------------------
# Deterministic key naming.
#   backups/{date}/{db-name}-{timestamp}.dump
#   backups/{date}/{db-name}-{timestamp}.manifest.json
# UTC throughout so keys sort chronologically regardless of host timezone —
# restore-verify relies on lexical sort to find "newest" and "one older".
# --------------------------------------------------------------------------
DATE_UTC="$(date -u +%F)"                 # 2026-09-28
STAMP_UTC="$(date -u +%Y%m%dT%H%M%SZ)"    # 20260928T170609Z

if [[ ${PG_MODE} -eq 1 ]]; then
  : "${DB_NAME:=postgres}"
else
  [[ -f "${DB_PATH}" ]] || { echo "ERROR: DB not found: ${DB_PATH}" >&2; exit 1; }
  if [[ -z "${DB_NAME}" ]]; then
    DB_NAME="$(basename "${DB_PATH}")"; DB_NAME="${DB_NAME%.*}"
  fi
fi

STEM="${DB_NAME}-${STAMP_UTC}"
DUMP_KEY="backups/${DATE_UTC}/${STEM}.dump"
MANIFEST_KEY="backups/${DATE_UTC}/${STEM}.manifest.json"
UPLOADS_PREFIX="uploads/"     # STABLE prefix — see README "Why a stable prefix"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/backup.XXXXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
DUMP_FILE="${WORK}/${STEM}.dump"
MANIFEST_FILE="${WORK}/${STEM}.manifest.json"

echo "backup: db-name=${DB_NAME} stem=${STEM} bucket=${BUCKET:-<dry-run>} region=${REGION}"

# --------------------------------------------------------------------------
# STEP 1 — Dump the database.
#
# SQLite: `sqlite3 <db> ".backup <out>"` uses SQLite's ONLINE BACKUP API.
#   WHY NOT `cp`: copying a live SQLite file can capture a torn, mid-write
#   state (pages written out of order, or a WAL that isn't checkpointed),
#   producing a dump that restores to a corrupt DB. `.backup` takes a
#   transactionally consistent snapshot while the app keeps running.
#
# Postgres: `pg_dump` produces a consistent logical dump in one transaction.
# --------------------------------------------------------------------------
echo "==> [1/4] dump database"
if [[ ${PG_MODE} -eq 1 ]]; then
  need pg_dump; need pg_restore
  # The connection comes from libpq, not from the command line: PGSERVICE
  # (--pg-service), or PGHOST/PGUSER/PGDATABASE, with the password in a
  # PGPASSFILE. A URL passed as an argument shows up in `ps` and shell history.
  pg_dump --format=custom --file="${DUMP_FILE}"
  # Per-table row counts, read out of the dump itself. A live COUNT(*) after the
  # dump can disagree with it if the app wrote in between, which would make the
  # drill alarm on a good backup. `pg_restore --data-only --file=-` prints the
  # dump as SQL without connecting to a server; each table is one COPY block, one
  # row per line, ending at `\.`.
  ROW_COUNTS_JSON="$(
    pg_restore --data-only --file=- "${DUMP_FILE}" \
    | awk '
        /^COPY / { t=$0; sub(/^COPY /,"",t); sub(/ (\(.*\) )?FROM stdin;$/,"",t); gsub(/"/,"",t); n[t]=0; copying=1; next }
        copying && /^\\\.$/ { copying=0; next }
        copying { n[t]++ }
        END { for (k in n) printf "%s\t%d\n", k, n[k] }' \
    | jq -R -s 'split("\n") | map(select(length>0) | split("\t")) | map({(.[0]): (.[1]|tonumber)}) | add // {}'
  )"
else
  need sqlite3
  # .timeout makes sqlite3 wait up to 10 s for a writer instead of failing at
  # once with "database is locked".
  sqlite3 -cmd ".timeout 10000" "${DB_PATH}" ".backup '${DUMP_FILE}'"
  # Integrity-check the DUMP (not the source) — catches a bad dump immediately
  # rather than at restore time, which is the whole point of this cookbook.
  CHECK="$(sqlite3 "${DUMP_FILE}" 'PRAGMA integrity_check;' | head -1)"
  [[ "${CHECK}" == "ok" ]] || { echo "ERROR: dump failed integrity_check: ${CHECK}" >&2; exit 1; }

  # Record per-table row counts so restore-verify can assert them later.
  ROW_COUNTS_JSON="$(
    sqlite3 "${DUMP_FILE}" "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';" \
    | while read -r t; do
        [[ -n "$t" ]] || continue
        n="$(sqlite3 "${DUMP_FILE}" "SELECT COUNT(*) FROM \"$(sql_ident "$t")\";")"
        jq -n --arg t "$t" --argjson n "$n" '{($t): $n}'
      done | jq -s 'add // {}'
  )"
fi
DUMP_SIZE="$(file_size "${DUMP_FILE}")"
DUMP_SHA="$(sha256_of "${DUMP_FILE}")"
echo "    dump: ${DUMP_SIZE} bytes  sha256=${DUMP_SHA:0:16}…"

# --------------------------------------------------------------------------
# STEP 2 — Sync uploads/ to S3.
#
# `aws s3 sync <dir> s3://bucket/uploads/`
#   Uploads only files that are new or changed (compares size + mtime), so a
#   nightly run over an unchanged uploads/ dir transfers nothing.
#
# WHY A STABLE PREFIX (not a per-backup timestamped one):
#   Versioning is already ON. Overwriting a file here creates a NEW current
#   version and pushes the previous bytes to NONCURRENT — which is precisely
#   what the bucket's lifecycle rule tiers to Deep Archive after 30 days. A
#   timestamped prefix per run would re-upload every file nightly and would
#   never produce noncurrent versions, defeating both sync and the lifecycle.
#
#   NOTE: we deliberately do NOT pass --delete. Deleting from the backup
#   because a file vanished locally would let a local mistake erase history.
# --------------------------------------------------------------------------
echo "==> [2/4] sync uploads/"
UPLOAD_FILES_JSON='[]'
if [[ -d "${UPLOADS_DIR}" ]]; then
  if [[ ${DRY_RUN} -eq 0 ]]; then
    aws s3 sync "${UPLOADS_DIR}" "s3://${BUCKET}/${UPLOADS_PREFIX}" --only-show-errors
  else
    echo "    (dry-run) would sync ${UPLOADS_DIR} -> s3://<bucket>/${UPLOADS_PREFIX}"
  fi

  # Build the manifest entry for each upload file: relative path, size, sha256,
  # and (when not dry-run) the S3 VersionId of the version we just wrote.
  #
  # `aws s3api head-object --query VersionId` — cheap metadata read that pins
  # WHICH version belongs to this backup, so restore-verify can fetch exactly
  # that one even after the file is overwritten many times later.
  UPLOAD_FILES_JSON="$(
    cd "${UPLOADS_DIR}" && find . -type f ! -name '.DS_Store' -print0 | sort -z | while IFS= read -r -d '' rel; do
      rel="${rel#./}"
      [[ -n "$rel" ]] || continue
      sz="$(file_size "${UPLOADS_DIR}/${rel}")"
      sh="$(sha256_of "${UPLOADS_DIR}/${rel}")"
      vid="null"
      if [[ ${DRY_RUN} -eq 0 ]]; then
        # A failed head-object must stop the backup. Recording a null VersionId
        # would make the drill report a false mismatch later.
        if ! v="$(aws s3api head-object --bucket "${BUCKET}" --key "${UPLOADS_PREFIX}${rel}" \
                    --query 'VersionId' --output text 2>&1)" || [[ -z "$v" || "$v" == "None" ]]; then
          echo "ERROR: cannot read the VersionId of ${UPLOADS_PREFIX}${rel}: ${v}" >&2
          echo "       Is versioning enabled on the bucket?" >&2
          exit 1
        fi
        vid="$(jq -n --arg v "$v" '$v')"
      fi
      jq -n --arg p "$rel" --argjson s "$sz" --arg h "$sh" --argjson v "$vid" \
        '{path:$p, size:$s, sha256:$h, s3_version_id:$v}'
    done | jq -s '.'
  )"
else
  echo "    no uploads dir at ${UPLOADS_DIR} — skipping"
fi
UPLOAD_COUNT="$(printf '%s' "${UPLOAD_FILES_JSON}" | jq 'length')"
echo "    uploads tracked: ${UPLOAD_COUNT}"

# --------------------------------------------------------------------------
# STEP 3 — Write manifest.json.
#
# The manifest is the INDEPENDENT SOURCE OF TRUTH the restore drill verifies
# against. Without it, "the file downloaded" is all you can check; with it you
# can assert the bytes are identical (sha256) and the data is complete
# (row counts, file list).
# --------------------------------------------------------------------------
echo "==> [3/4] write manifest"
jq -n \
  --arg schema "app-backups-on-s3/manifest@1" \
  --arg created_at "$(date -u +%FT%TZ)" \
  --arg db_name "${DB_NAME}" \
  --arg db_engine "$([[ ${PG_MODE} -eq 1 ]] && echo postgres || echo sqlite)" \
  --arg dump_key "${DUMP_KEY}" \
  --arg dump_sha "${DUMP_SHA}" \
  --argjson dump_size "${DUMP_SIZE}" \
  --arg uploads_prefix "${UPLOADS_PREFIX}" \
  --argjson row_counts "${ROW_COUNTS_JSON}" \
  --argjson uploads "${UPLOAD_FILES_JSON}" \
  '{
     schema: $schema,
     created_at: $created_at,
     db: { name: $db_name, engine: $db_engine, row_counts: $row_counts },
     dump: { key: $dump_key, size: $dump_size, sha256: $dump_sha },
     uploads: { prefix: $uploads_prefix, files: $uploads }
   }' > "${MANIFEST_FILE}"
echo "    manifest: $(file_size "${MANIFEST_FILE}") bytes"

# --------------------------------------------------------------------------
# STEP 4 — Upload dump + manifest.
#
# `aws s3 cp FILE s3://B/K --checksum-algorithm SHA256`
#   Chosen over `aws s3api put-object` because put-object is limited to 5 GiB,
#   so a large pg_dump would fail. `s3 cp` switches to multipart on its own. It
#   prints no VersionId, so a head-object read-back follows, which also makes
#   the write auditable.
#
#   We do NOT pass --server-side-encryption or any object-lock flags: the
#   bucket's DEFAULT encryption (SSE-S3) and DEFAULT Object Lock retention
#   (GOVERNANCE) apply automatically. That was verified live — an object
#   written with no such flags came back with SSE=AES256 and a GOVERNANCE
#   retain-until date. Keeping the flags out of the script means the bucket
#   policy stays the single source of truth.
#
#   --checksum-algorithm SHA256 asks S3 to verify the upload end-to-end, so a
#   corrupted transfer is rejected at write time rather than discovered during
#   a restore. Uploads to an Object Lock bucket need a checksum header anyway.
# --------------------------------------------------------------------------
echo "==> [4/4] upload dump + manifest"
if [[ ${DRY_RUN} -eq 1 ]]; then
  echo "    (dry-run) would put s3://<bucket>/${DUMP_KEY}"
  echo "    (dry-run) would put s3://<bucket>/${MANIFEST_KEY}"
  cp "${MANIFEST_FILE}" "${WORK}/last-dry-run-manifest.json"   # inside $WORK, removed on exit
  echo
  echo "--- manifest (dry run) ---"
  cat "${MANIFEST_FILE}"
  echo
  echo "OK: dry run complete (no S3 calls made)"
  exit 0
fi

upload_file() {  # upload_file FILE KEY [CONTENT_TYPE]
  aws s3 cp "$1" "s3://${BUCKET}/$2" --checksum-algorithm SHA256 --only-show-errors \
    ${3:+--content-type "$3"}
  # `s3 cp` prints nothing on success, so read back what was written.
  aws s3api head-object --bucket "${BUCKET}" --key "$2" \
    --query '{VersionId:VersionId,SSE:ServerSideEncryption}' --output json
}

upload_file "${DUMP_FILE}" "${DUMP_KEY}"
upload_file "${MANIFEST_FILE}" "${MANIFEST_KEY}" application/json

echo
echo "OK: backup complete"
echo "   dump     : s3://${BUCKET}/${DUMP_KEY}"
echo "   manifest : s3://${BUCKET}/${MANIFEST_KEY}"
echo "   uploads  : s3://${BUCKET}/${UPLOADS_PREFIX} (${UPLOAD_COUNT} files tracked)"
echo
echo "Verify the drill can read it back:"
echo "   ./restore-verify.sh --bucket ${BUCKET}"
