# drill/: the scheduled restore-verification drill

The per-track `restore-verify.sh` scripts do the verifying. This directory makes
them run on a schedule somewhere **other than the machine being backed up**.

## Why it must run off-host

The obvious implementation is a cron job on the app host. If that host dies, so
does the job that was supposed to tell you the backups are bad, and you find out
during the restore. Run the drill somewhere else:

| Option | Use when | Trade-off |
|---|---|---|
| **GitHub Actions** ([`restore-drill.yml`](restore-drill.yml)) | code already lives in GitHub | needs OIDC trust setup; runner is outside your VPC |
| **EventBridge Scheduler → Lambda** ([`lambda/`](lambda/)) | you want it all inside AWS | more infra; the 30-minute Lambda cap bounds dump size ([AWS docs: gettingstarted limits](https://docs.aws.amazon.com/lambda/latest/dg/gettingstarted-limits.html)) |
| cron on a *different* host | no CI, no Lambda | nothing tells you when it stops running |

---

## What the drill asserts

Every track runs the same four assertions against the **newest and one older**
recovery point; restic adds a fifth:

| # | Assertion | Catches |
|---|---|---|
| 1 | dump `sha256` + size match manifest | bit rot, truncation, wrong object |
| 2 | dump restores: SQLite `integrity_check`, or `pg_restore --exit-on-error` into a scratch DB | intact bytes that aren't a usable DB |
| 3 | per-table row counts match manifest | mid-write dump, partial data |
| 4 | uploads `sha256` at the recorded version | missing, overwritten, or corrupt user files |
| 5 | `restic check --read-data-subset` (restic only) | rot in packs no restore touched |

**Why two recovery points:** verifying only the latest hides a regression that
started days ago. When the newest *does* fail, the older result tells you
immediately whether you still have a good copy.

The drill also checks that backups are still being taken: it fails when the
newest recovery point is older than `--max-age-hours` (default 48; `0` turns the
check off). Without it, a stopped backup job keeps passing on old recovery points
until they reach Deep Archive.

Exit codes: `0` all verified, `1` a failure (SNS alarm published), `2` a usage
error or a missing tool, before any AWS call. Anything that goes wrong after the
drill starts exits `1` and alarms: a listing error, wrong credentials, no backups
found, an unreachable restic repository, or stale backups. Archived (Glacier/Deep
Archive) recovery points, and archived or expired `uploads/` versions, are
reported **SKIPPED**, not failed, but a run where *nothing* was verified exits
non-zero. The alarm goes to the topic's own Region, whatever the CLI's default
Region is.

Postgres recovery points need a scratch server. Put a service entry for it in
`pg_service.conf`, keep the password in a `PGPASSFILE`, and set
`PGVERIFY_SERVICE` to the service name (plus `postgresql-client` on the runner;
uncomment it in the workflow). Keep the password out of any connection string: the
service file holds the named parameters ([PostgreSQL docs: libpq pgservice](https://www.postgresql.org/docs/current/libpq-pgservice.html)) and the password file
holds the password. ([PostgreSQL docs: libpq pgpass](https://www.postgresql.org/docs/current/libpq-pgpass.html)) Without `PGVERIFY_SERVICE` they are reported as not
verified rather than passed.

---

## Option A: GitHub Actions

Copy [`restore-drill.yml`](restore-drill.yml) to `.github/workflows/` in a
repository that also contains the `tracks/` directory, because the workflow checks
out the repository and runs the scripts from it. It runs Sundays 03:30 UTC and on
`workflow_dispatch`, with the track and `--count` selectable. It first checks that
the settings it needs are present and reports a missing one as a configuration
problem, not as a bad backup.

### Repository variables

| Variable | Example |
|---|---|
| `DRILL_ROLE_ARN` | `arn:aws:iam::123456789012:role/restore-drill` |
| `AWS_REGION` | `us-east-1` |
| `DRILL_TRACK` | `aws-cli-sync`, `rclone` or `restic`. Scheduled runs read it; the default is `aws-cli-sync`. |
| `BACKUP_BUCKET` | `amzn-s3-demo-backup-bucket` |
| `RESTIC_REPO_BUCKET` | `amzn-s3-demo-restic-repo` (restic track only) |
| `SNS_TOPIC_ARN` | `arn:aws:sns:us-east-1:123456789012:backup-alarms` |
| `HEARTBEAT_URL` | Optional. A URL the job pings after a passing drill, for a dead-man's switch. |

Examples use bucket names that start with `amzn-s3-demo-`. S3 reserves that prefix for documentation, so use your own names when you run the commands.

### Repository secrets

| Secret | Used by |
|---|---|
| `RESTIC_PASSWORD` | restic track only. The repository password; restic can't open the repo without it, and the job exits 2 if it's unset. Store it as a secret, not a variable. |

The restic track downloads the pinned `restic_0.20.0_linux_amd64.bz2` release
asset and checks it against the SHA-256 from that release's `SHA256SUMS` before
installing it, instead of using the Ubuntu package (which can lag behind the
version these scripts were tested with). ([restic release: v0.20.0](https://github.com/restic/restic/releases/tag/v0.20.0)) To move to a newer
restic, update `RESTIC_VERSION` and `RESTIC_SHA256` together.

The workflow checks out the repository with `persist-credentials: false`, so the
job token isn't left in the local git config for later steps. ([GitHub: checkout](https://github.com/actions/checkout))

A scheduled workflow that never starts leaves no failed run to look at. In a
public repository, GitHub disables scheduled workflows after 60 days without
repository activity. ([GitHub docs: events that trigger workflows, schedule](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#schedule)) For that case set `HEARTBEAT_URL` to a check in a monitor such as Healthchecks.io.
The job pings it after a passing drill, and the monitor alarms when the pings
stop.

The run summary says which stage failed. A broken OIDC role or a failed install is
reported as "the drill did not run", not as a bad backup.

### OIDC trust policy

No long-lived AWS keys. The job needs `permissions: id-token: write` to request
an OIDC token, and `aws-actions/configure-aws-credentials` exchanges it for
temporary credentials. ([GitHub docs: oidc in aws](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws)) Create the role with this trust policy,
replacing `ORG/REPO`. This is the format for repositories created before July 15, 2026. A
repository created after that date, or one that has opted in to immutable subject
claims, gets a `sub` that includes the owner and repository IDs. ([GitHub docs: oidc, immutable subject claims](https://docs.github.com/en/actions/reference/security/oidc#immutable-subject-claims))
See the note below the policy. ([GitHub docs: oidc in aws](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws))

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Federated": "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {
        "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
        "token.actions.githubusercontent.com:sub": "repo:ORG/REPO:ref:refs/heads/main"
      }
    }
  }]
}
```

For a repository that uses immutable subject claims, the `sub` value looks like
`repo:ORG@OWNER_ID/REPO@REPO_ID:ref:refs/heads/main`. ([GitHub docs: oidc, immutable subject claims](https://docs.github.com/en/actions/reference/security/oidc#immutable-subject-claims)) Make the trust
policy match the format your repository uses. If you are not sure, run a workflow
that prints the token's `sub` claim, or read your repository's OIDC settings, and
copy the value into the policy. Scope `sub` to the specific branch that should be allowed to assume the role
(shown: `ref:refs/heads/main` limits it to the default branch). Use `StringEquals`
for an exact `sub`; `StringLike` would also accept wildcards. ([GitHub docs: oidc in aws](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws))

### Least-privilege permissions

The drill **only reads**. No write, no delete, no
`s3:BypassGovernanceRetention`:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ReadBackups",
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:GetObjectVersion"],
      "Resource": "arn:aws:s3:::amzn-s3-demo-backup-bucket/*"
    },
    {
      "Sid": "ListBackups",
      "Effect": "Allow",
      "Action": "s3:ListBucket",
      "Resource": "arn:aws:s3:::amzn-s3-demo-backup-bucket"
    },
    {
      "Sid": "AlarmOnFailure",
      "Effect": "Allow",
      "Action": "sns:Publish",
      "Resource": "arn:aws:sns:us-east-1:123456789012:backup-alarms"
    }
  ]
}
```

`s3:GetObjectVersion` is required: the drill fetches `uploads/` files at the
`VersionId` recorded in the manifest, which is what makes verification
point-in-time instead of "whatever is current".

**The restic drill reads a different bucket.** The policy above is scoped to
`amzn-s3-demo-backup-bucket`. For the restic track, grant `s3:ListBucket` on
`arn:aws:s3:::amzn-s3-demo-restic-repo` and `s3:GetObject` on
`arn:aws:s3:::amzn-s3-demo-restic-repo/*` as well.

**restic is read-only with `--no-lock`.** `restore-verify.sh` passes `--no-lock`
to `restic check`, `restic snapshots`, and `restic restore`. The flag tells restic not
to lock the repository, which allows some operations on read-only repositories. ([restic docs: manual rest](https://restic.readthedocs.io/en/stable/manual_rest.html))
The policy above, with only `s3:GetObject` and `s3:ListBucket` on the
repository bucket, is the one this project's checks used; no AWS or restic page lists
the exact actions, so confirm it with your own run. Never grant write or delete actions on the Object-Locked
archive copy.

---

## Option B: EventBridge Scheduler → Lambda

Fully inside AWS. [`lambda/`](lambda/) has everything you need:

| File | What it is |
|---|---|
| [`lambda/Dockerfile`](lambda/Dockerfile) | Container image: the three `restore-verify.sh` scripts, `bash`, `jq`, `sqlite3`, the AWS CLI, and `restic` and `rclone` pinned to exact releases and checked against their published SHA-256 before install. |
| [`lambda/run-drill.sh`](lambda/run-drill.sh) | Runs the track's `restore-verify.sh`. It takes no arguments: the handler passes every setting as a `DRILL_*` environment variable. |
| [`lambda/handler.py`](lambda/handler.py) | The handler. It runs `run-drill.sh` and raises when the exit code is not 0, so the function's `Errors` metric rises. It also alarms on a timeout, which the script cannot do for itself. |
| [`lambda/restore-drill-lambda.cfn.yaml`](lambda/restore-drill-lambda.cfn.yaml) | CloudFormation: the function, a read-only role, the Scheduler schedule and its invoke role, an SNS topic (or bring your own), an alarm on function errors, and an alarm that fires when the function stops running. |

Container images are a supported Lambda packaging, and bash scripts with several
binaries are simpler there than in a zip layer. ([AWS docs: images create](https://docs.aws.amazon.com/lambda/latest/dg/images-create.html))

1. **Build and push the image.** Run steps 1 and 2 in the same shell, from the
   repository root, because step 2 uses the `REPO` variable set here. The image is
   x86_64, because the pinned `restic` and `rclone` checksums are for amd64. The
   base image is pinned by digest and the AWS CLI (v1) and its dependencies by
   hash, so a build gets the same bytes each time.
   ```bash
   REGION=us-east-1
   ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
   REPO="${ACCOUNT}.dkr.ecr.${REGION}.amazonaws.com/restore-drill"

   aws ecr create-repository --repository-name restore-drill --region "${REGION}"
   aws ecr get-login-password --region "${REGION}" \
     | docker login --username AWS --password-stdin "${ACCOUNT}.dkr.ecr.${REGION}.amazonaws.com"
   docker build --platform linux/amd64 -f drill/lambda/Dockerfile -t "${REPO}:1" .
   docker push "${REPO}:1"
   ```
2. **Deploy the stack.** For the `aws-cli-sync` or `rclone` track:
   ```bash
   aws cloudformation deploy \
     --stack-name restore-drill \
     --template-file drill/lambda/restore-drill-lambda.cfn.yaml \
     --capabilities CAPABILITY_IAM \
     --parameter-overrides \
       ImageUri="${REPO}:1" \
       Track=aws-cli-sync \
       BackupBucketName=amzn-s3-demo-backup-bucket \
       AlarmEmail=you@example.com
   ```
   For the restic track, set `Track=restic`, `ResticRepoBucketName=...` and
   `ResticPasswordSecretArn=...` (a Secrets Manager secret holding the repository
   password as plain text) instead of `BackupBucketName`. To use a topic you
   already have, pass `SnsTopicArn=...` and leave `AlarmEmail` out. If the secret
   is encrypted with your own KMS key, also pass `ResticPasswordSecretKmsKeyArn=...`;
   without it the function cannot decrypt the secret.
3. **Confirm the email subscription**, then run the function once by hand. The
   call is synchronous and a real drill can take minutes, so turn off the AWS CLI's
   60-second read timeout with `--cli-read-timeout 0`:
   ```bash
   aws lambda invoke --cli-read-timeout 0 --function-name "$(aws cloudformation describe-stacks \
     --stack-name restore-drill --query 'Stacks[0].Outputs[?OutputKey==`FunctionName`].OutputValue' \
     --output text)" /dev/stdout
   ```
   A passing drill returns `{"ok": true, ...}`. A failing one returns an error and
   the topic receives the alarm.

The schedule uses six cron fields, ending in the year, and runs in UTC. The
template's default, `cron(30 3 ? * WED,SUN *)`, is Wednesdays and Sundays at 03:30. ([AWS docs: schedule types](https://docs.aws.amazon.com/scheduler/latest/UserGuide/schedule-types.html))
It runs twice a week so that the `NotRunningAlarm` below can fit
CloudWatch's limit.

**What alarms, and when.**

- The script publishes to SNS itself when a check fails.
- The handler publishes when the script is stopped at the timeout, and when it
  exits 2 (a usage error or a missing tool).
- The `ErrorsAlarm` fires on any function error, so a crash, an out-of-memory kill
  or a broken image is as visible as a failed assertion.
- The `NotRunningAlarm` fires when the function has not been invoked for seven
  days. CloudWatch allows at most 604,800 seconds (7 days) for `Period` times
  `EvaluationPeriods`, ([AWS docs: api putmetricalarm](https://docs.aws.amazon.com/AmazonCloudWatch/latest/APIReference/API_PutMetricAlarm.html)) so a longer window is not possible. If you
  change the schedule, keep the gap between runs under 7 days or this alarm will
  fire on a healthy drill. A drill that silently stopped running looks exactly like one that keeps
  passing, so this is the alarm that catches a disabled or deleted schedule.
- The schedule and the function both have retries turned off. A failed drill
  alarms once, not three times.

**Alarm topic encryption.** The topic this template creates is encrypted with a
customer managed KMS key whose policy lets `cloudwatch.amazonaws.com` call
`kms:GenerateDataKey*` and `kms:Decrypt`; the function role gets the same actions on
that key. ([AWS docs: sns key management](https://docs.aws.amazon.com/sns/latest/dg/sns-key-management.html)) Do not encrypt the topic with `alias/aws/sns`: CloudWatch
alarms cannot publish to a topic that uses the AWS managed key, because its policy
cannot be edited. ([source: cloudwatch receive sns for alarm trigger](https://repost.aws/knowledge-center/cloudwatch-receive-sns-for-alarm-trigger)) If you pass your own `SnsTopicArn` and that topic is
encrypted, grant the same on its key yourself, to CloudWatch and to the function role
(and to the GitHub Actions role, if you use Option A with that topic).

**Postgres.** The image has no `psql` or `pg_restore`, and a Lambda function has no
scratch Postgres server to restore into. A Postgres recovery point is checked for
its checksum and reported as not verified. To restore-test Postgres dumps, run the
drill from Option A or C on a host that can reach a scratch server.

### Lambda sizing

- **30-minute (1,800-second) maximum timeout.** ([AWS docs: configuration timeout](https://docs.aws.amazon.com/lambda/latest/dg/configuration-timeout.html)) The template's
  `TimeoutSeconds` parameter defaults to 900 and accepts up to 1,800. The drill
  downloads and restores real dumps. If yours approach the limit, run the same
  script on ECS/Fargate or CodeBuild instead.
- **`/tmp` defaults to 512 MB, configurable up to 10,240 MB.** ([AWS docs: configuration ephemeral storage](https://docs.aws.amazon.com/lambda/latest/dg/configuration-ephemeral-storage.html)) The
  scratch restore happens there, so set `EphemeralStorageSize` above twice your
  dump size (the downloaded dump plus the restored copy). The drill deletes each
  recovery point's scratch files before it starts the next, so the size does not
  grow with `Count`. For the restic track, the restore holds the whole snapshot,
  uploads included, so size `/tmp` for that.
- **Memory sets CPU** on Lambda. ([AWS docs: gettingstarted limits](https://docs.aws.amazon.com/lambda/latest/dg/gettingstarted-limits.html)) A small function makes sha256
  over a large dump slow enough to matter. Raise `MemorySize` if the run is close
  to the timeout.
- **Rebuild the image now and then.** The base image is pinned by digest, so it
  gets security updates only when you change the digest in the Dockerfile and
  rebuild. The pinned `restic` and `rclone` versions change only when you
  edit the Dockerfile.

---

## Option C: cron, on a different host

With no CI and no Lambda, cron is acceptable **on a host other than the app**:

```cron
# weekly restore drill, Sundays 03:30
30 3 * * 0  cd /path/to/tracks/aws-cli-sync && ./restore-verify.sh --bucket amzn-s3-demo-backup-bucket --sns-topic-arn arn:aws:sns:us-east-1:123456789012:backup-alarms >> /var/log/restore-verify.log 2>&1
```

Cron gives you no signal when the job stops running. Pair it with a dead-man's
switch: append `&& curl -fsS https://YOUR-MONITOR-URL` to the command, so a
monitor such as Healthchecks.io gets a ping after every passing drill and alarms
when the pings stop. Or accept that risk knowingly.

---

## Test the drill itself

Break a backup on purpose and confirm the drill catches it. On a
**disposable** bucket:

```bash
# take a backup, then find its key and overwrite the stored dump with an empty object
#   aws s3 ls s3://amzn-s3-demo-disposable-bucket/backups/ --recursive
# (use that key's date and stamp for DATE and STAMP below)
: > /tmp/empty
aws s3api put-object --bucket amzn-s3-demo-disposable-bucket --key "backups/DATE/app-STAMP.dump" \
  --body /tmp/empty

cd tracks/aws-cli-sync   # from the repository root
./restore-verify.sh --bucket amzn-s3-demo-disposable-bucket --sns-topic-arn TOPIC
# expect: sha256 MISMATCH, SNS alarm, exit 1, and older points still passing
```

Object Lock allows this: the overwrite creates a new current version and the
locked original stays intact underneath. ([AWS docs: object lock, object lock how deletes work](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-how-deletes-work)) To test the other
alarms, run the drill with `--max-age-hours 1` against a bucket whose newest
backup is older (it must fail with "backups have stopped"), or point it at a
restic repository with the wrong password (it must exit 1 and alarm, not stop
silently). This test was run
during validation: the drill reported the mismatch, alarmed, exited 1, and marked
the older recovery point as good. When you are done, empty and delete the
disposable bucket with `infra/bucket-teardown.sh`.
