"""Lambda handler for the restore drill.

Runs run-drill.sh, which runs tracks/<track>/restore-verify.sh, and turns its exit code into a Lambda
result. A non-zero exit raises, so the function's Errors metric rises, which is
what the CloudWatch alarm in restore-drill-lambda.cfn.yaml watches. The script
publishes its own SNS alarm for failed checks; this handler adds one for the
case where the script never gets to speak: a timeout or a crash.

Configuration comes from environment variables set by the CloudFormation
template. An invocation event may override two of them:

    {"track": "restic", "count": 3}

Environment variables:
    TRACK                     aws-cli-sync (default), rclone or restic
    COUNT                     recovery points to verify (default 2)
    MAX_AGE_HOURS             fail if the newest backup is older (default 48)
    BACKUP_BUCKET             dump-track bucket (aws-cli-sync, rclone)
    RESTIC_REPO_BUCKET        restic repository bucket (restic)
    RESTIC_PASSWORD_SECRET_ARN  Secrets Manager secret holding the restic password
    SNS_TOPIC_ARN             alarm topic
"""

import os
import subprocess  # nosec B404 - runs the bundled run-drill.sh only

import boto3

TRACKS = ("aws-cli-sync", "rclone", "restic")
# Time to leave for the handler's own work after the script is stopped.
HEADROOM_SECONDS = 20


def _alarm(topic_arn, subject, message):
    """Publish to the topic's own Region. Never raises: the caller is already failing."""
    if not topic_arn:
        return
    try:
        region = topic_arn.split(":")[3]
        boto3.client("sns", region_name=region).publish(
            TopicArn=topic_arn, Subject=subject[:99], Message=message[:200000]
        )
    except Exception as exc:  # noqa: BLE001
        print(f"could not publish the SNS alarm: {exc}")


def handler(event, context):
    event = event or {}
    track = event.get("track") or os.environ.get("TRACK", "aws-cli-sync")
    if track not in TRACKS:
        raise ValueError(f"track must be one of {TRACKS}, got {track!r}")
    count = int(event.get("count") or os.environ.get("COUNT", "2"))
    if count < 1:
        raise ValueError("count must be 1 or more")
    topic = os.environ.get("SNS_TOPIC_ARN", "")

    # Every setting goes to the script as an environment variable, so the command
    # below is a fixed string. run-drill.sh checks DRILL_TRACK again before it runs.
    # /tmp is the only writable path in Lambda.
    env = dict(os.environ, HOME="/tmp", TMPDIR="/tmp", DRILL_TRACK=track, DRILL_COUNT=str(count))  # nosec B108
    max_age = os.environ.get("MAX_AGE_HOURS", "")
    if max_age:
        # A whole number of hours. 0 turns the freshness check off, as in the template.
        if not (max_age.isascii() and max_age.isdigit()):
            raise ValueError(f"MAX_AGE_HOURS must be a whole number of hours, got {max_age!r}")
        env["MAX_AGE_HOURS"] = str(int(max_age))
    if track == "restic":
        repo_bucket = os.environ.get("RESTIC_REPO_BUCKET", "")
        if not repo_bucket:
            raise ValueError("RESTIC_REPO_BUCKET is not set")
        env["DRILL_REPO_BUCKET"] = repo_bucket
        secret_arn = os.environ.get("RESTIC_PASSWORD_SECRET_ARN", "")
        if not secret_arn:
            raise ValueError("RESTIC_PASSWORD_SECRET_ARN is not set")
        env["RESTIC_PASSWORD"] = boto3.client("secretsmanager").get_secret_value(
            SecretId=secret_arn
        )["SecretString"]
    else:
        bucket = os.environ.get("BACKUP_BUCKET", "")
        if not bucket:
            raise ValueError("BACKUP_BUCKET is not set")
        env["DRILL_BUCKET"] = bucket

    budget = max(30, int(context.get_remaining_time_in_millis() / 1000) - HEADROOM_SECONDS)
    try:
        proc = subprocess.run(  # nosec B603 - fixed command, no shell, no arguments
            ["/bin/bash", "/var/task/run-drill.sh"],
            env=env,
            capture_output=True,
            text=True,
            timeout=budget,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout
        if isinstance(out, bytes):
            out = out.decode(errors="replace")
        tail = (out or "")[-2000:]
        msg = f"restore drill ({track}) did not finish in {budget}s and was stopped.\n\n{tail}"
        print(msg)
        _alarm(topic, f"ALARM: restore drill timed out ({track})", msg)
        raise RuntimeError(f"restore drill timed out after {budget}s") from exc

    # CloudWatch Logs keeps the full transcript.
    print(proc.stdout)
    if proc.stderr:
        print(proc.stderr)
    if proc.returncode != 0:
        if proc.returncode == 2:
            # Exit 2 is a usage error or a missing tool: the script raised no alarm.
            msg = f"restore drill ({track}) exited 2 (usage or missing tool).\n\n{proc.stderr[-2000:]}"
            _alarm(topic, f"ALARM: restore drill could not start ({track})", msg)
        raise RuntimeError(
            f"restore-verify.sh ({track}) exited {proc.returncode}: {proc.stdout[-500:]}"
        )
    return {"ok": True, "track": track, "count": count}
