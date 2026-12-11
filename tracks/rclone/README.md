# Track: rclone

The same backup and restore drill as the [reference track](../aws-cli-sync/),
driven by `rclone` instead of the AWS CLI. Use it if your team already runs
rclone and wants one tool across backends.

Behavior matches the reference track: same DB dump, same `manifest.json` schema
(`app-backups-on-s3/manifest@1`), same deterministic keys, same four assertions,
same exit codes, including the alarm on a failed upload check, a listing error and
stale backups. Either track can verify the other's backups.

## Bucket

Uses the **same dump-track bucket** as aws-cli-sync, from
[`../../infra/`](../../infra/): versioning on, Object Lock GOVERNANCE, Block
Public Access on, SSE-S3, and the two-rule Deep Archive lifecycle.

## Quick start

```bash
cd tracks/rclone    # from the repository root

# Use your own bucket name: the amzn-s3-demo- prefix is reserved for examples.
../../infra/bucket-setup.sh amzn-s3-demo-backup-bucket GOVERNANCE 30 30 30

# Seed the sample app so there is something to back up
(cd ../../sample-app && python3 app.py init && python3 app.py add "hello")

./backup.sh --dry-run                        # local only, no remote calls
./backup.sh --bucket amzn-s3-demo-backup-bucket
# The topic ARN is a placeholder: create your own topic
# (aws sns create-topic --name backup-alarms) or leave --sns-topic-arn out.
./restore-verify.sh --bucket amzn-s3-demo-backup-bucket \
  --sns-topic-arn arn:aws:sns:us-east-1:123456789012:backup-alarms
```

### Credentials and remotes

By default the scripts use rclone's on-the-fly backend syntax (`:s3:`) with
`--s3-provider AWS --s3-env-auth=true`, so rclone reads credentials from the
runtime environment. ([rclone docs: s3](https://rclone.org/s3/)) The `AWS_PROFILE` that drives the
reference track works unchanged and there's no `rclone.conf` to maintain. Pass
`--remote NAME` to use a configured remote instead.

Two flag details:

- **`--s3-env-auth=true` needs the `=`.** It's a bool flag, ([rclone docs: s3](https://rclone.org/s3/)) so
  `--s3-env-auth true` makes rclone treat `true` as a positional argument and fail
  with `Command copy needs 2 arguments maximum`.
- **`--config ""`** suppresses the `Config file ... not found - using defaults`
  NOTICE that otherwise lands in every cron log.

---

## What rclone does differently

### `rclone sync` deletes at the destination, so these scripts use `copy`

`rclone sync` updates the destination to match the source, "including deleting
files if necessary". ([rclone docs: sync](https://rclone.org/commands/rclone_sync/)) Right for mirroring, wrong for backups:
one bad local delete, one sync, and the history is gone.

These scripts use **`rclone copy`**, which never deletes from the destination, ([rclone docs: sync](https://rclone.org/commands/rclone_sync/))
matching the reference track's omission of `aws s3 sync --delete`.
Retire old data with the lifecycle rules instead.

### `rclone copyto` for exact keys

`copy` places a file inside a destination prefix; `copyto` writes one file to an
exact destination name. ([rclone docs: copyto](https://rclone.org/commands/rclone_copyto/)) Dump and manifest keys are exact
(`backups/{date}/{db}-{ts}.dump`), so both use `copyto`.

### `--checksum` instead of size + mtime

By default rclone compares size and modification time. `--checksum` compares size
and hash instead, ([rclone docs: flags](https://rclone.org/flags/)) so it won't skip a file whose contents changed
while its timestamp didn't. Slower to scan; correct for backups.

### `rclone lsf` for listing

`lsf` prints bare paths, one per line, for scripts. The drill uses
`lsf --recursive --files-only` to enumerate manifests.

### Where the AWS CLI still appears

rclone can show old versions (`--s3-versions`) and a read-only point-in-time view
of a bucket (`--s3-version-at`). ([rclone docs: s3, versions](https://rclone.org/s3/#versions)) With `--s3-versions`, an old
version appears as a file whose name carries a version timestamp, and you copy it
by that name; the rclone S3 page lists no option to fetch an object by S3
`VersionId`. This was checked against the page for rclone 1.76.0. The manifest pins each `uploads/` file by
`VersionId` (see the reference track for why), so these scripts still call the
AWS CLI for:

1. `aws s3api head-object --query VersionId`: record which version was written.
2. `aws s3api get-object --version-id`: fetch that exact version when verifying.
3. `aws s3api head-object --query StorageClass`: the archived-object check.

### Storage class: don't

`--s3-storage-class` sets the class for new objects. Don't use it for dumps.
Writing a backup straight to Glacier puts your newest recovery point behind a
retrieval that typically finishes within 12 hours (Deep Archive, Standard tier). ([AWS docs: restoring objects retrieval options](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html))
It also breaks the drill. Tiering is the lifecycle rule's job,
applied by age.

---

## Assertions, exit codes, scheduling, IAM

Same as the reference track; full detail in
[`../aws-cli-sync/README.md`](../aws-cli-sync/README.md). The drill runs the four
assertions listed in [`../../drill/README.md`](../../drill/README.md#what-the-drill-asserts),
fetching each upload at its recorded `VersionId`.

Exit codes: `0` all passed, `1` a failure (SNS alarm sent), `2` a usage error or
missing tool before any AWS call. Archived recovery points are reported
**SKIPPED**, not failed, but if *every* point is skipped the run exits non-zero
because nothing was verified. A newest recovery point older than `--max-age-hours`
(default 48) fails the run.

Postgres: set `PGVERIFY_SERVICE` to a `pg_service.conf` entry for a scratch server
(password in a `PGPASSFILE`) and the drill runs `pg_restore --exit-on-error` into a
throwaway database and checks row counts. ([PostgreSQL docs: app pgrestore](https://www.postgresql.org/docs/current/app-pgrestore.html)) Without it, the
recovery point is reported as not verified. `backup.sh` takes `--pg-service NAME`
or `--postgres` in place of a connection URL.

The scripts need bash 3.2 or later, so they run on macOS's default bash.

## Live validation

Run end to end against a real, disposable bucket: two backups with
data changed between them, drill exit 0 with correct point-in-time results
(5 rows / 2 uploads vs 6 rows / 3 uploads). A deliberately corrupted dump then
produced `sha256 MISMATCH`, an SNS alarm, and exit 1, while the older recovery
point still passed. This is the authors' own run; the bundle cannot
reproduce it for you.
