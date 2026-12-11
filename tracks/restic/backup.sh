#!/usr/bin/env bash
#
# tracks/restic/backup.sh — the restic port.
#
# Same OUTCOME as the other tracks (a verifiable, restorable backup of the DB
# plus uploads/), but a genuinely different storage model:
#   - content-addressed, DEDUPLICATED pack files
#   - CLIENT-SIDE ENCRYPTION always on (restic encrypts before upload)
#   - SNAPSHOTS rather than discrete timestamped objects
#
# WARN: DIFFERENT BUCKET. This track points at the restic REPOSITORY bucket from
#    infra/restic-buckets.sh — STANDARD storage, NO Object Lock, NO archive
#    lifecycle — because `restic prune` must DELETE pack files and
#    `restic check`/`restore` must read them randomly and immediately. Pointing
#    restic at the Object-Locked dump-track bucket will eventually wedge it.
#    See docs/restic-immutability-tradeoff.md.
#
# HOW THE DRILL VERIFIES THIS TRACK:
#   restic has no place to put a "sidecar" manifest object — but it backs up
#   FILES, so we write manifest.json to disk and INCLUDE IT IN THE SNAPSHOT.
#   restore-verify.sh then restores the snapshot and runs the SAME four
#   assertions as the other tracks (dump sha256, restore + integrity_check, row
#   counts, uploads checksums). `restic check` is layered on top as a
#   repository-level integrity check that restic gives us for free.
#   => Identical behavior across tracks, plus one extra guarantee.
#
# Usage:
#   ./backup.sh [options]
#
# Options:
#   --repo REPO        restic repository (default: $RESTIC_REPOSITORY)
#   --repo-bucket B    convenience: build an S3 repo URL for bucket B
#   --db PATH          SQLite DB        (default ../../sample-app/app.db)
#   --uploads PATH     uploads/ dir     (default ../../sample-app/uploads)
#   --db-name NAME     name recorded in the manifest
#   --pg-service NAME  use pg_dump; NAME is an entry in pg_service.conf (PGSERVICE)
#   --postgres         use pg_dump with PGHOST/PGUSER/PGDATABASE from the environment
#                      (password in a PGPASSFILE, never in a URL)
#   --tag TAG          extra restic tag (repeatable via comma list)
#   --copy-to ARCHIVE  also `restic copy` this snapshot to a second repo ARCHIVE
#                      (its password: RESTIC_ARCHIVE_PASSWORD_FILE or RESTIC_ARCHIVE_PASSWORD)
#   --forget           run forget+prune after backup (NEVER on a locked repo);
#                      keeps 7 daily, 4 weekly, 6 monthly snapshots
#   --dry-run          local only, no restic/remote calls
#   --help
#
# Password: restic needs one. Set RESTIC_PASSWORD or RESTIC_PASSWORD_FILE.
#   export RESTIC_PASSWORD_FILE=~/.restic-pass    # recommended
# If the repo does not exist yet, this script runs `restic init` for you.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${HERE}/../.." && pwd)"

REPO="${RESTIC_REPOSITORY:-}"
REPO_BUCKET=""
DB_PATH="${REPO_ROOT}/sample-app/app.db"
UPLOADS_DIR="${REPO_ROOT}/sample-app/uploads"
DB_NAME=""
PG_MODE=0
EXTRA_TAG=""
COPY_TO=""
DO_FORGET=0
DRY_RUN=0
REGION="${AWS_REGION:-us-east-1}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)         REPO="${2:?}"; shift 2 ;;
    --repo-bucket)  REPO_BUCKET="${2:?}"; shift 2 ;;
    --db)           DB_PATH="${2:?}"; shift 2 ;;
    --uploads)      UPLOADS_DIR="${2:?}"; shift 2 ;;
    --db-name)      DB_NAME="${2:?}"; shift 2 ;;
    --pg-service)      export PGSERVICE="${2:?}"; PG_MODE=1; shift 2 ;;
    --postgres)  PG_MODE=1; shift ;;
    --tag)          EXTRA_TAG="${2:?}"; shift 2 ;;
    --copy-to)      COPY_TO="${2:?}"; shift 2 ;;
    --forget)       DO_FORGET=1; shift ;;
    --dry-run)      DRY_RUN=1; shift ;;
    --help|-h)      sed -n '2,52p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
