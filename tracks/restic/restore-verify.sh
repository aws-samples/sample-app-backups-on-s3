#!/usr/bin/env bash
#
# tracks/restic/restore-verify.sh — the restore drill, restic port.
#
# Verifies the NEWEST snapshot AND one OLDER snapshot with the SAME four
# assertions as the other tracks:
#   1. dump sha256 + size match the manifest
#   2. dump restores and passes PRAGMA integrity_check
#   3. per-table row counts match the manifest
#   4. each uploads/ file's sha256 matches the manifest
# ...plus a fifth that only restic can give us:
#   5. `restic check` verifies repository structure, and --read-data-subset
#      re-hashes a sample of pack data to catch bit rot.
#
# The manifest lives INSIDE each snapshot (see backup.sh), so a restore yields
# both the data and the thing to verify it against. A "recovery point" here is a
# SNAPSHOT ID — that is restic's natural point-in-time identifier, so unlike the
# S3 tracks there is no need to pin per-file VersionIds.
#
# WARN: Reads pack files randomly, so the repository must be in STANDARD storage.
#    Never point this at an archived/Glacier restic repo. See
#    docs/restic-immutability-tradeoff.md.
#
# Usage:
#   ./restore-verify.sh [--repo REPO | --repo-bucket BUCKET] [options]
#     --sns-topic-arn ARN   alarm target on failure
#     --count N             snapshots to verify (default 2 = newest + one older, N >= 1)
#     --max-age-hours N     fail if the newest snapshot is older than N hours
#                           (default 48, or $MAX_AGE_HOURS; 0 turns it off)
#     --read-data-subset P  sample for restic check (default 5%; "" to skip)
#     --skip-uploads        dump only
#     --keep-scratch        keep the scratch dir
#
# Exit codes: 0 = all passed · 1 = a failure (alarm sent) · 2 = usage error or a
# missing tool. An unreachable repository, a wrong password, no snapshots and
# stale backups exit 1 and alarm.
#
# Environment: PGVERIFY_SERVICE (pg_service.conf entry for a scratch server,
# password in PGPASSFILE). DRILL_REPO_BUCKET, DRILL_COUNT, SNS_TOPIC_ARN and
# MAX_AGE_HOURS set the defaults for --repo-bucket, --count, --sns-topic-arn and
# --max-age-hours. Flags win.

set -euo pipefail

REPO="${RESTIC_REPOSITORY:-}"; REPO_BUCKET="${DRILL_REPO_BUCKET:-}"
SNS_TOPIC_ARN="${SNS_TOPIC_ARN:-}"
COUNT="${DRILL_COUNT:-2}"; SUBSET="5%"; SKIP_UPLOADS=0; KEEP_SCRATCH=0
MAX_AGE_HOURS="${MAX_AGE_HOURS:-48}"
UPLOAD_VERSION_EXPIRE_DAYS="${UPLOAD_VERSION_EXPIRE_DAYS:-365}"
REGION="${AWS_REGION:-us-east-1}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)              REPO="${2:?}"; shift 2 ;;
    --repo-bucket)       REPO_BUCKET="${2:?}"; shift 2 ;;
    --sns-topic-arn)     SNS_TOPIC_ARN="${2:?}"; shift 2 ;;
    --count)             COUNT="${2:?}"; shift 2 ;;
    --max-age-hours)     MAX_AGE_HOURS="${2:?}"; shift 2 ;;
    --read-data-subset)  SUBSET="${2:-}"; shift 2 ;;
    --skip-uploads)      SKIP_UPLOADS=1; shift ;;
    --keep-scratch)      KEEP_SCRATCH=1; shift ;;
    --help|-h)           sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
  esac
done

