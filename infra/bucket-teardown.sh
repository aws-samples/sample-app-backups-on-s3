#!/usr/bin/env bash
#
# infra/bucket-teardown.sh — tear down a backup bucket created by bucket-setup.sh.
#
# WHY THIS IS NOT JUST `aws s3 rb`:
# A versioned, Object-Locked bucket cannot be deleted until it is truly empty,
# and "empty" means EVERY version and EVERY delete marker is gone — not just the
# current objects. On top of that, versions still under Object Lock retention are
# protected from deletion, so a plain delete fails with:
#     AccessDenied ... object protected by object lock
#
# For GOVERNANCE mode you can override that with:
#     --bypass-governance-retention
# which requires the s3:BypassGovernanceRetention permission.
#
# WARN: For COMPLIANCE mode there is NO bypass. You must wait for every object's
#    retain-until-date to pass. Nobody — including the account root — can delete
#    early. The only escape is deleting the AWS account itself. This is why the
#    cookbook defaults to GOVERNANCE. See docs/object-lock-modes.md.
#
# Usage:
#   ./bucket-teardown.sh <bucket-name>            # dry run: shows what it would delete
#   ./bucket-teardown.sh <bucket-name> --execute  # delete, after you type the bucket name
#   ./bucket-teardown.sh <bucket-name> --execute --confirm <bucket-name>   # non-interactive
#
# --execute prints the account and bucket, then waits for you to type the bucket
# name. It deletes every version and delete marker and bypasses GOVERNANCE locks.
#
# Example:
#   ./bucket-teardown.sh amzn-s3-demo-backup-bucket --execute

set -euo pipefail

BUCKET="${1:?Usage: bucket-teardown.sh <bucket-name> [--execute [--confirm <bucket-name>]]}"
shift
EXECUTE=""; CONFIRM=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --execute) EXECUTE="--execute"; shift ;;
    --confirm) CONFIRM="${2:?}"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
REGION="${AWS_REGION:-us-east-1}"

if [[ "${EXECUTE}" != "--execute" ]]; then
  echo "DRY RUN (pass --execute to actually delete). Bucket: ${BUCKET}"
fi

CALLER_ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
echo "  account          : ${CALLER_ACCOUNT}"
echo "  bucket           : ${BUCKET}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/teardown.XXXXXXXX")"
trap 'rm -rf "${WORK}"' EXIT

# --- What are we about to destroy? -----------------------------------------
# Errors are shown, not hidden: an AccessDenied listing must not look like an
# empty bucket.
LOCK_MODE="NONE"
if LOCK_OUT="$(aws s3api get-object-lock-configuration --bucket "${BUCKET}" \
     --query 'ObjectLockConfiguration.Rule.DefaultRetention.Mode' --output text 2>&1)"; then
  LOCK_MODE="${LOCK_OUT}"
elif [[ "${LOCK_OUT}" != *ObjectLockConfigurationNotFoundError* ]]; then
  echo "ERROR: cannot read the Object Lock configuration of ${BUCKET}: ${LOCK_OUT}" >&2
  exit 1
fi
[[ "${LOCK_MODE}" == "None" ]] && LOCK_MODE="NONE"

if ! aws s3api list-object-versions --bucket "${BUCKET}" --output json > "${WORK}/versions.json" 2> "${WORK}/list.err"; then
  echo "ERROR: cannot list versions of ${BUCKET}: $(head -c 300 "${WORK}/list.err")" >&2
  exit 1
fi
# An empty bucket prints nothing, so default the counts to 0.
VERSION_COUNT="$(jq -r '(.Versions // []) | length' "${WORK}/versions.json" 2>/dev/null)"; VERSION_COUNT="${VERSION_COUNT:-0}"
MARKER_COUNT="$(jq -r '(.DeleteMarkers // []) | length' "${WORK}/versions.json" 2>/dev/null)"; MARKER_COUNT="${MARKER_COUNT:-0}"