done

[[ -n "${REPO_BUCKET}" ]] && REPO="s3:s3.${REGION}.amazonaws.com/${REPO_BUCKET}"
if [[ ${DRY_RUN} -eq 0 && -z "${REPO}" ]]; then
  echo "ERROR: need --repo, --repo-bucket, or RESTIC_REPOSITORY (or use --dry-run)" >&2; exit 2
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

# --copy-to needs the archive password. Check it now, before the primary backup runs,
# so a missing password does not end a backup that already succeeded with exit 2.
if [[ -n "${COPY_TO}" && -z "${RESTIC_ARCHIVE_PASSWORD_FILE:-}" && -z "${RESTIC_ARCHIVE_PASSWORD:-}" ]]; then
  echo "ERROR: --copy-to needs RESTIC_ARCHIVE_PASSWORD_FILE or RESTIC_ARCHIVE_PASSWORD" >&2; exit 2
fi

need() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: missing required tool: $1" >&2; exit 1; }; }
need jq
[[ ${DRY_RUN} -eq 1 ]] || need restic

STAMP_UTC="$(date -u +%Y%m%dT%H%M%SZ)"
if [[ ${PG_MODE} -eq 1 ]]; then
  : "${DB_NAME:=postgres}"
else
  [[ -f "${DB_PATH}" ]] || { echo "ERROR: DB not found: ${DB_PATH}" >&2; exit 1; }
  if [[ -z "${DB_NAME}" ]]; then DB_NAME="$(basename "${DB_PATH}")"; DB_NAME="${DB_NAME%.*}"; fi
fi

# Staging dir: restic snapshots a DIRECTORY, so we assemble exactly what we want
# in the snapshot (dump + manifest + uploads) and back that up. The staged layout
# is also what the drill expects to find when it restores.
#
# The path is FIXED, not a random mktemp name. restic groups snapshots by host and
# path: a new random path per run puts every snapshot in its own group, so
# `forget` would keep all of them, and restic could not use the previous snapshot
# as a parent to skip unchanged files.
STATE_DIR="${APP_BACKUPS_STATE_DIR:-${XDG_STATE_HOME:-${HOME}/.local/state}/app-backups-on-s3}"
STAGE="${STATE_DIR}/restic-stage"
umask 077
mkdir -p "${STATE_DIR}"
# The lock is a directory that holds the owner's PID. If that process is gone (the
# host lost power, or the process was killed with SIGKILL, so the EXIT trap never
# ran), the lock is stale and is removed instead of blocking every later backup.
LOCK="${STATE_DIR}/lock"
if ! mkdir "${LOCK}" 2>/dev/null; then
  lock_pid="$(cat "${LOCK}/pid" 2>/dev/null || true)"
  if [[ "${lock_pid}" =~ ^[0-9]+$ ]] && ! kill -0 "${lock_pid}" 2>/dev/null; then
    echo "removing a stale lock left by process ${lock_pid}, which is no longer running"
    rm -rf "${LOCK}"
    mkdir "${LOCK}" 2>/dev/null || { echo "ERROR: another backup is running (lock: ${LOCK})" >&2; exit 1; }
  else
    echo "ERROR: another backup is running (lock: ${LOCK}${lock_pid:+, pid ${lock_pid}})" >&2; exit 1
  fi
fi
echo "$$" > "${LOCK}/pid"
trap 'rm -rf "${STAGE}" "${LOCK}"' EXIT
rm -rf "${STAGE}"
mkdir -p "${STAGE}/uploads"
DUMP_FILE="${STAGE}/${DB_NAME}.dump"
MANIFEST_FILE="${STAGE}/manifest.json"

echo "backup(restic): db-name=${DB_NAME} stamp=${STAMP_UTC} repo=${REPO:-<dry-run>}"

