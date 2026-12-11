#!/usr/bin/env bash
#
# infra/bucket-setup.sh — AWS CLI version of the main part of bucket.cfn.yaml.
#
# Creates/configures the DUMP-TRACK backup bucket (aws-cli-sync + rclone):
#   versioning ON, Object Lock (GOVERNANCE default), Block Public Access ON,
#   SSE-S3, and two lifecycle rules: backups/ dumps archived by age, superseded
#   uploads/ versions archived once noncurrent, with an expiration rule at
#   upload-version-expire-days. Locked versions are skipped; see README.md
#   (Step 1, Step 3, and Costs).
#
# Not the same as the template: this script creates no access-log bucket, turns
# on no server access logging, and sets no bucket ownership controls.
#
# Re-runnable: each step re-asserts desired state. Re-running against a bucket
# this script created needs --force, because the script cannot tell its own
# bucket from someone else's.
#
# NOTE: This is for the DUMP tracks only. The restic repository bucket must NOT
# be configured this way (no Object Lock, no archive lifecycle) — see
# docs/restic-immutability-tradeoff.md.
#
# Usage:
#   ./bucket-setup.sh [flags] <bucket-name> [GOVERNANCE|COMPLIANCE] [retention-days] \
#                     [noncurrent-transition-days] [dump-archive-days] \
#                     [min-archive-bytes] [upload-version-expire-days]
# Flags:
#   --force                     Allow the script to change a bucket that already
#                               exists. Without it the script reads the bucket's
#                               state, prints it and stops. Enabling Object Lock
#                               on an existing bucket cannot be undone, and the
#                               policy and lifecycle are overwritten.
#   --expected-account ID       Stop unless the caller is this account. Default:
#                               the account your credentials resolve to.
#   --confirm-compliance NAME   Non-interactive confirmation for COMPLIANCE mode
#                               (NAME must equal the bucket name). Interactively
#                               you are asked to type the bucket name.
# Example:
#   ./bucket-setup.sh amzn-s3-demo-backup-bucket GOVERNANCE 30 30 30 131072 365
#
# dump-archive-days: set it above the longest backup outage you would tolerate.
# If nightly backups stop for longer than this, the newest dump is archived too.
# upload-version-expire-days: refused below retention-days, and below
# noncurrent-transition-days + 180 (Deep Archive early-deletion charge).
#
# WARN: COMPLIANCE mode is IRREVERSIBLE: a locked version cannot be deleted by
#    anyone (including root) until retention expires. Use GOVERNANCE for demos.
#    The script makes you type the bucket name before it applies COMPLIANCE.

set -euo pipefail

# --- Flags, then positional arguments ---------------------------------------
FORCE=0; EXPECTED_ACCOUNT="${EXPECTED_ACCOUNT:-}"; CONFIRM_COMPLIANCE=""
POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)              FORCE=1; shift ;;
    --expected-account)   EXPECTED_ACCOUNT="${2:?}"; shift 2 ;;
    --confirm-compliance) CONFIRM_COMPLIANCE="${2:?}"; shift 2 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *)  POSITIONAL+=("$1"); shift ;;
  esac
done
set -- ${POSITIONAL[@]+"${POSITIONAL[@]}"}

# --- Configuration ----------------------------------------------------------
BUCKET="${1:?Usage: bucket-setup.sh [--force] <bucket-name> [mode] [retention-days] [noncurrent-days] [dump-archive-days] [min-archive-bytes] [upload-version-expire-days]}"
OBJECT_LOCK_MODE="${2:-GOVERNANCE}"
RETENTION_DAYS="${3:-30}"
NONCURRENT_DAYS="${4:-30}"
DUMP_ARCHIVE_DAYS="${5:-30}"
# 128 KB — matches S3's own default floor for lifecycle transitions. See the
# lifecycle step below for why archiving smaller objects costs more than it saves.
MIN_ARCHIVE_BYTES="${6:-131072}"
# Expiration rule for superseded uploads/ versions, in days since they became
# noncurrent. A locked version is skipped. Default 365: >= the default retention
# (so the default lock has lapsed) and >= 180 days past the 30-day transition
# (Deep Archive minimum). A legal hold or extended retention keeps the version.
UPLOAD_VERSION_EXPIRE_DAYS="${7:-365}"
REGION="${AWS_REGION:-us-east-1}"
[[ "${OBJECT_LOCK_MODE}" == "GOVERNANCE" || "${OBJECT_LOCK_MODE}" == "COMPLIANCE" ]] \
  || { echo "ERROR: mode must be GOVERNANCE or COMPLIANCE (got '${OBJECT_LOCK_MODE}')" >&2; exit 2; }

