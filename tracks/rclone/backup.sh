#!/usr/bin/env bash
#
# tracks/rclone/backup.sh — the rclone port of the reference implementation.
#
# Behavior is IDENTICAL to tracks/aws-cli-sync/backup.sh: same dump, same
# manifest schema (app-backups-on-s3/manifest@1), same deterministic keys,
# against the same dump-track bucket. Only the transfer tool changes.
#
# What differs is noted inline and in README.md — chiefly that rclone's `sync`
# is destructive at the destination by design, and that rclone does not return
# S3 VersionIds, so we ask the AWS CLI for those.
#
# Usage:
#   ./backup.sh --bucket BUCKET [--remote NAME] [options]
#
# Options:
#   --bucket NAME     Target S3 bucket (required unless --dry-run)
#   --remote NAME     rclone remote name (default: auto-created ephemeral :s3:)
#   --db PATH         SQLite DB file       (default ../../sample-app/app.db)
#   --uploads PATH    uploads/ directory   (default ../../sample-app/uploads)
#   --db-name NAME    Name used in the key (default: basename of --db, sans ext)
#   --pg-service NAME Use Postgres: NAME is an entry in pg_service.conf (PGSERVICE)
#   --postgres        Use Postgres with PGHOST/PGUSER/PGDATABASE from the environment
#                     Put the password in a PGPASSFILE. Never pass it in a URL.
#   --dry-run         Do everything locally, skip all remote calls
#   --help
#
# rclone remote: if --remote is omitted this script uses rclone's on-the-fly
# backend syntax (:s3:) with env-var config, so no rclone.conf edit is needed
# and it picks up your existing AWS credentials/profile.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${HERE}/../.." && pwd)"

BUCKET=""
REMOTE=""
DB_PATH="${REPO_ROOT}/sample-app/app.db"
UPLOADS_DIR="${REPO_ROOT}/sample-app/uploads"
DB_NAME=""
PG_MODE=0
DRY_RUN=0
REGION="${AWS_REGION:-us-east-1}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bucket)   BUCKET="${2:?}"; shift 2 ;;
    --remote)   REMOTE="${2:?}"; shift 2 ;;
    --db)       DB_PATH="${2:?}"; shift 2 ;;
    --uploads)  UPLOADS_DIR="${2:?}"; shift 2 ;;
    --db-name)  DB_NAME="${2:?}"; shift 2 ;;
    --pg-service)  export PGSERVICE="${2:?}"; PG_MODE=1; shift 2 ;;
    --postgres)  PG_MODE=1; shift ;;
    --dry-run)  DRY_RUN=1; shift ;;
    --help|-h)  sed -n '2,34p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
done

if [[ ${DRY_RUN} -eq 0 && -z "${BUCKET}" ]]; then
  echo "ERROR: --bucket is required (or use --dry-run)" >&2; exit 2
fi

# sql_ident NAME: NAME with each " doubled, for use inside a double-quoted SQL identifier.
sql_ident() { printf '%s' "$1" | sed 's/"/""/g'; }
file_size() { stat -f%z "$1" 2>/dev/null || stat -c%s "$1"; }
if command -v sha256sum >/dev/null 2>&1; then
  sha256_of() { sha256sum "$1" | awk '{print $1}'; }
else
  sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }
fi
# A relative --uploads path breaks the manifest step, which runs from inside
# the directory. Resolve it once, here.
if [[ -d "${UPLOADS_DIR}" ]]; then UPLOADS_DIR="$(cd "${UPLOADS_DIR}" && pwd)"; fi

need() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: missing required tool: $1" >&2; exit 1; }; }
need jq
if [[ ${DRY_RUN} -eq 0 ]]; then need rclone; need aws; fi

# --------------------------------------------------------------------------
# rclone remote resolution.
#
# `:s3:` is rclone's "connection string / on-the-fly backend" syntax: it builds
# an S3 remote from flags+env instead of requiring an entry in rclone.conf.
# `--s3-provider AWS --s3-env-auth=true` tells rclone to use the standard AWS
# credential chain — so the same AWS_PROFILE that drives the aws-cli-sync track
# works here unchanged.
# --------------------------------------------------------------------------
RCLONE_BASE=(--s3-provider AWS --s3-env-auth=true --s3-region "${REGION}" --config "")
if [[ -n "${REMOTE}" ]]; then
  RPATH="${REMOTE}:${BUCKET}"
  RCLONE_BASE=()     # a configured remote carries its own settings
else
  RPATH=":s3:${BUCKET}"
fi

DATE_UTC="$(date -u +%F)"
STAMP_UTC="$(date -u +%Y%m%dT%H%M%SZ)"

if [[ ${PG_MODE} -eq 1 ]]; then
  : "${DB_NAME:=postgres}"
else
  [[ -f "${DB_PATH}" ]] || { echo "ERROR: DB not found: ${DB_PATH}" >&2; exit 1; }
  if [[ -z "${DB_NAME}" ]]; then DB_NAME="$(basename "${DB_PATH}")"; DB_NAME="${DB_NAME%.*}"; fi
fi