# --------------------------------------------------------------------------
# STEP 1 — Dump the DB. Identical logic to the other tracks: SQLite's ONLINE
# BACKUP API (never `cp`), integrity-checked, with row counts captured.
# --------------------------------------------------------------------------
echo "==> [1/5] dump database"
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
# STEP 2 — Stage uploads/ into the snapshot tree.
#
# Unlike the S3 tracks there is no "sync to a prefix" here: restic snapshots a
# directory tree wholesale. Dedup means unchanged files cost almost nothing on
# the second and later runs — restic stores each unique chunk once, so a nightly
# full snapshot behaves like an incremental in storage terms.
# --------------------------------------------------------------------------
echo "==> [2/5] stage uploads/"
UPLOAD_FILES_JSON='[]'
if [[ -d "${UPLOADS_DIR}" ]]; then
  # -L/-R style copy without depending on GNU cp flags
  (cd "${UPLOADS_DIR}" && find . -type f ! -name '.DS_Store' -print0 \
    | while IFS= read -r -d '' f; do
        mkdir -p "${STAGE}/uploads/$(dirname "$f")"
        cp "$f" "${STAGE}/uploads/$f"
      done)
  UPLOAD_FILES_JSON="$(
    cd "${STAGE}/uploads" && find . -type f -print0 | sort -z | while IFS= read -r -d '' rel; do
      rel="${rel#./}";
      [[ -n "$rel" ]] || continue
      sz="$(file_size "${STAGE}/uploads/${rel}")"
      sh="$(sha256_of "${STAGE}/uploads/${rel}")"
      # No s3_version_id: restic has no per-object S3 versions. The snapshot ID
      # IS the point-in-time identifier, which is strictly simpler.
      jq -n --arg p "$rel" --argjson s "$sz" --arg h "$sh" \
        '{path:$p, size:$s, sha256:$h, s3_version_id:null}'
    done | jq -s '.'
  )"
fi
UPLOAD_COUNT="$(printf '%s' "${UPLOAD_FILES_JSON}" | jq 'length')"
echo "    uploads staged: ${UPLOAD_COUNT}"

# --------------------------------------------------------------------------
# STEP 3 — Manifest, written INTO the snapshot.
#
# Same schema as the other tracks (app-backups-on-s3/manifest@1) so the drill
# logic is shared. `dump.key` is the path WITHIN the snapshot rather than an S3
# key, and `restic.snapshot_tag` ties it back to the snapshot.
# --------------------------------------------------------------------------
echo "==> [3/5] write manifest (into the snapshot)"
TAGS="app-backup,${DB_NAME},${STAMP_UTC}"
[[ -n "${EXTRA_TAG}" ]] && TAGS="${TAGS},${EXTRA_TAG}"

jq -n \
  --arg schema "app-backups-on-s3/manifest@1" \
  --arg created_at "$(date -u +%FT%TZ)" \
  --arg db_name "${DB_NAME}" \
  --arg db_engine "$([[ ${PG_MODE} -eq 1 ]] && echo postgres || echo sqlite)" \
  --arg dump_key "${DB_NAME}.dump" \
  --arg dump_sha "${DUMP_SHA}" \
  --argjson dump_size "${DUMP_SIZE}" \
  --argjson row_counts "${ROW_COUNTS_JSON}" \
  --argjson uploads "${UPLOAD_FILES_JSON}" \
  --arg tool "restic" \
  --arg stamp "${STAMP_UTC}" \
  '{
     schema: $schema, created_at: $created_at, tool: $tool,
     db: { name: $db_name, engine: $db_engine, row_counts: $row_counts },
     dump: { key: $dump_key, size: $dump_size, sha256: $dump_sha },
     uploads: { prefix: "uploads/", files: $uploads },
     restic: { snapshot_tag: $stamp }
   }' > "${MANIFEST_FILE}"
echo "    manifest: $(file_size "${MANIFEST_FILE}") bytes"

