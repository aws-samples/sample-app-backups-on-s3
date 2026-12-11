#!/usr/bin/env bash
#
# tracks/aws-cli-sync/restore-verify.sh — the restore drill.
#
# A backup you have never restored is a hope, not a backup. This script proves
# the backups in S3 actually restore, on a schedule, and shouts when they don't.
#
# For the NEWEST backup AND one OLDER backup it:
#   1. Resolves recovery points from S3        (manifests sorted by key = by time)
#   2. Downloads the manifest + the dump
#   3. Verifies the dump's sha256 matches the manifest  (bytes are intact)
#   4. Restores the dump to a SCRATCH database          (it actually opens)
#   5. Asserts per-table row counts match the manifest  (data is complete)
#   6. Verifies each uploads/ file's sha256, fetching the exact S3 VersionId
#      the manifest recorded                            (the right bytes, not just any)
#   7. On ANY mismatch: prints a failure report, publishes an SNS alarm,
#      and exits NON-ZERO.
#
# WHY TWO RECOVERY POINTS: checking only the newest hides a regression that
# started days ago — the "restore failed and the checksum didn't match" incident.
# Verifying one older copy catches silent rot in the history you'd actually
# reach for in a real disaster.
#
# Usage:
#   ./restore-verify.sh --bucket BUCKET [options]
#
# Options:
#   --bucket NAME        Source S3 bucket (required)
#   --sns-topic-arn ARN  SNS topic to alarm on failure (optional but recommended)
#   --count N            How many recovery points to verify (default 2 = newest + 1 older, N >= 1)
#   --max-age-hours N    Fail if the newest recovery point is older than N hours
#                        (default 48, or $MAX_AGE_HOURS; 0 turns the check off)
#   --db-name NAME       Only consider backups for this db name (default: any)
#   --skip-uploads       Verify the DB dump only, skip per-file uploads checks
#   --keep-scratch       Don't delete the scratch dir (for debugging)
#   --help
#
# Exit codes:
#   0 = every verified recovery point passed
#   1 = at least one verification FAILED (alarm emitted)
#   2 = usage error, or a missing tool, before any AWS call is made
#
# Failures after startup (cannot list the bucket, wrong credentials, no backups
# found, backups have stopped) exit 1 and alarm: they are what the drill is for.
#
# Environment:
#   PGVERIFY_SERVICE        pg_service.conf entry for a scratch Postgres server
#                           (password in PGPASSFILE; never put it in a URL)
#   UPLOAD_VERSION_EXPIRE_DAYS  matches infra (default 365); an uploads version
#                           missing from a point older than this is SKIPPED, not FAILED
#   DRILL_BUCKET, DRILL_COUNT, SNS_TOPIC_ARN, MAX_AGE_HOURS
#                           defaults for --bucket, --count, --sns-topic-arn and
#                           --max-age-hours (flags win; the Lambda handler uses these)
#
# See README.md for an explanation of every AWS call.

set -euo pipefail

BUCKET="${DRILL_BUCKET:-}"
SNS_TOPIC_ARN="${SNS_TOPIC_ARN:-}"
COUNT="${DRILL_COUNT:-2}"
DB_NAME_FILTER=""
SKIP_UPLOADS=0
KEEP_SCRATCH=0
MAX_AGE_HOURS="${MAX_AGE_HOURS:-48}"
UPLOAD_VERSION_EXPIRE_DAYS="${UPLOAD_VERSION_EXPIRE_DAYS:-365}"
REGION="${AWS_REGION:-us-east-1}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bucket)         BUCKET="${2:?}"; shift 2 ;;
    --sns-topic-arn)  SNS_TOPIC_ARN="${2:?}"; shift 2 ;;
    --count)          COUNT="${2:?}"; shift 2 ;;
    --max-age-hours)  MAX_AGE_HOURS="${2:?}"; shift 2 ;;
    --db-name)        DB_NAME_FILTER="${2:?}"; shift 2 ;;
    --skip-uploads)   SKIP_UPLOADS=1; shift ;;
    --keep-scratch)   KEEP_SCRATCH=1; shift ;;
    --help|-h)        sed -n '2,45p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
