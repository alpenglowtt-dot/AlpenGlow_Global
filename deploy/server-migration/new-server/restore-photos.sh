#!/usr/bin/env bash
# Puts a backup's ID photos back (PSS, table public.id_proofs; see backup-nightly.sh).
# Run as deploy right after restore-public.sh restored the same backup's public.sql.gz:
#
#   ~/ops/restore-photos.sh <db-container> <backup-folder>/<project> [database]
#   ~/ops/restore-photos.sh pss-db ~/backups/2026-12-06_1102/pss
#
# Reads <backup-folder>/<project>/id_proofs.csv.gz (every photo row; a waiting sign-up's
# image is in it) and, for each registered student's photo, ~/backups/photos/<project>/<id>.gpg.
# After a lost server, fetch those first:  rclone copy "$RCLONE_REMOTE/photos" ~/backups/photos
# Needs ~/ops/backup.passphrase. All rows go in in one transaction (all or nothing), and the
# table's own checks (image size = size_bytes, one current photo per side) apply to each.
# The table must be empty, as restore-public.sh leaves it (the dump carries no photo rows).
# A row whose student or sign-up is not in the restored data (written in the seconds between
# the dumps) is skipped and counted.
set -uo pipefail

C="${1:?database container, e.g. pss-db}"
B="${2:?backup folder of the project, e.g. ~/backups/<date>/pss}"
DBNAME="${3:-postgres}"
B="${B%/}"
PHOTOS="$HOME/backups/photos/$(basename "$B")"
PASSFILE="$HOME/ops/backup.passphrase"
CSV="$B/id_proofs.csv.gz"
COLS="id, student_id, signup_request_id, side, mime_type, size_bytes, uploaded_by_staff_id, created_at, replaced_at, replaced_by_staff_id, image"

[ -s "$CSV" ] || { echo "No such file: $CSV"; exit 1; }
[ -s "$PASSFILE" ] || { echo "No $PASSFILE: the photos cannot be decrypted"; exit 1; }

# Field 2 is student_id; no field of this export holds a comma or a quote.
ids=$(zcat "$CSV" | awk -F, 'NR > 1 && $2 != "" { print $1 }')
rows=$(zcat "$CSV" | awk 'NR > 1' | wc -l)
missing=0
for id in $ids; do
  case "$id" in *[!0-9a-f-]*) echo "odd photo id in $CSV"; exit 1 ;; esac
  [ -s "$PHOTOS/$id.gpg" ] || { echo "   missing: $PHOTOS/$id.gpg"; missing=$((missing + 1)); }
done
[ "$missing" = 0 ] || { echo "==> $missing photo file(s) missing, nothing restored"; exit 1; }
echo "==> $rows photo rows, $(printf '%s\n' $ids | grep -c .) of them from $PHOTOS"

{
  echo "BEGIN;"
  echo "DO \$\$ BEGIN IF EXISTS (SELECT 1 FROM public.id_proofs) THEN"
  echo "  RAISE EXCEPTION 'public.id_proofs is not empty: run this right after restore-public.sh'; END IF; END \$\$;"
  echo "CREATE TEMP TABLE r AS SELECT * FROM public.id_proofs WITH NO DATA;"
  echo "COPY r ($COLS) FROM STDIN WITH (FORMAT csv, HEADER);"
  zcat "$CSV"
  echo '\.'
  for id in $ids; do
    printf "UPDATE r SET image = decode('"
    gpg --batch --quiet --pinentry-mode loopback --passphrase-file "$PASSFILE" -d "$PHOTOS/$id.gpg" | base64 -w0
    printf "', 'base64') WHERE id = '%s';\n" "$id"
  done
  echo "INSERT INTO public.id_proofs SELECT * FROM r"
  echo " WHERE (student_id IS NULL OR student_id IN (SELECT id FROM public.students))"
  echo "   AND (signup_request_id IS NULL OR signup_request_id IN (SELECT id FROM public.signup_requests));"
  echo "SELECT 'restored ' || (SELECT count(*) FROM public.id_proofs) || ', skipped ' || ((SELECT count(*) FROM r) - (SELECT count(*) FROM public.id_proofs));"
  echo "COMMIT;"
} | docker exec -i "$C" psql -U postgres -d "$DBNAME" -X -q -tA -v ON_ERROR_STOP=1
rc=$?
[ "$rc" = 0 ] && echo "==> done" || echo "==> FAILED (nothing restored)"
exit "$rc"
