# 7-year retention and legal holds

Retention periods expire; legal holds don't. A retention period meets a 7-year
mandate. Add a legal hold only when something such as litigation or an audit
needs a version kept for an unknown length of time. ([AWS docs: object lock, object lock legal holds](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-legal-holds))

## Retention period: time-bound, per object version

Set a bucket default so every new backup inherits it, rather than relying on the
backup script. S3 computes each version's retain-until date from its creation
time plus the default. ([AWS docs: object lock, object lock retention periods](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-periods)) The default takes `Days` or `Years`, not
both. ([AWS docs: api defaultretention](https://docs.aws.amazon.com/AmazonS3/latest/API/API_DefaultRetention.html))

```bash
# COMPLIANCE = nobody can delete early, including root. Choose deliberately.
aws s3api put-object-lock-configuration --bucket amzn-s3-demo-backup-bucket \
  --object-lock-configuration \
    'ObjectLockEnabled=Enabled,Rule={DefaultRetention={Mode=COMPLIANCE,Days=2557}}'
```

**Days or Years.** A 7-year calendar span is 2,557 days when it has two leap days
and 2,556 when it has one, so `Days=2557` covers the whole mandate. `Years=7` is
also valid. S3 computes the retain-until date from the creation time plus the
default. ([AWS docs: object lock, object lock retention periods](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-periods)) One place counts differently: when S3 checks the
`s3:object-lock-event-hold-duration-days` condition key, it counts 1 year as 365
days and ignores leap years, which makes 7 years 2,555 days. ([AWS docs: object lock managing](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock-managing.html)) That
rule applies to the policy condition. To see what your bucket applied, check one
object's `ObjectLockRetainUntilDate` with `head-object` after the first backup.
The bucket scripts write `Days`.

Per-object override to extend retention (COMPLIANCE retention can't be
shortened, [AWS docs: object lock, object lock retention modes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-modes) but anyone with `s3:PutObjectRetention` can extend
it [AWS docs: object lock, object lock retention periods](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-periods)):

```bash
aws s3api put-object-retention --bucket amzn-s3-demo-backup-bucket \
  --key "backups/2026-09-28/app-20260928T170609Z.dump" \
  --retention 'Mode=COMPLIANCE,RetainUntilDate=2033-09-28T00:00:00Z'
```

**COMPLIANCE is irreversible.** AWS documents that the only way to delete a
COMPLIANCE-locked object before its retain-until date is to delete the AWS
account. ([AWS docs: object lock, object lock retention modes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-modes)) Noncurrent versions are billed at the normal rates, ([AWS docs: deletingobjectversions](https://docs.aws.amazon.com/AmazonS3/latest/userguide/DeletingObjectVersions.html)) so a version
locked for 7 years costs storage for those 7 years. Model the cost before enabling it, and use
GOVERNANCE anywhere you might need to tear down. See
[`object-lock-modes.md`](object-lock-modes.md).

## Legal hold: open-ended, independent of retention

A legal hold has no expiry. It blocks deletion until someone with
`s3:PutObjectLegalHold` removes it, whether or not the retention period has
passed. ([AWS docs: object lock, object lock legal holds](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-legal-holds)) Use it for litigation preservation on top of whatever
retention already applies:

```bash
# Place a hold (survives retention expiry)
aws s3api put-object-legal-hold --bucket amzn-s3-demo-backup-bucket \
  --key "backups/2026-09-28/app-20260928T170609Z.dump" \
  --legal-hold Status=ON

# Release it when counsel says so (needs s3:PutObjectLegalHold)
aws s3api put-object-legal-hold --bucket amzn-s3-demo-backup-bucket \
  --key "backups/2026-09-28/app-20260928T170609Z.dump" \
  --legal-hold Status=OFF
```

Because a hold never expires, one forgotten hold blocks bucket deletion
indefinitely. It also keeps a superseded `uploads/` version past
`UploadVersionExpireDays`, and that version stays billed. ([AWS docs: object lock, object lock legal holds](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-legal-holds), [AWS docs: object lock managing](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock-managing.html))
Audit holds before
planning any teardown:

```bash
aws s3api get-object-legal-hold --bucket amzn-s3-demo-backup-bucket --key KEY
```

## What a 7-year horizon changes

- **Size the `uploads/` expiration to the lock.** S3 won't expire a version that
  is still locked, so a shorter `UploadVersionExpireDays` does nothing while the
  lock holds. ([AWS docs: object lock managing](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock-managing.html)) Set it to at least the retention period in days
  (2557 for a 7-year mandate). `bucket-setup.sh` refuses less than the retention
  days, and less than `noncurrent-days` + 180. AWS says lifecycle keeps working
  normally on protected objects and skips only versions that are still locked, so
  a version whose lock has lapsed expires like any other. ([AWS docs: object lock managing](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock-managing.html)) A legal
  hold or an extended retention keeps the version billed at least until the hold is
  released or the later retain-until date passes. ([AWS docs: object lock, object lock legal holds](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-legal-holds), [AWS docs: object lock, object lock retention periods](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-periods))
- **Don't re-run `bucket-setup.sh` with the defaults after the command above.**
  Step 3 of the script always calls `put-object-lock-configuration`, which replaces
  the bucket's default retention, so the defaults (GOVERNANCE, 30-day retention)
  replace your COMPLIANCE `Years=7` default for new backups. Existing locks are
  unaffected. The script also refuses to touch an existing bucket without `--force`.
  To set the full mandate, re-run it from the repository root with `--force` and
  `COMPLIANCE 2557`, and the expiration in days, for example
  `infra/bucket-setup.sh --force amzn-s3-demo-backup-bucket COMPLIANCE 2557 30 30 131072 2557`.
  It asks you to type the bucket name first. Or re-apply the `put-object-lock-configuration`
  command above after the script finishes.
- **The drill still only verifies recent copies.** Old recovery points sit in
  Deep Archive and are reported SKIPPED. Verify them on a separate, rarer
  schedule with an explicit `restore-object` first.
- **Deep Archive bills a 180-day minimum.** ([AWS docs: lifecycle transition general considerations, glacier pricing considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html#glacier-pricing-considerations)) Irrelevant at a
  7-year horizon, painful while you're experimenting.
- **restic's locked copy only grows.** `prune` can't free anything there, and
  nothing on that bucket expires the old versions. Size that deliberately; see
  [`restic-immutability-tradeoff.md`](restic-immutability-tradeoff.md).