STEM="${DB_NAME}-${STAMP_UTC}"
DUMP_KEY="backups/${DATE_UTC}/${STEM}.dump"
MANIFEST_KEY="backups/${DATE_UTC}/${STEM}.manifest.json"
UPLOADS_PREFIX="uploads/"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/rclone-backup.XXXXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
DUMP_FILE="${WORK}/${STEM}.dump"
MANIFEST_FILE="${WORK}/${STEM}.manifest.json"

echo "backup(rclone): db-name=${DB_NAME} stem=${STEM} bucket=${BUCKET:-<dry-run>}"

# --------------------------------------------------------------------------
# STEP 1 — Dump the database. Identical to the reference track: SQLite's
# ONLINE BACKUP API, never `cp` (a file copy of a live DB can capture a torn
# mid-write state that restores to a corrupt database).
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
  CHECK="$(sqlite3 "${DUMP_FILE}" 'PRAGMA integrity_check;' | head -1)"
  [[ "${CHECK}" == "ok" ]] || { echo "ERROR: dump failed integrity_check: ${CHECK}" >&2; exit 1; }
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
# STEP 2 — Push uploads/ with rclone.
#
# WARN: `rclone sync` DELETES files at the destination that no longer exist at the
#    source. That is its documented purpose, and it is the single biggest
#    footgun when the destination is a backup: one local mistake, one sync, and
#    your backup history is gone.
#
#    We therefore use `rclone copy`, which only adds/updates and never deletes.
#    This matches the aws-cli-sync track, which likewise omits `--delete`.
#    Deleting old data is the bucket's lifecycle policy's job, not the transfer
#    tool's.
#
# `--checksum` makes rclone compare by hash rather than size+mtime, so it skips
#    genuinely-identical files and re-uploads ones whose contents changed even
#    if the timestamp didn't. Slower to scan, more correct for backups.
# --------------------------------------------------------------------------
echo "==> [2/4] copy uploads/ (rclone copy — NOT sync; see README)"
UPLOAD_FILES_JSON='[]'
if [[ -d "${UPLOADS_DIR}" ]]; then
  if [[ ${DRY_RUN} -eq 0 ]]; then
    rclone copy "${UPLOADS_DIR}" "${RPATH}/${UPLOADS_PREFIX}" \
      ${RCLONE_BASE[@]+"${RCLONE_BASE[@]}"} --checksum --no-traverse
  else
    echo "    (dry-run) would rclone copy ${UPLOADS_DIR} -> <bucket>/${UPLOADS_PREFIX}"
  fi

  # rclone does not surface S3 VersionIds, so we read them with the AWS CLI.
  # The manifest needs them to pin WHICH version belonged to this backup —
  # see README "Why the manifest records VersionIds".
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
# STEP 3 — Manifest. Byte-for-byte the same schema as the reference track, so
# either track's restore-verify can read the other's backups.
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
  --arg tool "rclone" \
  '{
     schema: $schema, created_at: $created_at, tool: $tool,
     db: { name: $db_name, engine: $db_engine, row_counts: $row_counts },
     dump: { key: $dump_key, size: $dump_size, sha256: $dump_sha },
     uploads: { prefix: $uploads_prefix, files: $uploads }
   }' > "${MANIFEST_FILE}"
echo "    manifest: $(file_size "${MANIFEST_FILE}") bytes"

# --------------------------------------------------------------------------
# STEP 4 — Upload dump + manifest with rclone.
#
# `rclone copyto` copies a single file to an exact destination key (whereas
# `copy` would place it *inside* a directory-ish prefix). Our keys are exact, so
# copyto is the right verb.
#
# No storage-class or encryption flags: the bucket's default SSE-S3 and default
# Object Lock retention apply automatically. rclone CAN set a storage class via
# --s3-storage-class, and that is exactly what you must NOT do here — writing a
# dump straight to Glacier would defeat the drill. Tiering is the lifecycle
# rule's job, by age.
# --------------------------------------------------------------------------
echo "==> [4/4] upload dump + manifest"
if [[ ${DRY_RUN} -eq 1 ]]; then
  echo "    (dry-run) would copyto <bucket>/${DUMP_KEY}"
  echo "    (dry-run) would copyto <bucket>/${MANIFEST_KEY}"
  echo; echo "--- manifest (dry run) ---"; cat "${MANIFEST_FILE}"; echo
  echo "OK: dry run complete (no remote calls made)"
  exit 0
fi

rclone copyto "${DUMP_FILE}"     "${RPATH}/${DUMP_KEY}"     ${RCLONE_BASE[@]+"${RCLONE_BASE[@]}"} --checksum
rclone copyto "${MANIFEST_FILE}" "${RPATH}/${MANIFEST_KEY}" ${RCLONE_BASE[@]+"${RCLONE_BASE[@]}"} --checksum

echo
echo "OK: backup complete (rclone)"
echo "   dump     : s3://${BUCKET}/${DUMP_KEY}"
echo "   manifest : s3://${BUCKET}/${MANIFEST_KEY}"
echo "   uploads  : s3://${BUCKET}/${UPLOADS_PREFIX} (${UPLOAD_COUNT} files tracked)"
echo
echo "Verify:  ./restore-verify.sh --bucket ${BUCKET}"
