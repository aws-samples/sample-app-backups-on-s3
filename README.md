# sample-app-backups-on-s3

Take a small app whose only backup sits on the production box (a SQLite or
Postgres database plus an `uploads/` directory) and push nightly dumps and file
manifests to an S3 bucket that is versioned and Object-Locked, archives old
copies to Glacier Deep Archive by age, and is checked by an automated restore drill.

> This sample is for learning and demonstration. It isn't meant for production use as is.

The drill restores the newest **and one older** recovery point on a schedule,
checks every byte against a manifest, restores the dump into a scratch database,
and alarms on mismatch. A *recovery point* is one dump plus its manifest (for
restic, one snapshot). A *scratch database* is a temporary database the drill
creates, checks and throws away.

Three interchangeable tracks implement the same flow:

| Track | Use it when | Bucket topology |
|---|---|---|
| [`tracks/aws-cli-sync`](tracks/aws-cli-sync/) | You want the plain primitives (`aws s3 sync`), nothing wrapped | Object Lock + Deep Archive on old copies |
| [`tracks/rclone`](tracks/rclone/) | You already run rclone | Same bucket as aws-cli-sync |
| [`tracks/restic`](tracks/restic/) | You want dedup and client-side encryption | **STANDARD, no Object Lock, no archive** (see below) |

Status: all three tracks (`backup.sh` + `restore-verify.sh`), the bucket infra,
and the GitHub Actions drill are implemented. SQLite and Postgres paths were
run end to end against a disposable AWS account, including deliberate
corruption tests. Each track README's "Live validation" section records what
was observed. The `uploads/` expiration rule has not been run against a live
bucket. Test it on a disposable bucket before you rely on it.

---

## Contents