done

[[ -n "${BUCKET}" ]] || { echo "ERROR: --bucket is required" >&2; exit 2; }
[[ "${COUNT}" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: --count must be a whole number of 1 or more (got '${COUNT}')" >&2; exit 2; }
[[ "${MAX_AGE_HOURS}" =~ ^[0-9]+$ ]] || { echo "ERROR: --max-age-hours must be a whole number (got '${MAX_AGE_HOURS}')" >&2; exit 2; }
MAX_AGE_HOURS=$((10#${MAX_AGE_HOURS}))   # force base 10: 08 and 010 are not octal
[[ "${UPLOAD_VERSION_EXPIRE_DAYS}" =~ ^[0-9]+$ ]] || { echo "ERROR: UPLOAD_VERSION_EXPIRE_DAYS must be a whole number" >&2; exit 2; }

# sql_ident NAME: NAME with each " doubled, for use inside a double-quoted SQL identifier.
sql_ident() { printf '%s' "$1" | sed 's/"/""/g'; }
need() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: missing required tool: $1" >&2; exit 2; }; }
need aws; need jq; need sqlite3

if command -v sha256sum >/dev/null 2>&1; then
  sha256_of() { sha256sum "$1" | awk '{print $1}'; }
else
  sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }
fi

SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/restore-verify.XXXXXXXX")"
# shellcheck disable=SC2317  # runs from the EXIT trap
cleanup() {
  if [[ ${KEEP_SCRATCH} -eq 1 ]]; then echo "scratch kept: ${SCRATCH}"; else rm -rf "${SCRATCH}"; fi
}
trap cleanup EXIT

FAILURES=0
SKIPPED=0
REPORT="${SCRATCH}/report.txt"
: > "${REPORT}"

log()  { echo "$*"; }
note() { echo "$*" >> "${REPORT}"; }
fail() { echo "  FAIL: $*"; note "FAIL: $*"; FAILURES=$((FAILURES+1)); }
pass() { echo "  OK: $*"; }
# by_stamp: sort manifest keys by the UTC stamp (YYYYmmddTHHMMSSZ) at the end of the
# file name, oldest first. The key starts with the date and then the db name, so a
# plain sort is not chronological when two db names share a bucket. A manifest whose
# name has no stamp (a migrated legacy dump) sorts by the date in its directory.
by_stamp() {
  awk '{ n=$0; sub(/\.manifest\.json$/, "", n); sub(/^.*-/, "", n)
         if (n !~ /^[0-9]+T[0-9]+Z$/) { split($0, part, "/"); d=part[2]; gsub(/-/, "", d); n=d "T000000Z" }
         print n "\t" $0 }' | sort | cut -f2-
}

# --------------------------------------------------------------------------
# Alarm + freshness helpers.
#
# send_alarm publishes to the topic's own Region (parsed from the ARN), because
# the CLI's default Region can differ from the topic's. The subject is a single
# line capped at 99 characters (SNS requires fewer than 100).
# die_alarm is for failures that stop the drill from running at all (listing
# fails, credentials are wrong, the repository is unreachable). Those are
# exactly what the drill exists to catch, so they alarm and exit 1, not 2.
# --------------------------------------------------------------------------
send_alarm() {  # send_alarm SUBJECT BODY
  if [[ -z "${SNS_TOPIC_ARN}" ]]; then
    log "WARNING: no --sns-topic-arn given, so no alarm was sent." >&2
    log "         In production ALWAYS configure one: an unnoticed failed drill" >&2
    log "         is indistinguishable from having no drill at all." >&2
    return 0
  fi
  local subject="${1//$'\n'/ }" topic_region
  subject="${subject:0:99}"
  topic_region="$(printf '%s' "${SNS_TOPIC_ARN}" | awk -F: '{print $4}')"
  log "publishing SNS alarm to ${SNS_TOPIC_ARN}"
  if aws sns publish --topic-arn "${SNS_TOPIC_ARN}" ${topic_region:+--region "${topic_region}"} \
       --subject "${subject}" --message "$2" --output text >/dev/null; then
    log "SNS alarm published."
  else
    log "ERROR: SNS publish failed, so no alarm was delivered." >&2
  fi
}

die_alarm() {  # die_alarm MESSAGE
  log "ERROR: $1" >&2
  note "FAIL: $1"
  send_alarm "ALARM: S3 backup restore-verify could not run" "$1"
  exit 1
}

# Keys and tags embed a UTC stamp such as 20261211T033000Z. GNU date first,
# then BSD/macOS date.
stamp_to_epoch() {
  local s="$1"
  date -u -d "${s:0:4}-${s:4:2}-${s:6:2}T${s:9:2}:${s:11:2}:${s:13:2}Z" +%s 2>/dev/null \
    || date -u -j -f '%Y%m%dT%H%M%SZ' "${s}" +%s 2>/dev/null
}

# If backups stop, older recovery points keep verifying for weeks. Fail when the
# newest one is older than MAX_AGE_HOURS (0 disables the check).
check_freshness() {  # check_freshness LABEL STAMP
  [[ "${MAX_AGE_HOURS}" -gt 0 ]] || return 0
  local epoch now age_h
  epoch="$(stamp_to_epoch "$2" || true)"
  if [[ -z "${epoch}" ]]; then
    fail "freshness: cannot read a timestamp from $1"; return 0
  fi
  now="$(date -u +%s)"; age_h=$(( (now - epoch) / 3600 ))
  if (( age_h > MAX_AGE_HOURS )); then
    fail "newest recovery point $1 is ${age_h}h old (limit ${MAX_AGE_HOURS}h): backups have stopped"
  else
    pass "newest recovery point is ${age_h}h old (limit ${MAX_AGE_HOURS}h)"
  fi
}

# --------------------------------------------------------------------------
# STEP 1 — Resolve recovery points.
#
# `aws s3api list-objects-v2 --bucket B --prefix backups/`
#   Lists the backup objects. We filter to *.manifest.json — one manifest per
#   backup, so manifests ARE the recovery-point index.
#
#   Keys embed a UTC timestamp (backups/{date}/{db}-{YYYYmmddTHHMMSSZ}.dump), so
#   sorting on that stamp is a chronological sort. That's the reason backup.sh
#   writes UTC, zero-padded keys: no date parsing needed here, and it behaves
#   identically in every host timezone. (The whole key does not sort by time when
#   the bucket holds more than one db name, so by_stamp sorts on the stamp only.)
#
#   `tail -n COUNT` then takes the newest N. Note list-objects-v2 returns the
#   CURRENT version of each key; that's what we want — the latest manifest.
# --------------------------------------------------------------------------
log "restore-verify: bucket=${BUCKET} region=${REGION} verifying newest ${COUNT} recovery point(s)"
log "==> [1] resolving recovery points from s3://${BUCKET}/backups/"

# A listing failure (wrong credentials, no such bucket, AccessDenied) must alarm,
# not be read as "no backups". The error text is kept, not discarded.
if ! LIST_OUT="$(aws s3api list-objects-v2 \
      --bucket "${BUCKET}" \
      --prefix "backups/" \
      --query "Contents[?ends_with(Key, '.manifest.json')].Key" \
      --output text 2>"${SCRATCH}/list.err")"; then
  die_alarm "could not list s3://${BUCKET}/backups/: $(head -c 300 "${SCRATCH}/list.err")"
fi
# An empty prefix prints the literal word None.
# Sort by the UTC stamp at the end of the file name, not by the whole key: the key starts
# with the date and then the db name, so with two db names in one bucket a key sort
# would not be chronological.
ALL_MANIFESTS="$(printf '%s\n' "${LIST_OUT}" | tr '\t' '\n' | sed '/^$/d;/^None$/d' | by_stamp)"

if [[ -n "${DB_NAME_FILTER}" ]]; then
  ALL_MANIFESTS="$(printf '%s\n' "${ALL_MANIFESTS}" | grep -F "/${DB_NAME_FILTER}-" || true)"
fi

TOTAL="$(printf '%s\n' "${ALL_MANIFESTS}" | sed '/^$/d' | wc -l | tr -d ' ')"
if [[ "${TOTAL}" -eq 0 ]]; then
  die_alarm "no manifests found under s3://${BUCKET}/backups/: has backup.sh run?"
fi

TARGETS="$(printf '%s\n' "${ALL_MANIFESTS}" | sed '/^$/d' | tail -n "${COUNT}")"
VERIFY_N="$(printf '%s\n' "${TARGETS}" | wc -l | tr -d ' ')"
log "    found ${TOTAL} recovery point(s); verifying ${VERIFY_N}:"
printf '%s\n' "${TARGETS}" | sed 's/^/      /'

NEWEST_TAG="$(printf '%s\n' "${TARGETS}" | tail -n 1 | xargs -I{} basename {} .manifest.json)"
check_freshness "${NEWEST_TAG}" "${NEWEST_TAG##*-}"

if [[ "${TOTAL}" -lt "${COUNT}" ]]; then
  log "    NOTE: only ${TOTAL} recovery point(s) exist, fewer than the requested ${COUNT}."
  log "          Run backup.sh again later so the drill can check an older copy too."
fi

# --------------------------------------------------------------------------
# fetch_version KEY VERSION_ID OUTFILE
#   0  = fetched
#   10 = the version is archived (Glacier/Deep Archive, not restored) or has aged
#        out past UPLOAD_VERSION_EXPIRE_DAYS: working as designed, so SKIPPED
#   1  = a real failure; the reason is in FETCH_ERR
# Superseded uploads versions move to Deep Archive after 30 days and expire after
# 365, so old recovery points would otherwise alarm for no reason.
# --------------------------------------------------------------------------
FETCH_ERR=""; POINT_AGE_DAYS=0; UPLOADS_SKIPPED=0
fetch_version() {
  local key="$1" vid="$2" out="$3" head sc err
  if ! head="$(aws s3api head-object --bucket "${BUCKET}" --key "${key}" --version-id "${vid}" \
                 --query '[StorageClass,Restore]' --output text 2>&1)"; then
    case "${head}" in
      *"(404)"*|*NoSuchVersion*|*"Not Found"*)
        FETCH_ERR="version not found"
        [[ ${POINT_AGE_DAYS} -gt ${UPLOAD_VERSION_EXPIRE_DAYS} ]] && return 10
        return 1 ;;
      *) FETCH_ERR="head-object failed: ${head:0:200}"; return 1 ;;
    esac
  fi
  sc="$(printf '%s' "${head}" | awk '{print $1}')"
  if [[ "${sc}" == "DEEP_ARCHIVE" || "${sc}" == "GLACIER" ]] && [[ "${head}" != *'ongoing-request="false"'* ]]; then
    return 10
  fi
  if ! err="$(aws s3api get-object --bucket "${BUCKET}" --key "${key}" --version-id "${vid}" "${out}" 2>&1 >/dev/null)"; then
    FETCH_ERR="get-object failed: ${err:0:200}"; return 1
  fi
  return 0
}