# --- Preflight: confirm identity, region, and guard the target account ------
# WHY: stop before touching S3 if credentials point at the wrong account. The
# expected account comes from --expected-account or EXPECTED_ACCOUNT; if you give
# neither, it is the account your credentials resolve to, so a first run prints
# no warning. A mismatch is a hard stop.
CALLER_ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
EXPECTED_ACCOUNT="${EXPECTED_ACCOUNT:-${CALLER_ACCOUNT}}"
echo "Caller account: ${CALLER_ACCOUNT} | region: ${REGION} | bucket: ${BUCKET}"
if [[ "${CALLER_ACCOUNT}" != "${EXPECTED_ACCOUNT}" ]]; then
  echo "ERROR: caller account ${CALLER_ACCOUNT} != expected ${EXPECTED_ACCOUNT}." >&2
  echo "       Use the intended credentials, or pass --expected-account ${CALLER_ACCOUNT}." >&2
  exit 1
fi

# Describe an existing bucket so the operator can see what this script would
# overwrite. Read-only calls.
describe_existing() {
  local b="$1" v lock rules
  v="$(aws s3api get-bucket-versioning --bucket "${b}" --query Status --output text 2>/dev/null || echo unknown)"
  lock="$(aws s3api get-object-lock-configuration --bucket "${b}" \
            --query 'ObjectLockConfiguration.Rule.DefaultRetention.[Mode,Days]' --output text 2>/dev/null || echo none)"
  rules="$(aws s3api get-bucket-lifecycle-configuration --bucket "${b}" \
            --query 'Rules[].ID' --output text 2>/dev/null || echo none)"
  echo "    versioning     : ${v}"
  echo "    object lock    : ${lock}"
  echo "    lifecycle rules: ${rules}"
}

# head-bucket tells three cases apart: it exists and is yours (exit 0), it does
# not exist (404), or something else (403 = the name belongs to another account,
# or your credentials cannot see it). Only the 404 case is safe to create.
bucket_state() {  # prints: exists | missing ; exits on anything else
  local out
  if out="$(aws s3api head-bucket --bucket "$1" 2>&1)"; then echo exists; return; fi
  case "${out}" in
    *"(404)"*|*"Not Found"*) echo missing ;;
    *) echo "ERROR: cannot tell whether bucket $1 is yours: ${out}" >&2
       echo "       A 403 usually means the name is owned by another account." >&2
       exit 1 ;;
  esac
}

# --- Preflight: read the bucket before changing it --------------------------
# Object Lock cannot be turned off, and this script overwrites the bucket policy
# and lifecycle. Pointed at a bucket that already holds data (the restic repo, for
# example), that would lock it for good. So: read its state, show it, and stop
# unless --force is given.
BUCKET_STATE="$(bucket_state "${BUCKET}")"
if [[ "${BUCKET_STATE}" == "exists" ]]; then
  echo "Bucket ${BUCKET} already exists. Current state:"
  describe_existing "${BUCKET}"
  if [[ ${FORCE} -ne 1 ]]; then
    echo >&2
    echo "REFUSING to change an existing bucket without --force." >&2
    echo "  This script turns on Object Lock (irreversible) and overwrites the bucket" >&2
    echo "  policy and lifecycle rules. Re-run with --force if that is what you want." >&2
    exit 1
  fi
  echo "    --force given: continuing."
fi

# Expiring a noncurrent version before its retention ends does nothing while
# the lock holds (S3 skips locked versions), so refuse it as a
# misconfiguration. Expiring it less than 180 days after the Deep Archive
# transition incurs the early-deletion charge, so refuse that too.
# Decimal only, no leading zeros: bash reads "08" as invalid octal and "0210"
# as 136, which would slip past the checks below.
for n in "${RETENTION_DAYS}" "${NONCURRENT_DAYS}" "${DUMP_ARCHIVE_DAYS}" "${MIN_ARCHIVE_BYTES}" "${UPLOAD_VERSION_EXPIRE_DAYS}"; do
  [[ "${n}" =~ ^(0|[1-9][0-9]*)$ ]] || { echo "ERROR: decimal integer arguments only, no leading zeros (got '${n}')" >&2; exit 2; }