1. [The problem](#the-problem)
2. [Architecture](#architecture)
3. [Prerequisites](#prerequisites)
4. [Step 1: create the backup bucket](#step-1-create-the-backup-bucket)
5. [Step 2: nightly backup](#step-2-nightly-backup)
6. [Step 3: lifecycle and Object Lock](#step-3-lifecycle-and-object-lock)
7. [Step 4: the restore drill](#step-4-the-restore-drill)
8. [Choosing a track](#choosing-a-track)
9. [RPO / RTO](#rpo--rto)
10. [Retention, legal holds, and migration](#retention-legal-holds-and-migration)
11. [When to use AWS Backup for S3 instead](#when-to-use-aws-backup-for-s3-instead)
12. [Costs](#costs)
13. [Cleanup](#cleanup)

---

## The problem

Most small apps start with backups on the same box as the app: a SQLite file or
a `pg_dump`, plus `uploads/`, copied to `/backups` by cron. That backup dies with
the instance. [`sample-app/`](sample-app/) is that exact shape; the tracks turn
it into off-box, immutable, verified copies.

## Architecture

Nightly, each track:

1. Dumps the database. SQLite uses `sqlite3 DB ".backup OUT"` (the online backup
   API), never `cp`, because copying a file mid-transaction can produce a corrupt
   copy. ([SQLite docs: howtocorrupt](https://sqlite.org/howtocorrupt.html), [SQLite docs: backup](https://sqlite.org/backup.html)) Postgres uses `pg_dump --format=custom`, which
   produces a consistent export while the database is in use. ([PostgreSQL docs: app pgdump](https://www.postgresql.org/docs/current/app-pgdump.html))
2. Captures `uploads/` (synced to a stable, versioned prefix; restic snapshots it).
3. Writes `manifest.json`: dump size + sha256, per-table row counts, and a sha256
   (and S3 `VersionId`) for every upload file.
4. Uploads under deterministic keys: `backups/{date}/{db-name}-{timestamp}.dump`
   plus `...manifest.json`.

On a schedule (weekly by default), the drill restores and verifies. Details:
[`drill/`](drill/).

## Prerequisites

- An AWS account and credentials that can create and configure an S3 bucket.
  Examples use the placeholder account `123456789012` and `us-east-1`.
  Examples use bucket names that start with `amzn-s3-demo-`. S3 reserves that
  prefix for documentation, so use your own names when you run the commands. ([AWS docs: bucketnamingrules](https://docs.aws.amazon.com/AmazonS3/latest/userguide/bucketnamingrules.html))
- The sample app, or your own app with a SQLite/Postgres DB and an uploads dir.
- `jq` and `sqlite3`; `pg_dump`/`pg_restore`/`psql` for Postgres.
- Per track: the AWS CLI, or `rclone`, or `restic`. The `aws-cli-sync` track and
  the Lambda image's AWS CLI v1 use only `s3api` and `sns` commands, so v1 and v2
  behave the same here.

## Step 1: create the backup bucket

Dump tracks use [`infra/`](infra/): CloudFormation
([`bucket.cfn.yaml`](infra/bucket.cfn.yaml)) or the CLI equivalent
([`bucket-setup.sh`](infra/bucket-setup.sh)). Both set versioning on, Object
Lock with a GOVERNANCE default retention, all four Block Public Access controls,
SSE-S3, a bucket policy that refuses requests without TLS, and lifecycle rules
that archive old dumps by age and superseded `uploads/` versions once
noncurrent. The CloudFormation template also turns on server access logging
to a second bucket that keeps logs for 90 days. The CLI script does not set up
access logging.

Run the setup scripts only against a bucket you are creating. Pointed at an
existing bucket, they print its versioning, Object Lock and lifecycle state and
stop unless you pass `--force`, because turning on Object Lock can't be undone
and the bucket policy and lifecycle are overwritten. The scripts also stop when
the account behind your credentials differs from `--expected-account` (by default
the account your credentials resolve to), and `COMPLIANCE` mode asks you to type
the bucket name first.
The restic repository bucket is configured differently; see
[its README](tracks/restic/README.md).

Quick start for the `aws-cli-sync` track, from the repository root:

```bash
# Use your own bucket name: the amzn-s3-demo- prefix is reserved for examples.
infra/bucket-setup.sh amzn-s3-demo-backup-bucket GOVERNANCE 30 30 30
```

## Step 2: nightly backup

Seed the sample app, then run the track's `backup.sh` from its own directory:

```bash
(cd sample-app && python3 app.py init && python3 app.py add "hello")
cd tracks/aws-cli-sync
./backup.sh --dry-run
./backup.sh --bucket amzn-s3-demo-backup-bucket
```

Every run writes a new timestamped recovery point and never overwrites an
earlier one. `--dry-run` does everything except the S3 calls, so you can inspect
the dump and manifest first. The [rclone](tracks/rclone/README.md) and
[restic](tracks/restic/README.md) tracks have their own quick starts.

## Step 3: lifecycle and Object Lock

- **Object Lock requires versioning.** It only works in versioned buckets, and a
  lock protects one object version. ([AWS docs: object lock](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html)) Once enabled, you can't
  disable Object Lock or suspend versioning on that bucket. ([AWS docs: object lock configure](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock-configure.html))
- **A lock does not stop new versions or delete markers.** A simple `DELETE`
  (no version ID) adds a delete marker; ([AWS docs: api deleteobject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_DeleteObject.html)) a `DELETE` with a
  version ID returns `403 AccessDenied`. ([AWS docs: object lock, object lock how deletes work](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-how-deletes-work))
- **Modes.** GOVERNANCE can be bypassed with `s3:BypassGovernanceRetention`;
  COMPLIANCE can't be bypassed by anyone, including root. ([AWS docs: object lock, object lock retention modes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-modes))
  Full detail: [`docs/object-lock-modes.md`](docs/object-lock-modes.md).
- **Deep Archive by age, not by "newest".** Dumps under `backups/` are archived
  `ArchiveDumpsAfterDays` after upload (default 30). Superseded `uploads/`
  versions are archived 30 days after they go noncurrent ([AWS docs: intro lifecycle rules](https://docs.aws.amazon.com/AmazonS3/latest/userguide/intro-lifecycle-rules.html))
  and get an expiration rule at `UploadVersionExpireDays` (default 365; see
  [Costs](#superseded-uploads)). Current uploads stay in Standard.
- **Keep backups running.** While they run, the newest dumps are younger than
  `ArchiveDumpsAfterDays` and stay in Standard. If backups stop for longer than
  that, the age rule archives the newest dump as well if it is over 128 KB, and
  the drill reports SKIPPED and exits non-zero. ([AWS docs: lifecycle transition general considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html)) The drill also fails on its own
  once the newest recovery point is older than `--max-age-hours` (default 48).
  Set `ArchiveDumpsAfterDays` (`dump-archive-days` in `bucket-setup.sh`) above the
  longest backup outage you'd tolerate.
- **Restic doesn't archive.** Its repo bucket must stay in Standard, since the tool
  reads back randomly. ([restic docs: faq](https://restic.readthedocs.io/en/stable/faq.html), [AWS docs: lifecycle transition general considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html)) Apply Glacier lifecycle only to copies
  no tool has to read back randomly.
- **Two lifecycle rules, not one.** The bucket needs one rule by age for
  `backups/` and one by noncurrent age for `uploads/`. The reason is in the
  [aws-cli-sync README](tracks/aws-cli-sync/README.md#how-this-interacts-with-the-deep-archive-lifecycle).

## Step 4: the restore drill

[`drill/`](drill/) verifies checksums against the manifest, restores into a
scratch database, publishes an SNS alarm on mismatch, and exits non-zero. What it
asserts is in [`drill/README.md`](drill/README.md#what-the-drill-asserts).
Run it on EventBridge Scheduler + Lambda ([`drill/lambda/`](drill/lambda/)) or
GitHub Actions; cron on a *different* host is the no-infra fallback. The GitHub
Actions workflow runs the scripts under `tracks/`, so the repository that runs it
must contain that directory.

## Choosing a track

`aws-cli-sync` to learn the primitives. `rclone` if you already use it across
providers. `restic` for dedup, client-side encryption, and snapshots, but read
the [restic immutability tradeoff](docs/restic-immutability-tradeoff.md) first:
you can't Object-Lock or Glacier-tier a live restic repository.

## RPO / RTO

RPO (recovery point objective) is how much recent data you can lose: the time
between the last good backup and the failure. RTO (recovery time objective) is how
long a restore takes.

| Configuration | RPO | RTO | Why |
|---|---|---|---|
| Nightly dump, latest in Standard | up to 24h | seconds to minutes | The default here. Latest recovery point is a direct `GetObject`. |
| Hourly dump, latest in Standard | up to 1h | seconds to minutes | Same restore path; 24 times the PUT requests and dump objects. |
| Old dump in Deep Archive | n/a | **within 12h (Standard) / 48h (Bulk)** | `restore-object` first, then wait. Never your primary path. ([AWS docs: restoring objects retrieval options](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html)) |
| Old dump in Glacier Flexible Retrieval | n/a | 3–5h (Standard) / 5–12h (Bulk) | Faster retrieval than Deep Archive, pricier storage. ([AWS docs: restoring objects retrieval options](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html)) |
| restic snapshot, Standard repo | snapshot cadence | minutes | Restore reassembles chunks; the repo must stay in Standard. |
| restic, archived copy | n/a | **1 to 42 hours, experimental** | restic has no native cold-storage support. ([restic docs: faq](https://restic.readthedocs.io/en/stable/faq.html)) |

RPO is a scheduling choice you can change any night. RTO is set by the storage
class: a Deep Archive Standard retrieval typically finishes within 12 hours,
before the restore itself starts. ([AWS docs: restoring objects retrieval options](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html))

Backup and drill time both scale with dump size, so time a drill run against
your real dump before you write an RTO down.

## Retention, legal holds, and migration

A retention period meets a 7-year mandate, and a legal hold adds an open-ended
keep for litigation or an audit:
[`docs/7-year-retention.md`](docs/7-year-retention.md). To move an existing
archive of dumps into this layout with source checksums preserved, see
[`docs/migrating-legacy-dumps.md`](docs/migrating-legacy-dumps.md).

## When to use AWS Backup for S3 instead

This cookbook is for an **app pushing its own dumps** into a bucket. If you want
**policy-driven backups of S3 buckets themselves** (centrally scheduled, backup
vaults, cross-account or cross-Region copies), use AWS Backup for S3, which
requires versioning on the source bucket. ([AWS docs: s3 backups](https://docs.aws.amazon.com/aws-backup/latest/devguide/s3-backups.html))

## Costs

Check [current S3 pricing](https://aws.amazon.com/s3/pricing/) for your Region;
the mechanics below don't change by Region.

### Archiving small backups costs more than leaving them in Standard

Each object moved to Glacier Flexible Retrieval or Deep Archive costs a
transition request, ([AWS docs: lifecycle transition general considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html)) plus 40 KB of metadata for its lifetime
(32 KB at the archive rate, 8 KB at Standard rates), ([AWS docs: lifecycle transition general considerations, glacier pricing considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html#glacier-pricing-considerations)) and a
minimum storage duration: 180 days for Deep Archive, 90 for Glacier Flexible
Retrieval, with a prorated early-deletion fee. ([AWS docs: lifecycle transition general considerations, glacier pricing considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html#glacier-pricing-considerations)) For a 12 KB
SQLite dump, the overhead is more than three times the object. ([AWS docs: lifecycle transition general considerations, glacier pricing considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html#glacier-pricing-considerations))

Since September 2024, S3 doesn't transition objects smaller than 128 KB to any
storage class by default. ([AWS docs: lifecycle transition general considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html)) Lifecycle configurations created
before then keep the old behavior until you create, edit, or delete a rule. ([AWS docs: lifecycle transition general considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html))
The infra here always writes a fresh configuration, and S3
reports the active floor in the `put-bucket-lifecycle-configuration` response: ([AWS docs: api putbucketlifecycleconfiguration](https://docs.aws.amazon.com/AmazonS3/latest/API/API_PutBucketLifecycleConfiguration.html))

```json
{ "TransitionDefaultMinimumObjectSize": "all_storage_classes_128K" }
```

The infra also sets `ObjectSizeGreaterThan: 131072` explicitly so the threshold
is visible in your config. ([AWS docs: lifecycle transition general considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html))

| Your dump size | What to do |
|---|---|
| < 128 KB (small SQLite app) | Leave it in Standard. Cheaper and instantly restorable. The archive rule won't fire, and that's correct. |
| 128 KB to a few MB | Measure. 40 KB overhead per object only pays off if you keep many copies for a long time. |
| Tens of MB+ (typical `pg_dump`) | Deep Archive on old copies is a clear win. |

If you have many small dumps and still want them archived, aggregate them (tar a
month of dumps into one object) instead of lowering the threshold. ([AWS docs: lifecycle transition general considerations, glacier pricing considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html#glacier-pricing-considerations))

### Superseded uploads

Every re-upload of a changed file keeps the old bytes as a billed noncurrent
version. ([AWS docs: deletingobjectversions](https://docs.aws.amazon.com/AmazonS3/latest/userguide/DeletingObjectVersions.html)) The `uploads/` rule archives them after 30 days and
has an expiration rule at `UploadVersionExpireDays` (default 365). AWS says
lifecycle configurations keep working normally on Object-Locked objects, and that
a lifecycle expiration can't delete a locked version, so only versions still
locked are skipped. ([AWS docs: object lock managing](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock-managing.html), [AWS docs: object lock, object lock legal holds](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-legal-holds)) With the default 30-day retention, the
lock has lapsed by day 365. ([AWS docs: object lock, object lock retention periods](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-periods), [AWS docs: intro lifecycle rules, intro lifecycle rules number of days](https://docs.aws.amazon.com/AmazonS3/latest/userguide/intro-lifecycle-rules.html#intro-lifecycle-rules-number-of-days)) A legal hold or an extended
retention keeps the version billed at least until the hold is released or the later
retain-until date passes. ([AWS docs: object lock, object lock legal holds](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-legal-holds), [AWS docs: object lock, object lock retention periods](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-periods)) `bucket-setup.sh` refuses
a value below the retention days or below the transition days + 180 (the Deep
Archive early-deletion charge). ([AWS docs: lifecycle transition general considerations, glacier pricing considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html#glacier-pricing-considerations))

### Dumps under `backups/` never expire

No rule expires anything under `backups/`. Each dump and manifest stays until you
delete it, so storage grows without a limit. Deep Archive makes old dumps cheaper
but not free. Decide how long you need to keep dumps and add an expiration rule
for `backups/` when you know. A locked version can't be deleted before its
retention ends, whatever the rule says. ([AWS docs: object lock managing](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock-managing.html))

Two other bills to watch: restic `prune` on a versioned bucket frees nothing
([details](docs/restic-immutability-tradeoff.md)), and COMPLIANCE retention
can't be cancelled. ([AWS docs: object lock, object lock retention modes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-modes))

## Cleanup

[`infra/bucket-teardown.sh`](infra/bucket-teardown.sh) tears down the dump-track,
restic repository, and archive-copy buckets. It dry-runs by default, printing the
account, bucket, lock mode and version and delete-marker counts. `--execute` prints
the account and bucket again and waits for you to type the bucket name, then
deletes every version, every marker, then the bucket. CloudFormation-created buckets have
`DeletionPolicy: Retain`, so empty them with this script before deleting the
stack. GOVERNANCE-locked versions need `s3:BypassGovernanceRetention`; COMPLIANCE-locked
versions can't be deleted before they expire (see [Step 3](#step-3-lifecycle-and-object-lock)). ([AWS docs: object lock, object lock retention modes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-modes))
