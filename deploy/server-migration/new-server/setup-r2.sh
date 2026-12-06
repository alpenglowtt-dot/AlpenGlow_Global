#!/bin/bash
# Run as the deploy user (no sudo):  bash ~/ops/setup-r2.sh        (Sitting 5 step 2, 6 Dec 2026)
# Asks for the Cloudflare R2 details (the keys are not shown while typed), saves them as the
# rclone remote "r2" in ~/.config/rclone/rclone.conf (mode 600), then tests the bucket:
# write a small file, read it back, delete it. Changes nothing else; ~/ops/ops.env is untouched.
set -uo pipefail
echo "Cloudflare R2 setup for off-server backups. Nothing you type is shown or saved anywhere else."
read -rp  "Bucket name: " BUCKET
read -rp  "S3 endpoint (https://<account id>.r2.cloudflarestorage.com): " ENDPOINT
read -rsp "Access Key ID (hidden): " AK; echo
read -rsp "Secret Access Key (hidden): " SK; echo
BUCKET=$(echo "$BUCKET" | tr -d ' /'); ENDPOINT=$(echo "$ENDPOINT" | tr -d ' ' | sed 's#/*$##; s#/'"$BUCKET"'$##')
[ -n "$BUCKET" ] && [ -n "$ENDPOINT" ] && [ -n "$AK" ] && [ -n "$SK" ] || { echo "Something was empty; nothing saved."; exit 1; }
case "$ENDPOINT" in https://*.r2.cloudflarestorage.com) ;; *) echo "That endpoint does not look like https://<id>.r2.cloudflarestorage.com; nothing saved."; exit 1 ;; esac

rclone config delete r2 >/dev/null 2>&1
# no_head: rclone 1.60 (Ubuntu package) checks every upload with a HEAD that R2 answers
# "501 Not Implemented" although the object is stored (found 6 Dec 2026).
rclone config create r2 s3 provider Cloudflare env_auth false access_key_id "$AK" secret_access_key "$SK" \
  endpoint "$ENDPOINT" acl private no_check_bucket true no_head true >/dev/null || { echo "rclone could not save the remote."; exit 1; }
unset AK SK
chmod 600 ~/.config/rclone/rclone.conf
echo "Saved as rclone remote r2 (~/.config/rclone/rclone.conf, mode $(stat -c %a ~/.config/rclone/rclone.conf))."

echo "Testing the bucket..."
T=$(mktemp); echo "r2 test $(date -Is)" > "$T"; NAME="setup-test-$(date +%s).txt"
if rclone copyto "$T" "r2:$BUCKET/$NAME" && rclone cat "r2:$BUCKET/$NAME" | cmp -s - "$T" && rclone deletefile "r2:$BUCKET/$NAME"; then
  echo "OK: wrote, read back and deleted a test file in $BUCKET."
  echo "Bucket for ~/ops/ops.env: RCLONE_REMOTE=\"r2:$BUCKET\""
else
  echo "FAILED: the test file could not be written, read or deleted. Check the bucket name and that"
  echo "the API token has 'Object Read & Write' on this bucket. Run this script again to retry."
fi
rm -f "$T"