# --------------------------------------------------------------------------
# verify_one <manifest-key> — download, restore, and assert.
# --------------------------------------------------------------------------
verify_one() {
  local mkey="$1"
  local tag; tag="$(basename "${mkey}" .manifest.json)"
  local dir="${SCRATCH}/${tag}"
  mkdir -p "${dir}"

  log ""
  log "==> verifying ${tag}"

  # `aws s3api get-object --bucket B --key K OUTFILE`
  #   Straight read of the manifest. get-object (rather than `s3 cp`) keeps this
  #   script in the same low-level API family as the rest of the calls and
  #   returns metadata we could assert on if needed.
  local mfile="${dir}/manifest.json"
  local err
  if ! err="$(aws s3api get-object --bucket "${BUCKET}" --key "${mkey}" "${mfile}" 2>&1 >/dev/null)"; then
    fail "${tag}: could not download manifest ${mkey}: ${err:0:200}"; return
  fi
  if ! jq -e . "${mfile}" >/dev/null 2>&1; then
    fail "${tag}: manifest is not valid JSON"; return
  fi

  local dump_key dump_sha dump_size engine
  dump_key="$(jq -r '.dump.key'    "${mfile}")"
  dump_sha="$(jq -r '.dump.sha256' "${mfile}")"
  dump_size="$(jq -r '.dump.size'  "${mfile}")"
  engine="$(jq -r '.db.engine'     "${mfile}")"

  # --- Is the dump still immediately readable? ---------------------------
  # `aws s3api head-object --query StorageClass`
  #   Dumps under backups/ transition to DEEP_ARCHIVE by AGE (default 30 days),
  #   so an old enough recovery point is NOT directly downloadable — it needs a
  #   restore request first, which can take hours. Detect that explicitly and
  #   report it as SKIPPED rather than as a corrupt backup: an archived object is
  #   working-as-designed, whereas a failed checksum is an emergency. Conflating
  #   the two would make the drill cry wolf.
  local storage_class head_err
  if ! storage_class="$(aws s3api head-object --bucket "${BUCKET}" --key "${dump_key}" \
                          --query 'StorageClass' --output text 2>"${SCRATCH}/head.err")"; then
    head_err="$(head -c 200 "${SCRATCH}/head.err")"
    if [[ "${head_err}" == *"(404)"* || "${head_err}" == *"Not Found"* ]]; then
      fail "${tag}: dump object not found: ${dump_key}"
    else
      fail "${tag}: head-object failed on ${dump_key}: ${head_err}"
    fi
    return
  fi
  if [[ "${storage_class}" == "DEEP_ARCHIVE" || "${storage_class}" == "GLACIER" ]]; then
    local restore_state
    restore_state="$(aws s3api head-object --bucket "${BUCKET}" --key "${dump_key}" \
                       --query 'Restore' --output text 2>/dev/null || echo "None")"
    if [[ "${restore_state}" == *'ongoing-request="false"'* ]]; then
      log "  (dump is ${storage_class} but a restored copy is available — continuing)"
    else
      SKIPPED=$((SKIPPED+1))
      log "  SKIP: dump is in ${storage_class} — not directly readable."
      log "    This is expected for recovery points older than the archive window."
      log "    To verify it, request a restore first, then re-run:"
      log "      aws s3api restore-object --bucket ${BUCKET} --key '${dump_key}' \\"
      log "        --restore-request Days=2,GlacierJobParameters={Tier=Standard}"
      note "SKIPPED: ${tag}: dump in ${storage_class}, restore-object required first"
      return
    fi
  fi

  # --- Download the dump itself ------------------------------------------
  local dfile="${dir}/restored.dump"
  if ! err="$(aws s3api get-object --bucket "${BUCKET}" --key "${dump_key}" "${dfile}" 2>&1 >/dev/null)"; then
    fail "${tag}: could not download dump ${dump_key} (storage class ${storage_class}): ${err:0:200}"
    return
  fi

  # --- ASSERT 1: bytes are intact (sha256 + size) ------------------------
  local got_sha got_size
  got_sha="$(sha256_of "${dfile}")"
  got_size="$(wc -c < "${dfile}" | tr -d ' ')"
  if [[ "${got_sha}" != "${dump_sha}" ]]; then
    fail "${tag}: dump sha256 MISMATCH (manifest=${dump_sha:0:16}… actual=${got_sha:0:16}…)"
    return
  fi
  pass "dump sha256 matches manifest (${got_sha:0:16}…)"
  if [[ "${got_size}" != "${dump_size}" ]]; then
    fail "${tag}: dump size mismatch (manifest=${dump_size} actual=${got_size})"
  else
    pass "dump size matches manifest (${got_size} bytes)"
  fi

  # --- ASSERT 2: it actually restores to a working DB --------------------
  # This is the step a checksum alone cannot give you: intact bytes that are
  # nevertheless not a usable database would pass step 1 and fail here.
  if [[ "${engine}" == "sqlite" ]]; then
    local scratch_db="${dir}/scratch.db"
    cp "${dfile}" "${scratch_db}"
    local integrity
    integrity="$(sqlite3 "${scratch_db}" 'PRAGMA integrity_check;' 2>&1 | head -1 || echo "open-failed")"
    if [[ "${integrity}" != "ok" ]]; then
      fail "${tag}: restored DB failed integrity_check: ${integrity}"; return
    fi
    pass "restored to scratch DB, integrity_check=ok"

    # --- ASSERT 3: row counts match the manifest ------------------------
    local tables
    tables="$(jq -r '.db.row_counts | keys[]?' "${mfile}")"
    if [[ -z "${tables}" ]]; then
      log "  (manifest recorded no row counts — skipping row-count assertions)"
    else
      while read -r t; do
        [[ -n "$t" ]] || continue
        local want got
        want="$(jq -r --arg t "$t" '.db.row_counts[$t]' "${mfile}")"
        got="$(sqlite3 "${scratch_db}" "SELECT COUNT(*) FROM \"$(sql_ident "$t")\";" 2>/dev/null || echo "ERR")"
        if [[ "${got}" != "${want}" ]]; then
          fail "${tag}: table '${t}' row count MISMATCH (manifest=${want} restored=${got})"
        else
          pass "table '${t}' row count matches (${got})"
        fi
      done <<< "${tables}"
    fi
  elif [[ "${engine}" == "postgres" ]]; then
    # --- Postgres: restore into a throwaway database and count rows ----------
    #
    # This is the Postgres equivalent of the SQLite integrity_check + row counts.
    # It needs a live server to restore INTO. Set PGVERIFY_SERVICE to a service
    # name in your pg_service.conf (see PGSERVICEFILE) that points at a scratch
    # server, never production. Keep the password in a PGPASSFILE, not in a URL:
    # a URL on the command line shows up in `ps` and in shell history.
    # Without it we say so and skip, rather than claim the backup is verified.
    if [[ -z "${PGVERIFY_SERVICE:-}" ]]; then
      log "  engine=postgres: dump checksum verified, but PGVERIFY_SERVICE is not set,"
      log "    so the dump was NOT restored. Set PGVERIFY_SERVICE to a pg_service.conf"
      log "    entry for a scratch server (password in PGPASSFILE) for a full check."
      note "NOTE: ${tag}: postgres restore skipped (PGVERIFY_SERVICE unset)"
      SKIPPED=$((SKIPPED+1))
    elif ! command -v pg_restore >/dev/null 2>&1; then
      log "  engine=postgres: pg_restore not installed, so the dump was NOT restored."
      note "NOTE: ${tag}: postgres restore skipped (pg_restore missing)"
      SKIPPED=$((SKIPPED+1))
    else
      # Bound how long Postgres work may hang. A drill that hangs is as useless
      # as one that lies: in cron it silently occupies the slot, and in Lambda it
      # burns the whole 30-minute window and dies with no verdict.
      #   PGCONNECT_TIMEOUT  caps connection attempts (seconds).
      #   statement_timeout  server-side cap per statement; portable, and needs
      #                      no `timeout`/`gtimeout` binary (absent on macOS).
      export PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-10}"
      export PGOPTIONS="${PGOPTIONS:--c statement_timeout=${PG_STATEMENT_TIMEOUT_MS:-300000}}"

      # Connection strings in key=value form carry no password, and unlike a URL
      # they keep the host and options from the service entry.
      local pg_scratch pg_admin pg_target pg_created=0 pg_err pg_tables pg_qualified pg_want pg_got pg_sch pg_tb
      pg_scratch="drill_verify_$(date -u +%Y%m%d%H%M%S)_$$"   # unique, so runs cannot collide
      pg_admin="service=${PGVERIFY_SERVICE} dbname=${PGVERIFY_ADMIN_DB:-postgres}"
      pg_target="service=${PGVERIFY_SERVICE} dbname=${pg_scratch}"
      if pg_err="$(psql "${pg_admin}" -q -c "CREATE DATABASE \"${pg_scratch}\";" 2>&1)"; then
        pg_created=1
      else
        fail "${tag}: could not CREATE DATABASE ${pg_scratch} via service ${PGVERIFY_SERVICE}: ${pg_err:0:200}"
      fi

      if [[ ${pg_created} -eq 1 ]]; then
        # --exit-on-error makes a partial restore a hard failure. Without it
        # pg_restore warns and continues, which would let a broken dump "pass".
        if pg_err="$(pg_restore --dbname="${pg_target}" --no-owner --no-privileges \
                       --exit-on-error "${dfile}" 2>&1)"; then
          pass "pg_restore into scratch DB ${pg_scratch} succeeded"

          pg_tables="$(jq -r '.db.row_counts | keys[]?' "${mfile}")"
          if [[ -z "${pg_tables}" ]]; then
            log "  (manifest recorded no row counts, so skipping row-count assertions)"
          else
            while read -r pg_qualified; do
              [[ -n "${pg_qualified}" ]] || continue
              pg_want="$(jq -r --arg t "${pg_qualified}" '.db.row_counts[$t]' "${mfile}")"
              pg_sch="${pg_qualified%%.*}"; pg_tb="${pg_qualified#*.}"
              pg_got="$(psql "${pg_target}" -At \
                      -c "SELECT COUNT(*) FROM \"${pg_sch}\".\"${pg_tb}\";" 2>/dev/null || echo ERR)"
              if [[ "${pg_got}" != "${pg_want}" ]]; then
                fail "${tag}: table '${pg_qualified}' row count MISMATCH (manifest=${pg_want} restored=${pg_got})"
              else
                pass "table '${pg_qualified}' row count matches (${pg_got})"
              fi
            done <<< "${pg_tables}"
          fi
        else
          fail "${tag}: pg_restore FAILED, so the dump does not restore: ${pg_err:0:200}"
        fi

        # Always drop the scratch DB, pass or fail.
        psql "${pg_admin}" -q -c "DROP DATABASE IF EXISTS \"${pg_scratch}\";" >/dev/null 2>&1 || \
          log "  WARNING: could not drop scratch DB ${pg_scratch}; clean it up manually"
      fi
    fi
  else
    log "  engine=${engine}: unknown engine — checksum verified only"
    note "NOTE: ${tag}: unknown engine ${engine}, restore assertion skipped"
  fi

  # --- ASSERT 4: uploads are the right bytes ----------------------------
  # `aws s3api get-object --version-id VID`
  #   The manifest recorded the exact VersionId of each uploads/ file at backup
  #   time. Fetching BY VERSION ID is what makes this a real point-in-time
  #   check: the file may have been overwritten many times since, and the
  #   current version would not match this backup's manifest.
  if [[ ${SKIP_UPLOADS} -eq 1 ]]; then
    log "  (--skip-uploads) skipping uploads verification"
    return
  fi

  local prefix n
  prefix="$(jq -r '.uploads.prefix' "${mfile}")"
  n="$(jq -r '.uploads.files | length' "${mfile}")"
  if [[ "${n}" == "0" ]]; then
    log "  no uploads recorded in manifest"
    return
  fi

  # How old this recovery point is, from the stamp in its name.
  local point_epoch; POINT_AGE_DAYS=0
  point_epoch="$(stamp_to_epoch "${tag##*-}" || true)"
  [[ -z "${point_epoch}" ]] || POINT_AGE_DAYS=$(( ($(date -u +%s) - point_epoch) / 86400 ))

  local ok=0 bad=0 skipped_up=0 i=0 rc
  while [[ $i -lt $n ]]; do
    local rel want_sha vid out
    rel="$(jq -r --argjson i "$i" '.uploads.files[$i].path'   "${mfile}")"
    want_sha="$(jq -r --argjson i "$i" '.uploads.files[$i].sha256' "${mfile}")"
    vid="$(jq -r --argjson i "$i" '.uploads.files[$i].s3_version_id // empty' "${mfile}")"
    out="${dir}/upload-$i.bin"
    i=$((i+1))

    if [[ -z "${vid}" ]]; then
      bad=$((bad+1)); fail "${tag}: uploads/${rel} has no recorded VersionId in the manifest"; continue
    fi
    rc=0; fetch_version "${prefix}${rel}" "${vid}" "${out}" || rc=$?
    if [[ ${rc} -eq 10 ]]; then
      skipped_up=$((skipped_up+1)); continue
    elif [[ ${rc} -ne 0 ]]; then
      bad=$((bad+1)); fail "${tag}: uploads/${rel} version ${vid}: ${FETCH_ERR}"; continue
    fi

    if [[ "$(sha256_of "${out}")" != "${want_sha}" ]]; then
      bad=$((bad+1)); fail "${tag}: uploads/${rel} sha256 MISMATCH"
    else
      ok=$((ok+1))
    fi
    rm -f "${out}"
  done
  if [[ ${skipped_up} -gt 0 ]]; then
    UPLOADS_SKIPPED=$((UPLOADS_SKIPPED+skipped_up))
    log "  SKIP: ${skipped_up} uploads version(s) archived or aged out (expected for old points)"
    note "SKIPPED: ${tag}: ${skipped_up} uploads version(s) archived or expired"
  fi
  if [[ ${bad} -eq 0 && ${ok} -gt 0 ]]; then
    pass "${ok} uploads file(s) verified by sha256 at recorded VersionId"
  fi
}

