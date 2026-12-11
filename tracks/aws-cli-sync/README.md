# Track: aws-cli-sync (reference implementation)

Plain `aws` CLI calls against the versioned, Object-Locked bucket from
[`../../infra/`](../../infra/). No wrapper tool. Read this track first; the
[rclone](../rclone/) and [restic](../restic/) tracks map the same steps onto
their own tooling.

---

## Quick start

Run these from `tracks/aws-cli-sync`.

```bash
cd tracks/aws-cli-sync    # from the repository root

# 0. Create the bucket (once): name, lock mode, retention days,
#    noncurrent-transition days, dump-archive days.
#    Use your own bucket name: the amzn-s3-demo- prefix is reserved for examples.
../../infra/bucket-setup.sh amzn-s3-demo-backup-bucket GOVERNANCE 30 30 30

# 1. Seed the sample app so there is something to back up
cd ../../sample-app && python3 app.py init && python3 app.py add "hello"
cd ../tracks/aws-cli-sync

# 2. Try it locally first: no S3 calls at all
./backup.sh --dry-run

# 3. Take a real backup
./backup.sh --bucket amzn-s3-demo-backup-bucket

# 4. Prove it restores. The topic ARN is a placeholder: create your own topic
#    (aws sns create-topic --name backup-alarms) and subscribe your email, or leave
#    --sns-topic-arn out to run without alarms.
./restore-verify.sh --bucket amzn-s3-demo-backup-bucket --sns-topic-arn arn:aws:sns:us-east-1:123456789012:backup-alarms
```

Both scripts are safe to re-run: `backup.sh` writes a new timestamped recovery
point every run and never overwrites an earlier one, and `restore-verify.sh`
only reads.

---

## What gets written to S3

```
s3://BUCKET/
├── backups/
│   └── 2026-09-28/
│       ├── app-20260928T170609Z.dump            ← the DB dump
│       └── app-20260928T170609Z.manifest.json   ← sizes + sha256 + row counts
└── uploads/                                      ← STABLE prefix, versioned
    ├── hello.txt
    └── report.txt
```

**Deterministic keys.** `backups/{date}/{db-name}-{timestamp}.dump`, timestamp in
UTC (`YYYYmmddTHHMMSSZ`). Runs never collide, and sorting on the timestamp at the
end of the name is a chronological sort. That is how `restore-verify.sh` finds
"newest" and "one older" without parsing dates, and why it behaves the same in
every host timezone.

### Why a stable `uploads/` prefix instead of a per-backup one

`uploads/` syncs to one **stable** prefix. With versioning on, overwriting a file
creates a new current version and demotes the previous bytes to noncurrent,
which is what the bucket's `NoncurrentVersionTransitions` rule archives. ([AWS docs: intro lifecycle rules](https://docs.aws.amazon.com/AmazonS3/latest/userguide/intro-lifecycle-rules.html))
Because the prefix is stable, `aws s3 sync` stays incremental:
an unchanged `uploads/` dir transfers nothing.

A timestamped prefix per run would re-upload every file nightly, never produce a
noncurrent version, and leave the archive rule with nothing to act on.

The cost of a stable prefix: "the current file" isn't necessarily "the file as of
backup X". So the manifest records the **S3 `VersionId`** of every upload file,
and the drill fetches by version ID. That makes the check point-in-time.

### How this interacts with the Deep Archive lifecycle

The two prefixes age in opposite ways, so the bucket has **two** archive rules
(see [`../../infra/bucket.cfn.yaml`](../../infra/bucket.cfn.yaml)):

| Prefix | Key pattern | Archived by | Why |
|---|---|---|---|
| `backups/` | unique per run | **age** (`Transitions`, default 30d) | each key is written once, so its only version stays current forever |
| `uploads/` | stable per file | **noncurrent age** (`NoncurrentVersionTransitions`, default 30d) | overwrites demote old bytes to noncurrent; the current file is live data and stays in Standard |