done
# A value of 0 would fail at the first S3 call that uses it, after the bucket exists
# with Object Lock on. Refuse here, before anything is created.
if (( RETENTION_DAYS < 1 )); then
  echo "ERROR: retention-days must be at least 1 (got ${RETENTION_DAYS})." >&2; exit 2
fi
if (( NONCURRENT_DAYS < 1 )); then
  echo "ERROR: noncurrent-transition-days must be at least 1 (got ${NONCURRENT_DAYS})." >&2; exit 2
fi
if (( UPLOAD_VERSION_EXPIRE_DAYS < RETENTION_DAYS )); then
  echo "ERROR: upload-version-expire-days (${UPLOAD_VERSION_EXPIRE_DAYS}) < retention-days (${RETENTION_DAYS})." >&2
  exit 2
fi
if (( UPLOAD_VERSION_EXPIRE_DAYS < NONCURRENT_DAYS + 180 )); then
  echo "ERROR: upload-version-expire-days (${UPLOAD_VERSION_EXPIRE_DAYS}) must be at least noncurrent-transition-days + 180 ($(( NONCURRENT_DAYS + 180 ))): Deep Archive bills a 180-day minimum." >&2
  exit 2
fi

if [[ "${OBJECT_LOCK_MODE}" == "COMPLIANCE" ]]; then
  echo "WARN: COMPLIANCE mode: locked versions cannot be deleted early by ANYONE, including root," >&2
  echo "      for ${RETENTION_DAYS} days. Only closing the AWS account removes them." >&2
  if [[ -n "${CONFIRM_COMPLIANCE}" ]]; then
    typed="${CONFIRM_COMPLIANCE}"
  else
    printf 'Type the bucket name (%s) to confirm COMPLIANCE mode: ' "${BUCKET}" >&2
    read -r typed || typed=""
  fi
  if [[ "${typed}" != "${BUCKET}" ]]; then
    echo "ERROR: confirmation did not match the bucket name. Nothing was changed." >&2
    exit 1
  fi
fi

# ---------------------------------------------------------------------------
# 1) Create the bucket WITH Object Lock enabled at creation time.
#
# aws s3api create-bucket --object-lock-enabled-for-bucket
#   Enabling Object Lock at creation is the simplest path (it can also be
#   enabled later on an existing versioned bucket). Either way it is one-way:
#   once enabled, Object Lock cannot be disabled and versioning cannot be
#   suspended. Object Lock protects a specific object *version*, so it only
#   works on a versioned bucket; step 2 asserts versioning explicitly.
#
# Existing buckets: the preflight above stops here unless --force was given.
#
# Region note: us-east-1 must NOT be given a LocationConstraint; every other
# region must. We branch accordingly.
# ---------------------------------------------------------------------------
echo "==> [1/5] create-bucket (Object Lock enabled)"
if [[ "${BUCKET_STATE}" == "exists" ]]; then
  echo "    bucket already exists (--force): skipping create."
else
  if [[ "${REGION}" == "us-east-1" ]]; then
    aws s3api create-bucket \
      --bucket "${BUCKET}" \
      --region "${REGION}" \
      --object-lock-enabled-for-bucket
  else
    aws s3api create-bucket \
      --bucket "${BUCKET}" \
      --region "${REGION}" \
      --create-bucket-configuration "LocationConstraint=${REGION}" \
      --object-lock-enabled-for-bucket
  fi
fi

# ---------------------------------------------------------------------------
# 2) Assert versioning = Enabled.
#
# aws s3api put-bucket-versioning
#   Required for Object Lock (and independently valuable: overwrites/deletes
#   become new versions / delete markers, so prior bytes survive). Setting it
#   to Enabled when already Enabled is a no-op — safe to re-run.
# ---------------------------------------------------------------------------
echo "==> [2/5] put-bucket-versioning (Enabled)"
aws s3api put-bucket-versioning \
  --bucket "${BUCKET}" \
  --versioning-configuration Status=Enabled