# --------------------------------------------------------------------------
# STEP 2 — Verify each target recovery point.
# --------------------------------------------------------------------------
log ""
log "==> [2] verifying recovery points"
while read -r mkey; do
  [[ -n "${mkey}" ]] || continue
  verify_one "${mkey}" || true   # a failed check is counted in FAILURES; keep going
  # Free the scratch space before the next recovery point (/tmp is small on Lambda).
  [[ ${KEEP_SCRATCH} -eq 1 ]] || rm -rf "${SCRATCH:?}/$(basename "${mkey}" .manifest.json)"
done <<< "${TARGETS}"

# --------------------------------------------------------------------------
# STEP 3 — Post the result. Alarm on failure.
#
# `aws sns publish --topic-arn ARN --subject S --message M`
#   A silent backup failure is the worst kind, so the drill must be loud. We
#   publish to SNS on failure (email/pager/chat fan-out is then SNS's problem).
#   Exit code is non-zero too, so a cron/Lambda/CI runner also marks it failed.
#
#   On success we publish nothing by default — a weekly "it worked" email trains
#   people to ignore it. The exit code and the CI/CloudWatch record are the
#   success signal. Flip this if your team prefers positive confirmation.
# --------------------------------------------------------------------------
log ""
SUMMARY="restore-verify ${BUCKET}: checked ${VERIFY_N} recovery point(s), ${FAILURES} failure(s), ${SKIPPED} not verified, ${UPLOADS_SKIPPED} uploads version(s) skipped"