The trap: a noncurrent-only rule looks like it covers the whole bucket, but on a
versioned bucket `Transition` acts on current versions and
`NoncurrentVersionTransition` on noncurrent ones. ([AWS docs: intro lifecycle rules](https://docs.aws.amazon.com/AmazonS3/latest/userguide/intro-lifecycle-rules.html)) Unique dump
keys never go noncurrent, so a noncurrent-only rule would leave every nightly
dump in Standard forever.

The dump rule also carries `ObjectSizeGreaterThan: 131072`; see
[Costs](../../README.md#costs) for why small dumps are deliberately never
archived. ([AWS docs: lifecycle transition general considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html))

---

## `backup.sh`: every AWS call explained

### `aws s3 sync <dir> s3://BUCKET/uploads/ --only-show-errors`
Uploads a file when its size differs, its local mtime is newer, or it's missing
in S3. ([AWS docs: sync](https://docs.aws.amazon.com/cli/latest/reference/s3/sync.html)) `--only-show-errors` keeps cron output quiet.

**No `--delete`.** `--delete` removes objects under the prefix that no longer
exist locally, ([AWS docs: sync](https://docs.aws.amazon.com/cli/latest/reference/s3/sync.html)) which lets a local mistake erase backup history.
Retire old data with the lifecycle rules instead.

### `aws s3api head-object --bucket B --key K --query VersionId`
One metadata read per upload file, to capture which version was just written.
It goes into the manifest so the drill can fetch exactly that version later. For
tens of thousands of files that's one call per file; batch it with
`list-object-versions` if that matters to you.

### `aws s3 cp FILE s3://B/K --checksum-algorithm SHA256`
Uploads the dump and the manifest, then `aws s3api head-object` reads back the
`VersionId` and `ServerSideEncryption`, so each write is auditable.

- `s3 cp` rather than `s3api put-object`, because a single `PUT` is limited to
  5 GB ([AWS docs: upload objects](https://docs.aws.amazon.com/AmazonS3/latest/userguide/upload-objects.html)) and a large `pg_dump` would fail. `s3 cp` switches to
  multipart on its own.
- `--checksum-algorithm SHA256`: S3 computes its own checksum and rejects the
  request if it doesn't match, ([AWS docs: checking object integrity upload](https://docs.aws.amazon.com/AmazonS3/latest/userguide/checking-object-integrity-upload.html)) so a corrupted upload fails at
  write time instead of during a restore.
- **No `--server-side-encryption` and no Object Lock flags.** The bucket's default
  encryption (SSE-S3) and default retention apply. ([AWS docs: object lock, object lock retention periods](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-periods)) Verified live:
  an object written with neither flag came back with
  `ServerSideEncryption: AES256` and a `GOVERNANCE` retain-until date.
  Leaving the flags out keeps the bucket config the single source
  of truth.

### Not an AWS call, but the line that matters most: `sqlite3 DB ".backup OUT"`
Uses SQLite's online backup API. `cp app.db backup.db` on a live database can
catch it mid-transaction and produce a copy with "some old and some new content",
which restores to a corrupt database. ([SQLite docs: howtocorrupt](https://sqlite.org/howtocorrupt.html)) The backup API copies a
consistent image and only locks the source briefly while reading. ([SQLite docs: backup](https://sqlite.org/backup.html))
The script sets a 10-second busy timeout (`.timeout 10000`), so the backup
waits up to 10 seconds for a locked table instead of failing at once. ([SQLite docs: cli](https://sqlite.org/cli.html))
When the timeout runs out, SQLite returns `SQLITE_BUSY`. ([SQLite docs: busy timeout](https://sqlite.org/c3ref/busy_timeout.html)) `VACUUM INTO` is the SQL-level alternative if you can't use the
CLI. ([SQLite docs: lang vacuum](https://sqlite.org/lang_vacuum.html))

The script then runs `PRAGMA integrity_check` on **the dump** (not the source), so
a bad dump fails the backup immediately, and records per-table row counts in the
manifest. A relative `--uploads` path is resolved first, and a failed
`head-object` for an upload's `VersionId` stops the backup instead of writing a
manifest with a null version.

**Postgres:** pass `--pg-service NAME`, where `NAME` is an entry in your
`pg_service.conf`, or `--postgres` to use `PGHOST`, `PGUSER` and `PGDATABASE` from the
environment. Keep the password in a `PGPASSFILE`. The script never takes a
connection URL. The service file holds the named connection parameters ([PostgreSQL docs: libpq pgservice](https://www.postgresql.org/docs/current/libpq-pgservice.html))
and the password file holds the password. ([PostgreSQL docs: libpq pgpass](https://www.postgresql.org/docs/current/libpq-pgpass.html))
It runs `pg_dump --format=custom`, which is consistent even while the database is in
use ([PostgreSQL docs: app pgdump](https://www.postgresql.org/docs/current/app-pgdump.html)), then records schema-qualified row counts read from the dump
itself (`pg_restore --data-only` prints each table's rows without a server). Counting
the dump, not the live database, means a write that lands after the dump can't make
the drill alarm on a good backup.

---

## `restore-verify.sh`: every AWS call explained

### `aws s3api list-objects-v2 --bucket B --prefix backups/ --query "Contents[?ends_with(Key,'.manifest.json')].Key"`
One manifest per backup, so the manifests **are** the recovery-point index.
Sorted by the UTC timestamp at the end of each name (a migrated file with no
timestamp sorts by the date in its key) and `tail`ed to take the newest N.

### `aws s3api head-object --bucket B --key K --query StorageClass`
Checked **before** the download. A failure other than "not found" (for example
`AccessDenied`) is reported with its error text, not as a missing object. Dumps transition to `DEEP_ARCHIVE` by age, and an
archived object needs a `restore-object` request before you can read it. ([AWS docs: lifecycle transition general considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html))
A Deep Archive Standard retrieval typically finishes within
12 hours. ([AWS docs: restoring objects retrieval options](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html))

The drill reports that as **SKIPPED**, not FAILED, and prints the
`restore-object` command you'd need. An archived object is working as designed; a
checksum mismatch is an emergency.

If *every* recovery point in a run is skipped, the run exits **non-zero** anyway:
a drill that verified nothing proved nothing.

### `aws s3api get-object --bucket B --key K OUTFILE`
Downloads the manifest, then the dump.

### `aws s3api get-object --version-id VID ...`
Fetches each `uploads/` file at the **exact version the manifest recorded**.
Without `--version-id`, checking an old recovery point against a since-overwritten
file would report a false mismatch.

A superseded `uploads/` version moves to Deep Archive after 30 days and expires
after 365. The drill reads the version's storage class first and reports an
archived version, or one missing from a recovery point older than
`UPLOAD_VERSION_EXPIRE_DAYS` (default 365), as **SKIPPED**. The same missing
version in a younger recovery point is a failure.

### `aws sns publish --topic-arn ARN --subject S --message M`
Fires only on failure, carrying the failure report. The script also exits
non-zero so cron, Lambda, or CI records the failure independently. It publishes
to the Region in the topic ARN, and the subject is cut to 99 characters, because SNS
requires a subject of fewer than 100. ([AWS docs: api publish](https://docs.aws.amazon.com/sns/latest/api/API_Publish.html))

It fires on every failure after startup, including a listing error, wrong
credentials, no manifests found, and a newest recovery point older than
`--max-age-hours` (default 48).

On success it publishes nothing. A weekly "it worked" email trains people to
ignore the channel; the exit code and run record are the success signal.

---

## What the drill asserts

Four checks: dump checksum and size, a real restore, per-table row counts, and
each upload's checksum at its recorded `VersionId`. The table of what each one
catches is in [`../../drill/README.md`](../../drill/README.md#what-the-drill-asserts).

**Newest and one older** by default (`--count 2`). Verifying only the newest
hides a regression that started days ago. The older copy is the history you'd
reach for in a real disaster.

### Postgres verification needs a scratch server

For `engine=postgres`, set `PGVERIFY_SERVICE` to a `pg_service.conf` entry for a
throwaway server (never production), with its password in a `PGPASSFILE`. The drill
creates a uniquely named database, runs
`pg_restore --exit-on-error` (without it, pg_restore keeps going after errors [PostgreSQL docs: app pgrestore](https://www.postgresql.org/docs/current/app-pgrestore.html)),
asserts row counts, and drops the database even when the
restore fails. If `PGVERIFY_SERVICE` is unset or `pg_restore` is missing, that
recovery point is reported as not verified, and a run where nothing was verified
exits non-zero. `PGCONNECT_TIMEOUT` (default 10) and a server-side
`statement_timeout` (default `PG_STATEMENT_TIMEOUT_MS=300000`) stop a hung restore
from eating the whole cron slot or Lambda window.

Validated on PostgreSQL 16.15: a dump replaced with random bytes *and* a manifest
rewritten to match passed assertion 1 and was caught only by
`pg_restore FAILED`.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | every verified recovery point passed |
| 1 | at least one FAILED, or nothing could be verified, or the drill could not run (listing error, wrong credentials, no manifests, stale backups). Report printed, SNS alarm published |
| 2 | usage error or missing tool, before any AWS call (missing `--bucket`, `--count` below 1, no `aws`) |

---

## Scheduling

Nightly backup, weekly drill:

```cron
# nightly backup at 02:15
15 2 * * *  cd /path/to/tracks/aws-cli-sync && ./backup.sh --bucket amzn-s3-demo-backup-bucket >> /var/log/app-backup.log 2>&1

# weekly restore drill, Sundays 03:30
30 3 * * 0  cd /path/to/tracks/aws-cli-sync && ./restore-verify.sh --bucket amzn-s3-demo-backup-bucket --sns-topic-arn arn:aws:sns:us-east-1:123456789012:backup-alarms >> /var/log/app-restore-verify.log 2>&1
```

Run the drill somewhere other than the app host. The EventBridge Scheduler + Lambda version
(a container image, handler and CloudFormation template) and GitHub Actions versions are in
[`../../drill/`](../../drill/).

---

## IAM permissions needed

Backup:
`s3:PutObject`, `s3:GetObject`, `s3:ListBucket`. `head-object` needs
`s3:GetObject`. ([AWS docs: api headobject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_HeadObject.html)) The script's `head-object` call for the
`VersionId` passes no `--version-id`, so it needs no `s3:GetObjectVersion`.

Restore-verify:
`s3:ListBucket`, `s3:GetObject`, `s3:GetObjectVersion` (for the
`get-object --version-id` fetches), plus `sns:Publish` on the alarm topic.

Neither script needs `s3:DeleteObject` or `s3:BypassGovernanceRetention`. Only
teardown does; see [`../../infra/bucket-teardown.sh`](../../infra/bucket-teardown.sh).

## Live validation

Run end to end against a real, disposable bucket with a 1-day GOVERNANCE
retention and a throwaway SNS topic, all torn down afterward. Two backups with
data changed between them (3 rows / 2 uploads, then 4 rows / 3 uploads); the
drill exited 0 and verified each recovery point against the upload versions that
existed at the time. The newest dump was then overwritten with 48 bytes of
garbage: the drill reported `dump sha256 MISMATCH`, published the SNS alarm, and
exited 1, while the older recovery point still passed. A dump uploaded directly
as `DEEP_ARCHIVE` was reported SKIPPED with the `restore-object` command.
The Postgres path was validated on PostgreSQL 16.15. Step 2
(`aws s3 sync` into the Object-Lock bucket) verified on AWS CLI 2.38.1.
These are the authors' own runs from 2026; the bundle cannot
reproduce them for you.