# ---------------------------------------------------------------------------
# 3) Set the DEFAULT Object Lock retention.
#
# aws s3api put-object-lock-configuration
#   Applies a default retention (Mode + Days) to every new object version, so
#   the backup scripts don't have to set per-object retention. Mode is
#   GOVERNANCE (bypassable with s3:BypassGovernanceRetention) or COMPLIANCE
#   (unbypassable, unshortenable — irreversible). Days and Years are mutually
#   exclusive; we use Days. Re-running overwrites the default with whatever
#   mode and days you pass this time, including one you set by hand with
#   put-object-lock-configuration. Existing locks are unaffected.
# ---------------------------------------------------------------------------
echo "==> [3/5] put-object-lock-configuration (${OBJECT_LOCK_MODE}, ${RETENTION_DAYS}d)"
aws s3api put-object-lock-configuration \
  --bucket "${BUCKET}" \
  --object-lock-configuration \
    "ObjectLockEnabled=Enabled,Rule={DefaultRetention={Mode=${OBJECT_LOCK_MODE},Days=${RETENTION_DAYS}}}"

# ---------------------------------------------------------------------------
# 4) Block Public Access (all four) + default SSE-S3 encryption.
#
# aws s3api put-public-access-block
#   Backups are never public. All four controls true.
# aws s3api put-bucket-encryption
#   Default at-rest encryption SSE-S3 (AES256). BucketKeyEnabled only takes
#   effect with SSE-KMS; it does nothing for SSE-S3 and is set so a later
#   switch to SSE-KMS gets Bucket Keys. SSE-KMS is a documented upgrade.
# Both are declarative overwrites — idempotent.
# ---------------------------------------------------------------------------
echo "==> [4/5] put-public-access-block + put-bucket-encryption + TLS-only bucket policy"
aws s3api put-public-access-block \
  --bucket "${BUCKET}" \
  --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

aws s3api put-bucket-encryption \
  --bucket "${BUCKET}" \
  --server-side-encryption-configuration '{
    "Rules": [
      {
        "ApplyServerSideEncryptionByDefault": { "SSEAlgorithm": "AES256" },
        "BucketKeyEnabled": true
      }
    ]
  }'

# Refuse any request that is not over TLS. A Deny grants nothing, so Block
# Public Access (above) is not affected.
aws s3api put-bucket-policy \
  --bucket "${BUCKET}" \
  --policy "{
    \"Version\": \"2012-10-17\",
    \"Statement\": [{
      \"Sid\": \"DenyInsecureTransport\",
      \"Effect\": \"Deny\",
      \"Principal\": \"*\",
      \"Action\": \"s3:*\",
      \"Resource\": [\"arn:aws:s3:::${BUCKET}\", \"arn:aws:s3:::${BUCKET}/*\"],
      \"Condition\": { \"Bool\": { \"aws:SecureTransport\": \"false\" } }
    }]
  }"