if [[ ${FAILURES} -eq 0 ]]; then
  log "OK: ${SUMMARY}"
  if [[ ${SKIPPED} -gt 0 ]]; then
    log "   NOTE: ${SKIPPED} recovery point(s) were NOT verified. See the reasons"
    log "   listed above — typically either the copy is in Glacier/Deep Archive"
    log "   (expected for old copies) or a restore prerequisite was missing"
    log "   (e.g. PGVERIFY_SERVICE unset, pg_restore not installed)."
    # A run where nothing could be checked is not a healthy drill.
    if [[ ${SKIPPED} -ge ${VERIFY_N} ]]; then
      log ""
      log "FAIL: nothing was actually verified — this run proved nothing."
      log "   Fix the reason above, or lower --count to reach a verifiable copy."
      FAILURES=1
    fi
  fi
  if [[ ${FAILURES} -eq 0 ]]; then
    log "   Every verified backup restored and matched its manifest."
    exit 0
  fi
fi

log "FAIL: ${SUMMARY}"
log ""
log "--- failure report ---"
cat "${REPORT}"

send_alarm "ALARM: S3 backup restore-verify FAILED (${BUCKET})" \
  "$(printf '%s\n\n%s\n' "${SUMMARY}" "$(cat "${REPORT}")")"

exit 1