echo "  Object Lock mode : ${LOCK_MODE}"
echo "  object versions  : ${VERSION_COUNT}"
echo "  delete markers   : ${MARKER_COUNT}"

if [[ "${LOCK_MODE}" == "COMPLIANCE" ]]; then
  echo
  echo "WARN: COMPLIANCE mode: locked versions CANNOT be deleted before their" >&2
  echo "    retain-until-date, by anyone. If any version is still within" >&2
  echo "    retention, this teardown will fail until that date passes." >&2
fi

if [[ "${EXECUTE}" != "--execute" ]]; then
  echo
  echo "Would run: delete all versions + delete markers, then delete-bucket."
  exit 0
fi

# --- Confirm: type the bucket name -------------------------------------------
echo
echo "This permanently deletes ${VERSION_COUNT} version(s) and ${MARKER_COUNT} delete marker(s)"
echo "in bucket ${BUCKET} (account ${CALLER_ACCOUNT}), bypassing GOVERNANCE locks."
if [[ -n "${CONFIRM}" ]]; then
  typed="${CONFIRM}"
else
  printf 'Type the bucket name to continue: '
  read -r typed || typed=""
fi
if [[ "${typed}" != "${BUCKET}" ]]; then
  echo "ERROR: confirmation did not match the bucket name. Nothing was deleted." >&2
  exit 1
fi

# --- 1) Delete every object VERSION and DELETE MARKER ------------------------
# --bypass-governance-retention overrides GOVERNANCE locks (needs
# s3:BypassGovernanceRetention).
#
# WARN: It must only be passed on buckets that actually have Object Lock ENABLED.
#    On a bucket without Object Lock, S3 rejects the request outright with
#    "InvalidArgument: x-amz-bypass-governance-retention is only applicable to
#    Object Lock enabled buckets" — so a blanket flag breaks teardown of the
#    restic repository bucket (which deliberately has no Object Lock).
#    Caught in live testing.
#
# `delete-objects` takes up to 1000 keys per call and reads them from JSON, so
# keys with spaces or other odd characters survive. Versions and markers both go
# through it. Any per-key error in the response stops the script.
BYPASS=()
if [[ "${LOCK_MODE}" != "NONE" ]]; then
  BYPASS=(--bypass-governance-retention)
fi

delete_batches() {  # delete_batches JQ_PATH LABEL
  local n="$3" chunk resp errs
  [[ "${n}" != "0" ]] || return 0
  echo "==> deleting ${n} $2"
  jq -c --arg k "$1" '.[$k] // [] | map({Key, VersionId}) | . as $a
        | [range(0; length; 1000)] | map($a[.:.+1000])[] | {Objects: ., Quiet: true}' "${WORK}/versions.json" \
  | while IFS= read -r chunk; do
      resp="$(aws s3api delete-objects --bucket "${BUCKET}" --delete "${chunk}" \
                ${BYPASS[@]+"${BYPASS[@]}"} --output json)" || exit 1
      errs="$(printf '%s' "${resp}" | jq -r '(.Errors // []) | length' 2>/dev/null || echo 0)"
      if [[ "${errs:-0}" != "0" ]]; then
        echo "ERROR: ${errs} delete(s) failed; first: $(printf '%s' "${resp}" | jq -c '.Errors[0]')" >&2
        exit 1
      fi
    done
}
delete_batches Versions "object version(s)" "${VERSION_COUNT}"
delete_batches DeleteMarkers "delete marker(s)" "${MARKER_COUNT}"

# --- 3) Delete the now-empty bucket ----------------------------------------
echo "==> delete-bucket ${BUCKET}"
aws s3api delete-bucket --bucket "${BUCKET}" --region "${REGION}"
echo "OK: ${BUCKET} deleted."

# NOTE: if you deployed via CloudFormation, the template sets
# DeletionPolicy: Retain on the bucket, so deleting the stack leaves the bucket
# behind on purpose. Empty + delete the bucket with this script, then:
#   aws cloudformation delete-stack --stack-name <name>
