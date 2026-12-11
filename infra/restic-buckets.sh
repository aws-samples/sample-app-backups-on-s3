#!/usr/bin/env bash
#
# infra/restic-buckets.sh — bucket setup for the RESTIC track.
#
# WARN: THIS IS DELIBERATELY NOT bucket-setup.sh. Do not point restic at the
#    dump-track bucket. The requirements are opposite, and the reason matters:
#
#    restic stores backups as content-addressed PACK FILES in a repository and
#    runs maintenance that needs to MUTATE that repository:
#      - `restic prune` DELETES pack files that are no longer referenced.
#        Object Lock makes objects append-only for the retention window, so
#        prune can never delete → the repository only ever grows.
#      - `restic check` / `restore` read arbitrary pack files ON DEMAND.
#        Glacier / Deep Archive objects are not randomly readable without an
#        explicit restore first. restic's own FAQ states it does not natively
#        support cold storage, keeps metadata in Standard, and gates Glacier
#        restore behind an experimental alpha (RESTIC_FEATURES=s3-restore)
#        whose restores can hang 1–42 hours.
#
#    => The restic REPOSITORY bucket gets: STANDARD, NO Object Lock,
#       NO archive lifecycle. (Versioning, BPA and SSE-S3 are still on — those
#       do not interfere with prune or check.)
#
# To get immutability/archival anyway, this script can also create a SECOND
# bucket to hold a COPY of the repository (via `restic copy` or S3 replication)
# which the primary never prunes. Object Lock and/or Deep Archive go THERE.
#
#    WARN: TRADEOFF, STATED UP FRONT — and it is subtler than "prune fails":
#
#       Running `restic prune` against an Object-Locked copy APPEARS TO SUCCEED.
#       restic deletes pack objects without a version id, which on a versioned
#       bucket only writes a DELETE MARKER; Object Lock forbids deleting the
#       underlying VERSION, but permits the marker. So prune prints "files
#       deleted" and "done", the repository index says the packs are gone, and
#       every byte is still there — locked, noncurrent, and billed. Nothing on
#       this bucket deletes them, so they stay billed after the lock lapses
#       until you delete them.
#
#       Verified live on this very script's buckets: after a prune reporting
#       "2/2 files deleted", the bucket still held 21 versions + 19 delete
#       markers and ~14 KB of supposedly-freed data.
#
#       A silent no-op is worse than an error, so: DO NOT prune the locked copy.
#       Treat it as write-and-verify only, and size the lock window against your
#       retention budget because storage there only grows.
#
#       `restic check` DOES work against the locked copy (verified live — it is
#       read-only). `repair` is untested here; do not rely on it.
#
# See docs/restic-immutability-tradeoff.md and tracks/restic/README.md.
#
# Usage:
#   ./restic-buckets.sh [--force] [--expected-account ID] <repo-bucket> [archive-copy-bucket] [lock-days]
#
#   --force   allow changes to a bucket that already exists. Without it the script
#             prints the bucket's state and stops: it overwrites the bucket policy
#             and lifecycle, and enabling Object Lock on an existing archive-copy
#             bucket cannot be undone.
#
# Examples:
#   # Repository bucket only (the common case)
#   ./restic-buckets.sh amzn-s3-demo-restic-repo
#
#   # Repository + an Object-Locked archive copy bucket (30-day GOVERNANCE lock)
#   ./restic-buckets.sh amzn-s3-demo-restic-repo amzn-s3-demo-restic-archive 30
#
# Re-runnable with --force.

set -euo pipefail

FORCE=0; EXPECTED_ACCOUNT="${EXPECTED_ACCOUNT:-}"
POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)            FORCE=1; shift ;;
    --expected-account) EXPECTED_ACCOUNT="${2:?}"; shift 2 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *)  POSITIONAL+=("$1"); shift ;;
  esac
done
set -- ${POSITIONAL[@]+"${POSITIONAL[@]}"}

