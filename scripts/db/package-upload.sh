#!/usr/bin/env bash
# Encrypts a verified backup directory with age and uploads it to Cloudflare R2.
#
#   AGE_RECIPIENTS   one or more age public keys (age1...), space or newline
#                    separated. Only the matching PRIVATE key can decrypt; it
#                    never exists on GitHub.
#   R2_ACCOUNT_ID, R2_BUCKET, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY
#
# Layout in the bucket:
#   daily/YYYY/MM/help24-YYYYMMDDTHHMMSSZ.tar.age     every run
#   monthly/YYYY/help24-YYYYMMDDTHHMMSSZ.tar.age      also, on the 1st (UTC)
# Retention is set by R2 lifecycle rules (see the runbook), not here.
set -euo pipefail

DIR="${1:?usage: package-upload.sh <backup-dir>}"
: "${AGE_RECIPIENTS:?}" "${R2_ACCOUNT_ID:?}" "${R2_BUCKET:?}" "${R2_ACCESS_KEY_ID:?}" "${R2_SECRET_ACCESS_KEY:?}"

[[ -f "$DIR/manifest.txt" ]] && grep -q '^drill_tables_verified=' "$DIR/manifest.txt" \
  || { echo "::error::refusing to upload a backup that has not passed the restore drill"; exit 1; }

stamp=$(date -u +%Y%m%dT%H%M%SZ)
name="help24-$stamp.tar.age"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

recipient_args=()
for r in $AGE_RECIPIENTS; do recipient_args+=(-r "$r"); done

# Only the files needed to restore and to audit the drill; never restore.log.
tar -C "$DIR" -cf - help24.dump fingerprint.tsv roles.txt extensions.txt schema.sql manifest.txt \
  | age "${recipient_args[@]}" -o "$work/$name"

export AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
export AWS_DEFAULT_REGION=auto
# R2 does not support every checksum the newest AWS CLI adds by default.
export AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
endpoint="https://$R2_ACCOUNT_ID.r2.cloudflarestorage.com"

key="daily/${stamp:0:4}/${stamp:4:2}/$name"
aws s3 cp "$work/$name" "s3://$R2_BUCKET/$key" --endpoint-url "$endpoint" --only-show-errors

# Confirm it landed with the right size.
local_size=$(stat -c %s "$work/$name")
remote_size=$(aws s3api head-object --bucket "$R2_BUCKET" --key "$key" --endpoint-url "$endpoint" \
  --query ContentLength --output text)
if [[ "$local_size" != "$remote_size" ]]; then
  echo "::error::uploaded size $remote_size does not match local $local_size"
  exit 1
fi

if [[ "${stamp:6:2}" == "01" ]]; then
  aws s3 cp "$work/$name" "s3://$R2_BUCKET/monthly/${stamp:0:4}/$name" --endpoint-url "$endpoint" --only-show-errors
  echo "Monthly copy stored."
fi

echo "Uploaded $key ($((local_size / 1024)) KiB, encrypted)."