if [[ ${DRY_RUN} -eq 1 ]]; then
  echo "==> [4/5] (dry-run) would: restic backup ${STAGE} --tag ${TAGS}"
  echo "==> [5/5] (dry-run) would: restic check --read-data-subset=5%"
  echo; echo "--- manifest (dry run) ---"; cat "${MANIFEST_FILE}"; echo
  echo "OK: dry run complete (no restic calls made)"
  exit 0
fi

export RESTIC_REPOSITORY="${REPO}"

# --------------------------------------------------------------------------
# STEP 4 — Snapshot it.
#
# `restic cat config` is the cheapest "does this repo exist and can I unlock it"
# probe; if it fails we `restic init`. That makes the script idempotent on a
# brand-new bucket.
#
# `restic backup <dir> --tag ...` creates a snapshot. Tags are how the drill
# finds our snapshots rather than any unrelated ones sharing the repository.
# --------------------------------------------------------------------------
echo "==> [4/5] restic backup"
# restic's `init` creates an S3 bucket that does not exist (see the restic docs, 030_preparing_a_new_repo). A mistyped
# bucket name would then get a bucket without Block Public Access, the TLS-only
# policy or the lifecycle rules that infra/restic-buckets.sh sets. So before any
# init, require the bucket to exist. Only checked for AWS endpoints (s3.*.amazonaws.com).
require_existing_bucket() {  # require_existing_bucket RESTIC_REPOSITORY
  local rest="${1#s3:}" host bucket
  rest="${rest#http://}"; rest="${rest#https://}"
  host="${rest%%/*}"
  [[ "${host}" == *.amazonaws.com || "${host}" == *.amazonaws.com.cn ]] || return 0
  bucket="${rest#*/}"; bucket="${bucket%%/*}"
  [[ -n "${bucket}" ]] || return 0
  command -v aws >/dev/null 2>&1 || return 0   # cannot check without the AWS CLI
  if ! aws s3api head-bucket --bucket "${bucket}" >/dev/null 2>&1; then
    echo "ERROR: bucket '${bucket}' was not found (or is not yours). Not running restic init," >&2
    echo "       because restic could create it without Block Public Access or a bucket policy." >&2
    echo "       Create it with infra/restic-buckets.sh first." >&2
    exit 1
  fi
}
# Only "no repository here" may lead to `restic init`. A network error or a wrong
# password must stop the backup, not create a second repository. restic 0.17+
# exits 10 when the repository does not exist.
probe_rc=0
restic cat config >/dev/null 2>"${STATE_DIR}/probe.err" || probe_rc=$?
if [[ ${probe_rc} -eq 10 ]] || { [[ ${probe_rc} -ne 0 ]] && grep -q "Is there a repository at the following location" "${STATE_DIR}/probe.err"; }; then
  echo "    repository not initialized: running restic init"
  [[ "${REPO}" == s3:* ]] && require_existing_bucket "${REPO}"
  restic init
elif [[ ${probe_rc} -ne 0 ]]; then
  echo "ERROR: cannot open the repository (exit ${probe_rc}); not running restic init:" >&2
  cat "${STATE_DIR}/probe.err" >&2
  exit 1
fi
restic backup "${STAGE}" --tag "${TAGS}" --host "app-backups-on-s3"

# --------------------------------------------------------------------------
# STEP 5 — restic check (the guarantee the S3 tracks don't get for free).
#
# `restic check` verifies repository STRUCTURE (indexes, trees, that every
# referenced pack exists). `--read-data-subset=5%` additionally re-reads and
# re-hashes a 5% sample of the actual pack data, catching bit rot that a
# structural check alone would miss. 5% keeps the nightly cost bounded; the
# weekly drill does the deeper verification.
#
# WARN: check needs to READ PACK FILES RANDOMLY. This is exactly why the repository
#    bucket must not be in Glacier/Deep Archive.
# --------------------------------------------------------------------------
echo "==> [5/5] restic check (structure + 5% data sample)"
restic check --read-data-subset=5%

