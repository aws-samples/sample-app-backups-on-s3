# Track: restic

Same goal as the other tracks (a verifiable, restorable backup of the DB plus
`uploads/`), but a different storage model and therefore a **different bucket
topology**. That topology is the most important thing on this page.

See also [`../../docs/restic-immutability-tradeoff.md`](../../docs/restic-immutability-tradeoff.md).

---

## The repository bucket is NOT Object-Locked and NOT tiered to Glacier

restic stores backups as content-addressed **pack files**, and its maintenance
has to change the repository:

- **`restic prune` deletes pack files** that no snapshot references any more. ([restic docs: forget](https://restic.readthedocs.io/en/stable/060_forget.html))
  That's how the repository stays bounded.
- **`restic check` and `restore` read arbitrary packs on demand.** Glacier and
  Deep Archive objects can't be read until you restore a temporary copy. ([AWS docs: lifecycle transition general considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html))
  restic's FAQ says it doesn't natively support cold storage,
  keeps metadata files out of Glacier, and gates Glacier restores behind an
  early-alpha feature (`RESTIC_FEATURES=s3-restore`) whose restores can hang
  "from 1 up to 42 hours". ([restic docs: faq](https://restic.readthedocs.io/en/stable/faq.html))

So the repository bucket is **STANDARD, Object Lock off, no archive lifecycle**.
Create it with [`../../infra/restic-buckets.sh`](../../infra/restic-buckets.sh),
*not* `bucket-setup.sh`. Pointing restic at the Object-Locked dump-track bucket
leaves prune unable to free anything.

### The versioning trap (measured, and worse than an error)

Even without Object Lock, a **versioned** repository bucket defeats prune
silently.

`restic prune` deletes pack objects without a version ID. On a versioned bucket
that request succeeds by adding a **delete marker** and leaving the real version
in place as noncurrent, still billed at normal rates. ([AWS docs: deletingobjectversions](https://docs.aws.amazon.com/AmazonS3/latest/userguide/DeletingObjectVersions.html)) prune prints `files deleted` and `done`,
the repository index agrees the packs are gone, and every "pruned" byte stays
billed.

Measured: after a prune reporting "2/2 files deleted", the bucket still held
21 versions + 19 delete markers, about 14 KB of data that was supposed to be
gone.

The fix, which `restic-buckets.sh` applies: a `NoncurrentVersionExpiration` rule
(7 days) ([AWS docs: intro lifecycle rules](https://docs.aws.amazon.com/AmazonS3/latest/userguide/intro-lifecycle-rules.html)) plus `ExpiredObjectDeleteMarker` to clear the leftover
markers. ([AWS docs: intro lifecycle rules](https://docs.aws.amazon.com/AmazonS3/latest/userguide/intro-lifecycle-rules.html)) Noncurrent expiration is what makes prune actually
free storage; without it, versioning turns prune into a no-op.

### Getting immutability anyway: the two-bucket model

`restic copy` the repository into a **second bucket the primary never prunes**,
and put Object Lock (and, if you accept the restore time, Deep Archive) *there*:

```bash
# Use your own bucket names: the amzn-s3-demo- prefix is reserved for examples.
../../infra/restic-buckets.sh amzn-s3-demo-restic-repo amzn-s3-demo-restic-archive 30

export RESTIC_REPOSITORY=s3:s3.us-east-1.amazonaws.com/amzn-s3-demo-restic-repo
export RESTIC_PASSWORD_FILE=~/.restic-pass                       # the main repo's password
export RESTIC_ARCHIVE_PASSWORD_FILE=~/.restic-archive-pass       # a different password for the archive

./backup.sh --repo-bucket amzn-s3-demo-restic-repo \
  --copy-to s3:s3.us-east-1.amazonaws.com/amzn-s3-demo-restic-archive
```

On the first run `backup.sh` creates the archive repository for you, with
`restic -r ARCHIVE init --from-repo REPO --copy-chunker-params`. That gives the
archive its own password and the same chunker parameters as the main repo, so
copies deduplicate. ([restic docs: working with repos](https://restic.readthedocs.io/en/stable/045_working_with_repos.html)) Every run then does
`restic -r ARCHIVE copy --from-repo REPO`, with `RESTIC_FROM_PASSWORD_FILE` set
from your main password and `RESTIC_PASSWORD_FILE` set from the archive password.
`--from-repo` replaced the `--repo2` option, which restic deprecated in 0.14. ([restic blog: restic 0.14.0 released](https://restic.net/blog/2022-08-25/restic-0.14.0-released/))
The script only runs `restic init` when the repository does not
exist (restic exit code 10) and the AWS bucket exists. ([restic docs: scripting](https://restic.readthedocs.io/en/stable/075_scripting.html)) A network
error, a wrong password or a missing bucket stops the backup instead. restic's
`init` creates a bucket that does not exist, ([restic docs: preparing a new repo](https://restic.readthedocs.io/en/stable/030_preparing_a_new_repo.html)) and that bucket would
lack Block Public Access, the TLS-only policy and the lifecycle rules that
`infra/restic-buckets.sh` sets.

**Don't prune the locked copy.** It doesn't error. It appears to succeed and
frees nothing, for the reason above: Object Lock pins the bytes for the lock
window, ([AWS docs: object lock, object lock how deletes work](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-how-deletes-work)) and nothing on that bucket deletes them after it
lapses, so they stay billed until you delete them. ([AWS docs: deletingobjectversions](https://docs.aws.amazon.com/AmazonS3/latest/userguide/DeletingObjectVersions.html)) Treat the
locked copy as write-and-verify only, and size the lock window against your
storage budget because it only grows.

`restic check` works against the locked copy (verified live; it only reads pack
data). `restic repair` is untested here; don't rely on it.

---

## How the drill verifies this track

restic has nowhere to put a sidecar manifest object, but it backs up files. So
`backup.sh` writes `manifest.json` into the staged tree and **includes it in the
snapshot**. `restore-verify.sh` restores the snapshot and runs the same four
assertions as the other tracks, plus a fifth only restic offers,
`restic check --read-data-subset=5%`. The full table is in
[`../../drill/README.md`](../../drill/README.md#what-the-drill-asserts).

A **recovery point here is a snapshot ID**. There's no per-file `VersionId` to
pin; the snapshot is the point-in-time boundary.

Assertion 5 has no equivalent in the S3 tracks. Plain `restic check` verifies
repository structure but not pack contents; `--read-data-subset=5%` re-reads and
re-hashes a random 5% of pack files, ([restic docs: working with repos](https://restic.readthedocs.io/en/stable/045_working_with_repos.html)) catching rot in packs no
restore happened to touch.

Postgres works as in the reference track: set `PGVERIFY_SERVICE` to a
`pg_service.conf` entry for a scratch server (password in a `PGPASSFILE`) and the
drill runs `pg_restore --exit-on-error` and checks row counts. ([PostgreSQL docs: app pgrestore](https://www.postgresql.org/docs/current/app-pgrestore.html))
Without it, the snapshot is reported as not verified.

The drill alarms and exits 1 when the repository is unreachable or the password is
wrong, when there are no snapshots, and when the newest snapshot is older than
`--max-age-hours` (default 48), judged by the UTC stamp tag `backup.sh` adds.

---

## What restic does differently

**Deduplication.** Data is split into content-addressed chunks stored once, so
the second nightly snapshot of a barely changed tree adds almost nothing.

**Client-side encryption, always on.** restic encrypts before upload, so SSE-S3
on the bucket is a second layer. **Lose the repository password and the data is
gone.** ([restic docs: preparing a new repo](https://restic.readthedocs.io/en/stable/030_preparing_a_new_repo.html)) Set `RESTIC_PASSWORD_FILE` and back that file up
somewhere other than the repository it opens.

**Snapshots, not discrete objects.** There are no `backups/{date}/...` keys.
`restic snapshots --json` is the recovery-point index, and the scripts tag
snapshots `app-backup` so the drill finds ours and not unrelated ones sharing the
repo.

**Retention via `forget` + `prune`.** `backup.sh --forget` runs
`restic forget --tag app-backup --group-by host --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune`. ([restic docs: forget](https://restic.readthedocs.io/en/stable/060_forget.html))
With `--group-by host`, all snapshots from this host form one
group whatever their path, so the keep rules apply to all of them. `backup.sh` also
stages every run at the same path, which lets restic use the previous snapshot as a
parent and skip unchanged files. Never run `--forget` against the locked copy (see
above).

### Credentials: restic doesn't read AWS SSO profiles

With only `AWS_PROFILE` set to an SSO or assumed-role
profile, restic's S3 backend fails with `s3.getCredentials: no credentials found`.
restic expects credentials in environment variables, including
`AWS_SESSION_TOKEN` for temporary ones. ([restic docs: preparing a new repo](https://restic.readthedocs.io/en/stable/030_preparing_a_new_repo.html)) Export them first:

```bash
eval "$(aws configure export-credentials --format env)"
```

Static keys in `~/.aws/credentials` work directly. Exported session credentials
expire, so a long-running cron job needs to re-export per run.

---

## Quick start

```bash
cd tracks/restic    # from the repository root

# Use your own bucket name: the amzn-s3-demo- prefix is reserved for examples.
../../infra/restic-buckets.sh amzn-s3-demo-restic-repo

# Seed the sample app so there is something to back up
(cd ../../sample-app && python3 app.py init && python3 app.py add "hello")

# Create the password file once. Keep a copy somewhere other than the repository it opens.
openssl rand -base64 32 > ~/.restic-pass && chmod 600 ~/.restic-pass
export RESTIC_PASSWORD_FILE=~/.restic-pass
eval "$(aws configure export-credentials --format env)"

./backup.sh --dry-run                                # local only
./backup.sh --repo-bucket amzn-s3-demo-restic-repo   # runs restic init if the repo does not exist
# The topic ARN is a placeholder: create your own topic
# (aws sns create-topic --name backup-alarms) or leave --sns-topic-arn out.
./restore-verify.sh --repo-bucket amzn-s3-demo-restic-repo \
  --sns-topic-arn arn:aws:sns:us-east-1:123456789012:backup-alarms
```

Exit codes: `0` all passed, `1` a failure (SNS alarm sent), `2` a usage error or
missing tool.

## Live validation

Run against both a local filesystem repository and a real S3 repository bucket:
two snapshots with data changed between them,
`restic check --read-data-subset=5%` clean, drill exit 0 with correct
point-in-time results (6 rows vs 7 rows), and `restic copy` into an Object-Locked
archive bucket. There, a direct delete of a locked pack version
returned `AccessDenied ... object protected by object lock` ([AWS docs: object lock, object lock how deletes work](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-how-deletes-work))
while `restic check` still passed, and prune was a silent no-op as described
above. These are the authors' own runs; the bundle cannot reproduce them for you.