REPO_BUCKET="${1:?Usage: restic-buckets.sh [--force] <repo-bucket> [archive-copy-bucket] [lock-days]}"
ARCHIVE_BUCKET="${2:-}"
LOCK_DAYS="${3:-30}"
REGION="${AWS_REGION:-us-east-1}"
[[ "${LOCK_DAYS}" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: lock-days must be a whole number of 1 or more" >&2; exit 2; }

# The expected account comes from --expected-account or EXPECTED_ACCOUNT. With
# neither, it is the account your credentials resolve to. A mismatch is a hard stop.
CALLER_ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
EXPECTED_ACCOUNT="${EXPECTED_ACCOUNT:-${CALLER_ACCOUNT}}"
echo "Caller account: ${CALLER_ACCOUNT} | region: ${REGION}"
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

# Refuse to touch a bucket that already exists unless --force was given. This
# script overwrites the bucket policy and lifecycle, and for the archive-copy
# bucket it enables Object Lock, which cannot be turned off.
preflight_bucket() {
  local b="$1" state
  state="$(bucket_state "${b}")"
  [[ "${state}" == "exists" ]] || return 0
  echo "Bucket ${b} already exists. Current state:"
  describe_existing "${b}"
  if [[ ${FORCE} -ne 1 ]]; then
    echo "REFUSING to change an existing bucket without --force." >&2
    exit 1
  fi
  echo "    --force given: continuing."
}
preflight_bucket "${REPO_BUCKET}"
[[ -z "${ARCHIVE_BUCKET}" ]] || preflight_bucket "${ARCHIVE_BUCKET}"

create_bucket_plain() {
  # No --object-lock-enabled-for-bucket here. Once Object Lock is enabled on a
  # bucket it cannot be disabled, so omitting it is the load-bearing decision.
  local b="$1"
  if aws s3api head-bucket --bucket "${b}" >/dev/null 2>&1; then
    echo "    bucket ${b} already exists — skipping create."
    return
  fi
  if [[ "${REGION}" == "us-east-1" ]]; then
    aws s3api create-bucket --bucket "${b}" --region "${REGION}" >/dev/null
  else
    aws s3api create-bucket --bucket "${b}" --region "${REGION}" \
      --create-bucket-configuration "LocationConstraint=${REGION}" >/dev/null
  fi
  echo "    created ${b}"
}

harden_bucket() {
  # Privacy, encryption and TLS-only baseline, shared by both buckets. Neither of these
  # interferes with restic's prune/check, unlike Object Lock and Glacier.
  local b="$1"
  aws s3api put-public-access-block --bucket "${b}" \
    --public-access-block-configuration \
      BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  aws s3api put-bucket-encryption --bucket "${b}" \
    --server-side-encryption-configuration '{
      "Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]
    }'
  # Versioning ON: cheap insurance against an accidental object deletion, and
  # it does NOT block prune (prune deletes the current version; the noncurrent
  # copy lingering is fine and is not archived).
  aws s3api put-bucket-versioning --bucket "${b}" \
    --versioning-configuration Status=Enabled
  # Refuse any request that is not over TLS. A Deny grants nothing, so Block
  # Public Access is not affected.
  aws s3api put-bucket-policy --bucket "${b}" \
    --policy "{
      \"Version\": \"2012-10-17\",
      \"Statement\": [{
        \"Sid\": \"DenyInsecureTransport\",
        \"Effect\": \"Deny\",
        \"Principal\": \"*\",
        \"Action\": \"s3:*\",
        \"Resource\": [\"arn:aws:s3:::${b}\", \"arn:aws:s3:::${b}/*\"],
        \"Condition\": { \"Bool\": { \"aws:SecureTransport\": \"false\" } }
      }]
    }"
}

# ---------------------------------------------------------------------------
# 1) The restic REPOSITORY bucket — STANDARD, no lock, no archive lifecycle.
# ---------------------------------------------------------------------------
echo "==> [1] restic repository bucket: ${REPO_BUCKET}"
create_bucket_plain "${REPO_BUCKET}"
harden_bucket "${REPO_BUCKET}"

# Deliberately NO put-object-lock-configuration.
# Deliberately NO archive transitions.
#
# WARN: BUT versioning needs a companion rule, and this is easy to get wrong:
#
#    `restic prune` deletes pack files WITHOUT specifying a version id. On a
#    VERSIONED bucket that does not remove the bytes — it just writes a DELETE
#    MARKER and demotes the real version to noncurrent. prune reports success,
#    the repository index says the packs are gone, and you keep paying for every
#    "pruned" byte indefinitely. Verified live: after a prune that claimed
#    "2/2 files deleted", the bucket still held 21 versions + 19 delete markers.
#
#    So the repo bucket MUST expire noncurrent versions, or prune never actually
#    reclaims storage. NoncurrentVersionExpiration is what makes prune real.
#    ExpiredObjectDeleteMarker then cleans up the leftover markers.
#
#    7 days gives you a window to recover from an accidental deletion while
#    still bounding cost. Set it to 1 if you want prune to reclaim promptly.
aws s3api put-bucket-lifecycle-configuration --bucket "${REPO_BUCKET}" \
  --lifecycle-configuration '{
    "Rules":[
      {
        "ID":"ExpirePrunedPackVersions",
        "Status":"Enabled",
        "Filter":{"Prefix":""},
        "NoncurrentVersionExpiration":{"NoncurrentDays":7},
        "Expiration":{"ExpiredObjectDeleteMarker":true}
      },
      {
        "ID":"AbortStaleMultipartUploads",
        "Status":"Enabled",
        "Filter":{"Prefix":""},
        "AbortIncompleteMultipartUpload":{"DaysAfterInitiation":7}
      }
    ]
  }'
