# restic immutability tradeoff: why the repository bucket is not locked

**Don't apply Object Lock or a Glacier/Deep Archive lifecycle to a live restic
repository bucket.** Lock it and prune can never free space; archive it and check
and restore stall on unreadable packs.

## Why

restic keeps backups as content-addressed pack files, and its maintenance has to
change the repository:

- **`prune` deletes pack files.** After `forget` drops snapshots, `prune` removes
  data nothing references any more. ([restic docs: forget](https://restic.readthedocs.io/en/stable/060_forget.html)) Under Object Lock, the
  delete only adds a delete marker on a versioned bucket and the locked version
  stays, ([AWS docs: object lock, object lock how deletes work](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-how-deletes-work)) so the repository only grows.
- **`check` and `restore` need immediate, random reads.** Glacier Flexible
  Retrieval and Deep Archive objects can't be read until you restore a temporary
  copy. ([AWS docs: lifecycle transition general considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html)) restic's FAQ says it doesn't natively support cold
  storage, keeps metadata files in Standard, and offers Glacier restores only as an
  early-alpha feature (`RESTIC_FEATURES=s3-restore`) whose restores can hang "from
  1 up to 42 hours". ([restic docs: faq](https://restic.readthedocs.io/en/stable/faq.html))

## The rule

**The restic repository bucket stays STANDARD, Object Lock off, no archive
lifecycle.** Versioning, Block Public Access, and SSE-S3 stay on, and versioning
needs a `NoncurrentVersionExpiration` rule or prune frees nothing (next section). ([AWS docs: intro lifecycle rules](https://docs.aws.amazon.com/AmazonS3/latest/userguide/intro-lifecycle-rules.html))

## prune on a versioned bucket is a silent no-op

restic deletes pack objects without a version ID. On a versioned bucket S3 answers
that with a delete marker and keeps the real version as noncurrent, still billed
at normal rates. ([AWS docs: deletingobjectversions](https://docs.aws.amazon.com/AmazonS3/latest/userguide/DeletingObjectVersions.html)) prune reports success either way.

Measured: a prune reporting "2/2 files deleted" left 21 versions and 19 delete
markers in the bucket. `infra/restic-buckets.sh` therefore
expires noncurrent versions after 7 days and removes expired delete markers. ([AWS docs: intro lifecycle rules](https://docs.aws.amazon.com/AmazonS3/latest/userguide/intro-lifecycle-rules.html))

## Getting immutability or archival anyway: two buckets

`restic copy --from-repo` the repository (or replicate it) into a **second bucket the
primary never prunes**, and apply Object Lock and/or a Deep Archive lifecycle to
that second bucket only. `infra/restic-buckets.sh REPO ARCHIVE DAYS` creates the
pair, with GOVERNANCE on the archive copy and its Deep Archive rule commented out.

## The tradeoff you have to size for

- The locked copy is **append-only** for the lock window. Running `prune` on it
  doesn't error; it appears to succeed and frees nothing. Don't
  run it. Storage there only grows, so size the lock window against your
  retention requirement and budget.
- `restic check` against the locked copy **passes** (verified live; it reads,
  it doesn't delete). `restic repair` is untested here; don't
  rely on it.
- If you also archive the copy to Deep Archive, restoring from it needs the
  experimental restore feature above and hours of retrieval. Treat it as the copy
  of last resort, not a recovery path.

## Contrast with the dump tracks

The `aws-cli-sync` and `rclone` tracks write **discrete, self-contained objects**
(a dump and a manifest) under dated keys. Nothing reads old copies except a
restore, and nothing needs to delete them mid-life, so Object Lock and Deep
Archive fit. A restic repository is a live data structure that restic rewrites,
not a pile of independent objects.
