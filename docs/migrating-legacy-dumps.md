# Migrating an existing archive of dumps

You already have years of `backup-2019-04-11.sql.gz` files on a NAS. Moving them
into the cookbook's bucket **with checksums preserved** means the drill can check
migrated copies the same way it checks fresh ones.

Hash at the source, before the bytes move. A checksum computed after upload only
proves the upload was self-consistent; it can't tell you the file was already
corrupt on the old disk.

```bash
#!/usr/bin/env bash
# Migrate a directory of legacy dumps into the cookbook's layout.
set -euo pipefail
shopt -s nullglob
BUCKET="amzn-s3-demo-backup-bucket"   # use your own bucket name
SRC="/mnt/nas/old-backups"

files=("$SRC"/*.sql.gz)
if [[ "${#files[@]}" -eq 0 ]]; then
  echo "ERROR: no .sql.gz files found in $SRC" >&2; exit 1
fi

for f in "${files[@]}"; do
  base="$(basename "$f")"

  # 1. Hash AT THE SOURCE, before anything moves.
  sha="$(sha256sum "$f" | awk '{print $1}')"
  size="$(wc -c < "$f" | tr -d ' ')"

  # 2. Preserve the original date in the key so recency ordering stays correct.
  #    The drill orders recovery points by the timestamp in the name and, for
  #    files like these with none, by the date in the key, so a wrong date here
  #    would make an ancient backup look like the newest one. Names must contain YYYY-MM-DD.
  if ! d="$(echo "$base" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}')"; then
    echo "ERROR: no YYYY-MM-DD date found in filename: $base" >&2; exit 1
  fi
  key="backups/${d}/legacy-${base}"

  # 3. Upload, asking S3 to verify the transfer (rejected on checksum mismatch).
  aws s3api put-object --bucket "$BUCKET" --key "$key" \
    --body "$f" --checksum-algorithm SHA256 >/dev/null

  # 4. Re-read and confirm the stored bytes match the SOURCE hash.
  tmp="$(mktemp)"
  aws s3api get-object --bucket "$BUCKET" --key "$key" "$tmp" >/dev/null
  if [[ "$(sha256sum "$tmp" | awk '{print $1}')" != "$sha" ]]; then
    echo "MIGRATION FAILED (checksum mismatch): $base" >&2; exit 1
  fi
  rm -f "$tmp"

  # 5. Write a manifest so restore-verify.sh treats it like any other backup.
  #    engine "legacy": the drill checks sha256 + size only (a .sql.gz is not
  #    a SQLite file, so there is nothing to restore it into).
  mf="$(mktemp)"
  jq -n --arg k "$key" --arg s "$sha" --argjson z "$size" \
    --arg c "$(date -u +%FT%TZ)" --arg n "legacy" \
    '{schema:"app-backups-on-s3/manifest@1", created_at:$c, tool:"migration",
      db:{name:$n, engine:"legacy", row_counts:{}},
      dump:{key:$k, size:$z, sha256:$s},
      uploads:{prefix:"uploads/", files:[]}}' > "$mf"
  aws s3api put-object --bucket "$BUCKET" --key "${key}.manifest.json" \
    --body "$mf" --content-type application/json \
    --checksum-algorithm SHA256 >/dev/null
  rm -f "$mf"

  echo "migrated: $base -> $key"
done
```

Three consequences:

- **Migrated dumps pass on checksum alone.** With `engine: "legacy"` the drill
  checks sha256 and size, logs `unknown engine — checksum verified only`, and
  counts the point as passed, not as "not verified". A run that checks only
  legacy points can exit 0 without restoring anything. If you can restore each
  legacy dump once, record real row counts and `engine: "postgres"` in its
  manifest so the drill restores it too.
- **Object Lock applies on write.** Migrated objects inherit the bucket's default
  retention the moment they land, ([AWS docs: object lock, object lock retention periods](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html#object-lock-retention-periods)) so a COMPLIANCE bucket locks
  your entire legacy archive immediately. Migrate into a GOVERNANCE bucket first
  if you want room to fix mistakes.
- **Check migrated copies before deleting the originals.** The drill takes the
  newest recovery points, so once `--count` fresh backups exist, 2019-dated legacy
  keys are never picked. Filter on the `legacy-` key prefix:

  ```bash
  tracks/aws-cli-sync/restore-verify.sh --bucket amzn-s3-demo-backup-bucket --db-name legacy --count 50
  ```

  Run it from the repository root. `--db-name legacy` keeps only manifests whose key contains `/legacy-`. Set
  `--count` to the number of files you migrated. The age rule counts from the
  upload, not the date in the key, so migrated dumps over 128 KB ([AWS docs: lifecycle transition general considerations](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html)) move to Deep
  Archive `ArchiveDumpsAfterDays` after you migrate them and are then reported
  SKIPPED. Run this check before then. ([AWS docs: intro lifecycle rules, intro lifecycle rules number of days](https://docs.aws.amazon.com/AmazonS3/latest/userguide/intro-lifecycle-rules.html#intro-lifecycle-rules-number-of-days))