echo "    STANDARD storage, Object Lock OFF, no archive lifecycle (prune/check must work)"
echo "    versioning ON, BPA all-on, SSE-S3, TLS-only policy"
echo "    noncurrent versions expire after 7d so prune actually reclaims storage"

# ---------------------------------------------------------------------------
# 2) OPTIONAL — the archive-copy bucket, where immutability actually goes.
# ---------------------------------------------------------------------------
if [[ -z "${ARCHIVE_BUCKET}" ]]; then
  echo
  echo "OK: restic repository bucket ready: s3://${REPO_BUCKET}"
  echo
  echo "Initialize the repo (restic will prompt for a password):"
  echo "   export RESTIC_REPOSITORY=s3:s3.${REGION}.amazonaws.com/${REPO_BUCKET}"
  echo "   restic init"
  echo
  echo "No archive-copy bucket requested. To add one later:"
  echo "   ./restic-buckets.sh --force ${REPO_BUCKET} <archive-bucket-name> 30"
  exit 0
fi

echo "==> [2] restic ARCHIVE COPY bucket: ${ARCHIVE_BUCKET} (Object Lock GOVERNANCE ${LOCK_DAYS}d)"
echo "    WARN: prune can NEVER run against this bucket while objects are locked."

# Enable Object Lock at creation (simplest path; it is one-way once enabled).
# harden_bucket below asserts versioning, which Object Lock requires.
if aws s3api head-bucket --bucket "${ARCHIVE_BUCKET}" >/dev/null 2>&1; then
  echo "    bucket ${ARCHIVE_BUCKET} already exists — skipping create."
else
  if [[ "${REGION}" == "us-east-1" ]]; then
    aws s3api create-bucket --bucket "${ARCHIVE_BUCKET}" --region "${REGION}" \
      --object-lock-enabled-for-bucket >/dev/null
  else
    aws s3api create-bucket --bucket "${ARCHIVE_BUCKET}" --region "${REGION}" \
      --create-bucket-configuration "LocationConstraint=${REGION}" \
      --object-lock-enabled-for-bucket >/dev/null
  fi
  echo "    created ${ARCHIVE_BUCKET} (Object Lock enabled at creation)"
fi
harden_bucket "${ARCHIVE_BUCKET}"

# GOVERNANCE (not COMPLIANCE) so the copy remains tearable-down with the bypass
# permission. COMPLIANCE here would be unrecoverable for the lock window.
aws s3api put-object-lock-configuration --bucket "${ARCHIVE_BUCKET}" \
  --object-lock-configuration \
    "ObjectLockEnabled=Enabled,Rule={DefaultRetention={Mode=GOVERNANCE,Days=${LOCK_DAYS}}}"

# NOTE ON GLACIER FOR THIS BUCKET: you *may* add a Deep Archive transition here,
# because nothing prunes or randomly reads this copy. It is commented out rather
# than enabled, because restoring a restic repo out of Deep Archive is slow and
# partially experimental — enable it consciously, not by default.
#
# aws s3api put-bucket-lifecycle-configuration --bucket "${ARCHIVE_BUCKET}" \
#   --lifecycle-configuration '{"Rules":[{"ID":"ArchiveCopyToDeepArchive","Status":"Enabled",
#     "Filter":{"Prefix":""},"Transitions":[{"Days":30,"StorageClass":"DEEP_ARCHIVE"}]}]}'

echo
echo "OK: restic buckets ready"
echo "   repository   : s3://${REPO_BUCKET}     (STANDARD, no lock, prunable)"
echo "   archive copy : s3://${ARCHIVE_BUCKET}  (Object Lock GOVERNANCE ${LOCK_DAYS}d, append-only)"
echo
echo "Flow:"
echo "   export RESTIC_REPOSITORY=s3:s3.${REGION}.amazonaws.com/${REPO_BUCKET}"
echo "   restic init && restic backup ...        # normal operation, prunable"
echo "   restic -r s3:s3.${REGION}.amazonaws.com/${ARCHIVE_BUCKET} init --from-repo \$RESTIC_REPOSITORY --copy-chunker-params"
echo "   restic -r s3:s3.${REGION}.amazonaws.com/${ARCHIVE_BUCKET} copy --from-repo \$RESTIC_REPOSITORY   # immutable copy"
echo
echo "WARN: Never run 'restic prune' against ${ARCHIVE_BUCKET}. It appears to succeed"
echo "    but only writes delete markers; the locked pack versions stay and stay"
echo "    billed, and nothing on this bucket expires them."
echo "    See docs/restic-immutability-tradeoff.md"
