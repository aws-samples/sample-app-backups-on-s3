# Object Lock modes: GOVERNANCE vs COMPLIANCE

S3 Object Lock stores object versions write-once-read-many: a locked version
can't be overwritten or deleted until its retention expires. It works only in
versioned buckets, because the lock attaches to a specific version. ([AWS docs: object lock](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html))
You can enable it at creation or on an existing bucket. ([AWS docs: object lock configure, object lock configure existing bucket](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock-configure.html#object-lock-configure-existing-bucket))
What you can't do is go back: once enabled, Object Lock can't be
disabled and versioning can't be suspended on that bucket. ([AWS docs: object lock configure](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock-configure.html))

A lock protects the version, not the key. New versions and delete markers can
still be added on top; a delete that names the version ID returns
`403 AccessDenied`. ([AWS docs: object lock, object lock how deletes work](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-how-deletes-work))

Retention has two modes. Picking one is the least reversible decision in this
cookbook.

## GOVERNANCE: the default here

- Blocks deletes and overwrites of the version for the retention period.
- **Can be bypassed** by a principal with `s3:BypassGovernanceRetention` that sends
  `x-amz-bypass-governance-retention:true`. ([AWS docs: object lock, object lock retention modes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-modes)) So an admin can
  shorten or remove retention and clean up.
- Use it for demos and anything you might tear down. AWS also suggests it for
  testing retention settings before committing to COMPLIANCE. ([AWS docs: object lock, object lock retention modes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-modes))

## COMPLIANCE: regulated retention, irreversible

- No user can overwrite or delete the version during retention, including the
  account root user. The mode can't be changed and the period can't be shortened. ([AWS docs: object lock, object lock retention modes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-modes))
- Retention can still be **extended** by anyone with `s3:PutObjectRetention`. ([AWS docs: object lock, object lock retention periods](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-periods))
- Use it when no user, including the root user, should be able to delete the
  version during the retention period. ([AWS docs: object lock, object lock retention modes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-modes))

**The only way to delete a COMPLIANCE-locked object before its retain-until date
is to delete the AWS account.** ([AWS docs: object lock, object lock retention modes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-modes)) Noncurrent versions
are billed at the normal rates, ([AWS docs: deletingobjectversions](https://docs.aws.amazon.com/AmazonS3/latest/userguide/DeletingObjectVersions.html)) so a version locked for 7 years
costs storage for those 7 years. Don't point COMPLIANCE at a demo
bucket or anything you might want to tear down.

## Retention period vs legal hold

- **Retention period:** a time-bound lock with a retain-until date, in GOVERNANCE
  or COMPLIANCE mode. A bucket default applies `Days` or `Years` (not both) to
  every new version. ([AWS docs: object lock, object lock retention periods](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-periods), [AWS docs: api defaultretention](https://docs.aws.amazon.com/AmazonS3/latest/API/API_DefaultRetention.html))
- **Legal hold:** an on/off flag with no expiry, independent of retention. It
  stays until someone with `s3:PutObjectLegalHold` removes it, even after the
  retention period ends. ([AWS docs: object lock, object lock legal holds](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-legal-holds)) Use it for litigation preservation.

## This cookbook's defaults

- **GOVERNANCE** on the dump-track bucket and the restic archive copy: protective
  but reversible.
- **COMPLIANCE** documented as the opt-in for regulated retention (`bucket-setup.sh
  NAME COMPLIANCE DAYS`, or the CloudFormation `ObjectLockMode` parameter).
- **No Object Lock on the restic repository bucket.** See
  [`restic-immutability-tradeoff.md`](restic-immutability-tradeoff.md).
