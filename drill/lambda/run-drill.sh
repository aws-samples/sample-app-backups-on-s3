#!/usr/bin/env bash
# drill/lambda/run-drill.sh: runs one track's restore-verify.sh inside the Lambda image.
#
# handler.py calls this with no arguments. Every setting comes from the
# environment, so the handler's command line is a fixed string:
#
#   DRILL_TRACK        aws-cli-sync, rclone or restic
#   DRILL_BUCKET       dump bucket (aws-cli-sync, rclone)
#   DRILL_REPO_BUCKET  restic repository bucket (restic)
#   DRILL_COUNT        recovery points to verify
#   MAX_AGE_HOURS      freshness limit (0 turns the check off)
#   SNS_TOPIC_ARN      alarm topic
#
# restore-verify.sh reads those same variables as its defaults.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "${DRILL_TRACK:-}" in
  aws-cli-sync|rclone|restic) ;;
  *) echo "run-drill.sh: DRILL_TRACK must be aws-cli-sync, rclone or restic" >&2; exit 2 ;;
esac

exec /bin/bash "${ROOT}/tracks/${DRILL_TRACK}/restore-verify.sh"