# ---------------------------------------------------------------------------
# 5) Lifecycle — tier ONLY the copies nothing reads back to Deep Archive.
#
# aws s3api put-bucket-lifecycle-configuration
#
# TWO rules, because the two kinds of data here age differently. This is the
# subtle part, so it is spelled out:
#
#   1. DUMPS (backups/) use a UNIQUE key per run
#      (backups/2026-09-28/app-20260928T170609Z.dump). Each key is written
#      exactly once, so it has exactly ONE version and that version is CURRENT
#      forever — it NEVER becomes noncurrent. A NoncurrentVersionTransitions
#      rule would therefore NEVER fire on a dump, leaving every nightly dump in
#      Standard indefinitely (correctness + cost bug). Dumps must be archived by
#      AGE, via "Transitions" + "Days".
#      The drill reads the newest + one older backup. While backups run nightly
#      both are younger than dump-archive-days and still in Standard. If backups
#      stop for longer than that, the newest dump is archived too, and the drill
#      reports SKIPPED and exits non-zero.
#
#   2. UPLOADS (uploads/) sync to a STABLE key per file (uploads/report.txt).
#      Re-uploading a changed file creates a new CURRENT version and demotes the
#      old bytes to NONCURRENT. The current version is live data and must stay in
#      Standard; only superseded versions should be archived. So uploads use
#      "NoncurrentVersionTransitions" + "NoncurrentDays", plus a
#      "NoncurrentVersionExpiration" meant to stop superseded versions piling
#      up. Locked versions are skipped; see README.md Costs.
#
# WARN: THE 128 KB FLOOR (third subtlety, and easy to miss):
#    Since September 2024 S3 will NOT transition objects smaller than 128 KB to
#    ANY storage class by default. A small app's SQLite dump is often well under
#    that, so the archive rule can silently do nothing. S3 reports the active
#    floor back to you as "TransitionDefaultMinimumObjectSize" in the
#    put-bucket-lifecycle-configuration response.
#
#    The default is usually CORRECT: each transition costs a request, Glacier
#    classes add ~40 KB per-object metadata (32 KB at archive rate + 8 KB at
#    Standard), and Deep Archive bills a 180-day minimum. Archiving a 12 KB dump
#    costs MORE than leaving it in Standard.
#
#    So we set ObjectSizeGreaterThan EXPLICITLY (default 128 KB) instead of
#    relying on an invisible default — the threshold should be visible in the
#    config you read. Note the Filter must use "And" to combine Prefix with a
#    size condition.
#
# Either way the principle holds: the copy you would actually restore stays in
# Standard. Never gate the primary restore path behind a Glacier retrieval.
#
# Rule 3 aborts stale multipart uploads bucket-wide — orphaned parts are billed
# but don't show up in a normal object listing.
# ---------------------------------------------------------------------------
echo "==> [5/5] put-bucket-lifecycle-configuration"
echo "    backups/ dumps -> DEEP_ARCHIVE after ${DUMP_ARCHIVE_DAYS}d (by age)"
echo "    uploads/ superseded versions -> DEEP_ARCHIVE after ${NONCURRENT_DAYS}d, expiration rule at ${UPLOAD_VERSION_EXPIRE_DAYS}d noncurrent (locked versions are skipped)"
aws s3api put-bucket-lifecycle-configuration \
  --bucket "${BUCKET}" \
  --lifecycle-configuration "{
    \"Rules\": [
      {
        \"ID\": \"OldDumpsToDeepArchive\",
        \"Status\": \"Enabled\",
        \"Filter\": { \"And\": {
          \"Prefix\": \"backups/\",
          \"ObjectSizeGreaterThan\": ${MIN_ARCHIVE_BYTES}
        } },
        \"Transitions\": [
          { \"Days\": ${DUMP_ARCHIVE_DAYS}, \"StorageClass\": \"DEEP_ARCHIVE\" }
        ],
        \"NoncurrentVersionTransitions\": [
          { \"NoncurrentDays\": ${NONCURRENT_DAYS}, \"StorageClass\": \"DEEP_ARCHIVE\" }
        ]
      },
      {
        \"ID\": \"SupersededUploadVersionsToDeepArchive\",
        \"Status\": \"Enabled\",
        \"Filter\": { \"Prefix\": \"uploads/\" },
        \"NoncurrentVersionTransitions\": [
          { \"NoncurrentDays\": ${NONCURRENT_DAYS}, \"StorageClass\": \"DEEP_ARCHIVE\" }
        ],
        \"NoncurrentVersionExpiration\": { \"NoncurrentDays\": ${UPLOAD_VERSION_EXPIRE_DAYS} }
      },
      {
        \"ID\": \"AbortStaleMultipartUploads\",
        \"Status\": \"Enabled\",
        \"Filter\": { \"Prefix\": \"\" },
        \"AbortIncompleteMultipartUpload\": { \"DaysAfterInitiation\": 7 }
      }
    ]
  }"

echo
echo "OK: bucket ${BUCKET} configured:"
echo "   versioning=Enabled  object-lock=${OBJECT_LOCK_MODE}/${RETENTION_DAYS}d"
echo "   BPA=all-on  encryption=SSE-S3  policy=TLS-only"
echo "   lifecycle: backups/ dumps -> DEEP_ARCHIVE@${DUMP_ARCHIVE_DAYS}d (by age)"
echo "              uploads/ superseded versions -> DEEP_ARCHIVE@${NONCURRENT_DAYS}d, expiration rule@${UPLOAD_VERSION_EXPIRE_DAYS}d"
echo
echo "Verify with:"
echo "   aws s3api get-bucket-versioning        --bucket ${BUCKET}"
echo "   aws s3api get-object-lock-configuration --bucket ${BUCKET}"
echo "   aws s3api get-public-access-block       --bucket ${BUCKET}"
echo "   aws s3api get-bucket-encryption         --bucket ${BUCKET}"
echo "   aws s3api get-bucket-policy             --bucket ${BUCKET}"
echo "   aws s3api get-bucket-lifecycle-configuration --bucket ${BUCKET}"