# --------------------------------------------------------------------------
# OPTIONAL — copy to the immutable/archive repository.
#
# `restic -r ARCHIVE copy --from-repo REPO` copies snapshots from REPO into
# ARCHIVE. `--from-repo` replaced the old `--repo2` flag, which restic deprecated
# in 0.14. The second repo is where Object Lock / Deep Archive belong (see
# infra/restic-buckets.sh).
#
# Two passwords are involved. ARCHIVE uses RESTIC_PASSWORD(_FILE) and REPO uses
# RESTIC_FROM_PASSWORD(_FILE), so this block maps your normal password onto the
# FROM side and the archive password (RESTIC_ARCHIVE_PASSWORD_FILE or
# RESTIC_ARCHIVE_PASSWORD) onto the destination side.
#
# The first run creates ARCHIVE with `restic init --from-repo REPO
# --copy-chunker-params`, so the chunker parameters match and copies deduplicate.
#
# WARN: Never prune the locked copy. It looks like it works but frees nothing, and nothing on that bucket expires the old versions, so it only grows.
# --------------------------------------------------------------------------
if [[ -n "${COPY_TO}" ]]; then
  echo "==> copy snapshot to archive repo: ${COPY_TO}"
  echo "    NOTE: prune can never run on an Object-Locked copy; it only grows."
  (
    if [[ -n "${RESTIC_PASSWORD_FILE:-}" ]]; then
      export RESTIC_FROM_PASSWORD_FILE="${RESTIC_PASSWORD_FILE}"
    elif [[ -n "${RESTIC_PASSWORD:-}" ]]; then
      export RESTIC_FROM_PASSWORD="${RESTIC_PASSWORD}"
    fi
    unset RESTIC_PASSWORD RESTIC_PASSWORD_FILE
    if [[ -n "${RESTIC_ARCHIVE_PASSWORD_FILE:-}" ]]; then
      export RESTIC_PASSWORD_FILE="${RESTIC_ARCHIVE_PASSWORD_FILE}"
    elif [[ -n "${RESTIC_ARCHIVE_PASSWORD:-}" ]]; then
      export RESTIC_PASSWORD="${RESTIC_ARCHIVE_PASSWORD}"
    else
      echo "ERROR: --copy-to needs RESTIC_ARCHIVE_PASSWORD_FILE or RESTIC_ARCHIVE_PASSWORD" >&2; exit 2
    fi
    export RESTIC_REPOSITORY="${COPY_TO}"
    copy_rc=0
    restic cat config >/dev/null 2>"${STATE_DIR}/copy-probe.err" || copy_rc=$?
    if [[ ${copy_rc} -eq 10 ]] || { [[ ${copy_rc} -ne 0 ]] && grep -q "Is there a repository at the following location" "${STATE_DIR}/copy-probe.err"; }; then
      echo "    archive repository not initialized: running restic init --copy-chunker-params"
      [[ "${COPY_TO}" == s3:* ]] && require_existing_bucket "${COPY_TO}"
      restic init --from-repo "${REPO}" --copy-chunker-params
    elif [[ ${copy_rc} -ne 0 ]]; then
      echo "ERROR: cannot open the archive repository (exit ${copy_rc}):" >&2
      cat "${STATE_DIR}/copy-probe.err" >&2
      exit 1
    fi
    restic copy --from-repo "${REPO}" --tag "${STAMP_UTC}"
  )
fi

# --------------------------------------------------------------------------
# OPTIONAL — retention. forget+prune is what makes restic's storage bounded,
# and it is precisely what Object Lock forbids.
# --------------------------------------------------------------------------
if [[ ${DO_FORGET} -eq 1 ]]; then
  echo "==> forget + prune (retention)"
  echo "    WARN: NEVER run this against an Object-Locked repository: prune must"
  echo "       DELETE pack files, and locked objects cannot be deleted."
  # --group-by host: every snapshot comes from this one host, so keep-* counts
  # apply across all of them. --tag app-backup leaves unrelated snapshots alone.
  restic forget --tag app-backup --group-by host \
    --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune
fi

echo
echo "OK: backup complete (restic)"
restic snapshots --tag "${STAMP_UTC}" --compact || true
echo
echo "Verify:  ./restore-verify.sh --repo-bucket <repo-bucket>"