[[ -n "${REPO_BUCKET}" ]] && REPO="s3:s3.${REGION}.amazonaws.com/${REPO_BUCKET}"
[[ -n "${REPO}" ]] || { echo "ERROR: need --repo, --repo-bucket, or RESTIC_REPOSITORY" >&2; exit 2; }
[[ "${COUNT}" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: --count must be a whole number of 1 or more (got '${COUNT}')" >&2; exit 2; }
[[ "${MAX_AGE_HOURS}" =~ ^[0-9]+$ ]] || { echo "ERROR: --max-age-hours must be a whole number (got '${MAX_AGE_HOURS}')" >&2; exit 2; }
MAX_AGE_HOURS=$((10#${MAX_AGE_HOURS}))   # force base 10: 08 and 010 are not octal
[[ "${UPLOAD_VERSION_EXPIRE_DAYS}" =~ ^[0-9]+$ ]] || { echo "ERROR: UPLOAD_VERSION_EXPIRE_DAYS must be a whole number" >&2; exit 2; }

# sql_ident NAME: NAME with each " doubled, for use inside a double-quoted SQL identifier.
sql_ident() { printf '%s' "$1" | sed 's/"/""/g'; }
need() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: missing required tool: $1" >&2; exit 2; }; }
need restic; need jq; need sqlite3
if command -v sha256sum >/dev/null 2>&1; then
  sha256_of() { sha256sum "$1" | awk '{print $1}'; }
else
  sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }
fi

export RESTIC_REPOSITORY="${REPO}"

SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/restic-verify.XXXXXXXX")"
# shellcheck disable=SC2317  # runs from the EXIT trap
cleanup() {
  if [[ ${KEEP_SCRATCH} -eq 1 ]]; then echo "scratch kept: ${SCRATCH}"; else rm -rf "${SCRATCH}"; fi
}
trap cleanup EXIT

FAILURES=0
SKIPPED=0
REPORT="${SCRATCH}/report.txt"; : > "${REPORT}"
log()  { echo "$*"; }
note() { echo "$*" >> "${REPORT}"; }
fail() { echo "  FAIL: $*"; note "FAIL: $*"; FAILURES=$((FAILURES+1)); }
pass() { echo "  OK: $*"; }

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
  send_alarm "ALARM: restic backup restore-verify could not run" "$1"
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

log "restore-verify(restic): repo=${REPO}"
log "==> [1] repository integrity check"

# --------------------------------------------------------------------------
# STEP 1 — restic check.
#
# Structural check (indexes/trees/pack existence) plus, with
# --read-data-subset, a re-read and re-hash of a sample of real pack data.
# This catches silent corruption in packs that no snapshot restore happened to
# touch — a class of failure the S3 tracks cannot detect at all.
# --------------------------------------------------------------------------
if [[ -n "${SUBSET}" ]]; then
  if restic check --no-lock --read-data-subset="${SUBSET}"; then
    pass "restic check passed (structure + ${SUBSET} data sample)"
  else
    fail "restic check FAILED — repository integrity problem"
  fi
else
  if restic check --no-lock; then pass "restic check passed (structure only)"; else fail "restic check FAILED"; fi
fi

# --------------------------------------------------------------------------
# STEP 2 — Resolve recovery points = snapshot IDs.
#
# `restic snapshots --tag app-backup --json` gives machine-readable output; we
# sort by time and take the newest N. The snapshot ID is the point-in-time
# identifier — simpler than the S3 tracks, which must pin a VersionId per file.
# --------------------------------------------------------------------------
log ""
log "==> [2] resolving snapshots (newest ${COUNT})"
# If the repository is unreachable or the password is wrong, this is the first
# call that fails. Under `set -e` that used to end the script silently, with no
# alarm: the exact case the drill exists to catch.
if ! SNAPS_JSON="$(restic snapshots --no-lock --tag app-backup --json 2>"${SCRATCH}/snap.err")"; then
  die_alarm "restic cannot read ${REPO} (unreachable, or wrong password): $(head -c 300 "${SCRATCH}/snap.err")"
fi
TOTAL="$(printf '%s' "${SNAPS_JSON}" | jq 'length')"
if [[ "${TOTAL}" == "0" ]]; then
  die_alarm "no snapshots tagged 'app-backup' in ${REPO}: has backup.sh run?"
fi
TARGETS="$(printf '%s' "${SNAPS_JSON}" | jq -r 'sort_by(.time) | .[-('"${COUNT}"'):] | .[].short_id')"
VERIFY_N="$(printf '%s\n' "${TARGETS}" | sed '/^$/d' | wc -l | tr -d ' ')"
log "    found ${TOTAL} snapshot(s); verifying ${VERIFY_N}:"
printf '%s\n' "${TARGETS}" | sed 's/^/      /'
# Freshness comes from the UTC stamp tag backup.sh adds (YYYYmmddTHHMMSSZ).
NEWEST_STAMP="$(printf '%s' "${SNAPS_JSON}" | jq -r 'sort_by(.time) | .[-1].tags // [] | map(select(test("^[0-9]{8}T[0-9]{6}Z$"))) | .[0] // ""')"
check_freshness "newest snapshot" "${NEWEST_STAMP}"
if [[ "${TOTAL}" -lt "${COUNT}" ]]; then
  log "    NOTE: only ${TOTAL} snapshot(s) exist, fewer than requested ${COUNT}."
fi

verify_one() {
  local snap="$1"
  local dir="${SCRATCH}/${snap}"; mkdir -p "${dir}"
  log ""; log "==> verifying snapshot ${snap}"

  # `restic restore <snap> --target DIR` — full restore into a scratch dir.
  # This is the real thing, not a metadata check: if the packs are unreadable or
  # the tree is broken, it fails here.
  local err
  if ! err="$(restic restore "${snap}" --no-lock --target "${dir}" 2>&1 >/dev/null)"; then
    fail "${snap}: restic restore failed: ${err:0:200}"; return
  fi
  pass "snapshot restored to scratch"

  # The staged tree was backed up by absolute path, so find the manifest wherever
  # restic placed it rather than assuming a fixed depth. backup.sh writes it as
  # restic-stage/manifest.json. Match that path: a file the user uploaded as
  # uploads/manifest.json must not be taken for it.
  local mfile
  mfile="$(find "${dir}" -path '*/restic-stage/manifest.json' -type f | head -1)"
  if [[ -z "${mfile}" ]]; then
    fail "${snap}: manifest.json not found in restored snapshot"; return
  fi
  jq -e . "${mfile}" >/dev/null 2>&1 || { fail "${snap}: manifest is not valid JSON"; return; }
  local base; base="$(dirname "${mfile}")"

  local dump_rel dump_sha dump_size engine
  dump_rel="$(jq -r '.dump.key'    "${mfile}")"
  dump_sha="$(jq -r '.dump.sha256' "${mfile}")"
  dump_size="$(jq -r '.dump.size'  "${mfile}")"
  engine="$(jq -r '.db.engine'     "${mfile}")"

  local dfile="${base}/${dump_rel}"
  [[ -f "${dfile}" ]] || { fail "${snap}: dump ${dump_rel} missing from snapshot"; return; }

  # ASSERT 1 — bytes intact.
  # Note restic ALREADY verifies chunk hashes on restore, so a mismatch here
  # would be surprising — it would mean the manifest disagrees with what was
  # backed up, i.e. the dump changed between hashing and snapshotting.
  local got_sha got_size
  got_sha="$(sha256_of "${dfile}")"; got_size="$(wc -c < "${dfile}" | tr -d ' ')"
  if [[ "${got_sha}" != "${dump_sha}" ]]; then
    fail "${snap}: dump sha256 MISMATCH (manifest=${dump_sha:0:16}… actual=${got_sha:0:16}…)"; return
  fi
  pass "dump sha256 matches manifest (${got_sha:0:16}…)"
  if [[ "${got_size}" != "${dump_size}" ]]; then
    fail "${snap}: dump size mismatch (manifest=${dump_size} actual=${got_size})"
  else
    pass "dump size matches manifest (${got_size} bytes)"
  fi

  # ASSERT 2 + 3 — restores to a working DB with complete data.
  if [[ "${engine}" == "sqlite" ]]; then
    local sdb="${dir}/scratch.db"; cp "${dfile}" "${sdb}"
    local integ
    integ="$(sqlite3 "${sdb}" 'PRAGMA integrity_check;' 2>&1 | head -1 || echo open-failed)"
    [[ "${integ}" == "ok" ]] || { fail "${snap}: restored DB failed integrity_check: ${integ}"; return; }
    pass "restored to scratch DB, integrity_check=ok"

    local tables; tables="$(jq -r '.db.row_counts | keys[]?' "${mfile}")"
    if [[ -z "${tables}" ]]; then
      log "  (no row counts in manifest — skipping row-count assertions)"
    else
      while read -r t; do
        [[ -n "$t" ]] || continue
        local want got
        want="$(jq -r --arg t "$t" '.db.row_counts[$t]' "${mfile}")"
        got="$(sqlite3 "${sdb}" "SELECT COUNT(*) FROM \"$(sql_ident "$t")\";" 2>/dev/null || echo ERR)"
        if [[ "${got}" != "${want}" ]]; then
          fail "${snap}: table '${t}' row count MISMATCH (manifest=${want} restored=${got})"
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
      note "NOTE: ${snap}: postgres restore skipped (PGVERIFY_SERVICE unset)"
      SKIPPED=$((SKIPPED+1))
    elif ! command -v pg_restore >/dev/null 2>&1; then
      log "  engine=postgres: pg_restore not installed, so the dump was NOT restored."
      note "NOTE: ${snap}: postgres restore skipped (pg_restore missing)"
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
        fail "${snap}: could not CREATE DATABASE ${pg_scratch} via service ${PGVERIFY_SERVICE}: ${pg_err:0:200}"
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
                fail "${snap}: table '${pg_qualified}' row count MISMATCH (manifest=${pg_want} restored=${pg_got})"
              else
                pass "table '${pg_qualified}' row count matches (${pg_got})"
              fi
            done <<< "${pg_tables}"
          fi
        else
          fail "${snap}: pg_restore FAILED, so the dump does not restore: ${pg_err:0:200}"
        fi

        # Always drop the scratch DB, pass or fail.
        psql "${pg_admin}" -q -c "DROP DATABASE IF EXISTS \"${pg_scratch}\";" >/dev/null 2>&1 || \
          log "  WARNING: could not drop scratch DB ${pg_scratch}; clean it up manually"
      fi
    fi
  else
    log "  engine=${engine}: unknown engine — checksum verified only"
    note "NOTE: ${snap}: unknown engine ${engine}, restore assertion skipped"
  fi

  # ASSERT 4 — uploads present and correct. No VersionId needed: the snapshot
  # itself is the point-in-time boundary.
  [[ ${SKIP_UPLOADS} -eq 1 ]] && { log "  (--skip-uploads)"; return; }
  local n; n="$(jq -r '.uploads.files|length' "${mfile}")"
  [[ "${n}" != "0" ]] || { log "  no uploads recorded"; return; }

  local ok=0 bad=0 i=0
  while [[ $i -lt $n ]]; do
    local rel want f
    rel="$(jq -r --argjson i "$i" '.uploads.files[$i].path' "${mfile}")"
    want="$(jq -r --argjson i "$i" '.uploads.files[$i].sha256' "${mfile}")"
    f="${base}/uploads/${rel}"
    if [[ ! -f "${f}" ]]; then
      bad=$((bad+1)); fail "${snap}: uploads/${rel} missing from snapshot"
    elif [[ "$(sha256_of "${f}")" != "${want}" ]]; then
      bad=$((bad+1)); fail "${snap}: uploads/${rel} sha256 MISMATCH"
    else ok=$((ok+1)); fi
    i=$((i+1))
  done
  if [[ ${bad} -eq 0 ]]; then pass "all ${ok} uploads file(s) verified by sha256"; fi
}

log ""; log "==> [3] verifying snapshots"
while read -r s; do
  [[ -n "${s}" ]] || continue
  verify_one "${s}" || true   # a failed check is counted in FAILURES; keep going
  # Free the scratch space before the next snapshot (the restore holds the whole tree).
  [[ ${KEEP_SCRATCH} -eq 1 ]] || rm -rf "${SCRATCH:?}/${s}"
done <<< "${TARGETS}"

log ""
SUMMARY="restore-verify(restic) ${REPO}: checked ${VERIFY_N} snapshot(s), ${FAILURES} failure(s), ${SKIPPED} not verified"
if [[ ${FAILURES} -eq 0 ]]; then
  log "OK: ${SUMMARY}"
  if [[ ${SKIPPED} -gt 0 ]]; then
    log "   NOTE: ${SKIPPED} snapshot(s) were NOT verified — see reasons above"
    log "   (typically a missing restore prerequisite, e.g. PGVERIFY_SERVICE unset)."
    if [[ ${SKIPPED} -ge ${VERIFY_N} ]]; then
      log ""
      log "FAIL: nothing was actually verified — this run proved nothing."
      FAILURES=1
    fi
  fi
  if [[ ${FAILURES} -eq 0 ]]; then
    log "   restic check passed and every verified snapshot restored and matched its manifest."
    exit 0
  fi
fi

log "FAIL: ${SUMMARY}"; log ""; log "--- failure report ---"; cat "${REPORT}"
send_alarm "ALARM: restic backup restore-verify FAILED" \
  "$(printf '%s\n\n%s\n' "${SUMMARY}" "$(cat "${REPORT}")")"
exit 1
