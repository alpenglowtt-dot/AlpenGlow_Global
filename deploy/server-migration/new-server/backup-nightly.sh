#!/usr/bin/env bash
# Backup, run by cron every 6 hours as the deploy user (one local backup a day
# until an off-server copy is set up, see below). The old server had no backup.
#   backup-nightly.sh          as cron runs it
#   backup-nightly.sh --now    back up now, even if today's backup exists
#
# Covers every project listed in ~/ops/projects/*.conf (AlpenGlow, PSS, ...).
# Each project has its own Postgres, so each gets its own folder:
#   ~/backups/<YYYY-MM-DD_HHMM>/<project>/{public,globals,cluster}.sql.gz,
#   row-counts.txt, config.tar.gz
# plus server-config.tar.gz (nginx, ops settings) once per night.
# Keeps KEEP_DAYS days locally. If RCLONE_REMOTE is set in ~/ops/ops.env, the
# night's folder is also encrypted and copied off the server. A local-only
# backup does not survive a dead disk, so set it.
#
# ID photos (a project with ID_PROOFS=yes in its .conf, i.e. PSS, table public.id_proofs):
# the photo bytes are left out of public.sql and cluster.sql, which would otherwise carry
# every photo twice in every backup. Instead:
#   <project>/id_proofs.csv.gz    every photo row (who, side, replaced...) without the image
#                                 of a registered student; a waiting sign-up's image is in it
#   ~/backups/photos/<project>/<id>.gpg
#                                 each registered student's photo, saved once (a row's image
#                                 never changes), checked against the database's sha256 and
#                                 encrypted; never deleted (a student's photos are never
#                                 deleted either). Copied to $RCLONE_REMOTE/photos/, which the
#                                 KEEP_OFFSITE_DAYS clean-up below never touches.
# restore-photos.sh puts them back after restore-public.sh.
#
# healthcheck.sh alerts when ~/backups/last-success is older than 26 hours.
set -uo pipefail
umask 077

ROOT="$HOME/backups"
KEEP_DAYS=14
KEEP_OFFSITE_DAYS=14
RCLONE_REMOTE=""
# shellcheck disable=SC1091
[ -f "$HOME/ops/ops.env" ] && . "$HOME/ops/ops.env"

# Cron calls this every 6 hours. With an off-server copy (RCLONE_REMOTE set) every call
# backs up; without one, a second local copy the same day adds little, so the run is
# skipped while the last good backup is under 20 hours old: one local backup a day.
if [ -z "$RCLONE_REMOTE" ] && [ "${1:-}" != "--now" ] \
   && find "$ROOT/last-success" -mmin -1200 2>/dev/null | grep -q .; then
  exit 0
fi

D="$ROOT/$(date +%Y-%m-%d_%H%M)"
fail=0
mkdir -p "$D"
echo "== $(date -Is) backup -> $D"

dump() {  # dump <file> <command...>   (pipefail makes a failed dump fail the pipe)
  local out="$1"; shift
  if ! "$@" | gzip -c > "$out"; then echo "   FAILED: $out"; fail=1; fi
}

shopt -s nullglob
confs=("$HOME"/ops/projects/*.conf)
[ "${#confs[@]}" -gt 0 ] || { echo "   FAILED: no project files in ~/ops/projects"; fail=1; }

PASSFILE="$HOME/ops/backup.passphrase"
PHOTOS="$ROOT/photos"
PROOF_COLS="id, student_id, signup_request_id, side, mime_type, size_bytes, uploaded_by_staff_id, created_at, replaced_at, replaced_by_staff_id"

# The whole cluster without the ID photo bytes: what pg_dumpall writes, except that the
# "postgres" database (the only one holding the photos) is dumped the way pg_dumpall dumps
# it (\connect, no CREATE DATABASE) with the photo table's data left out.
cluster_without_photos() {
  $DB pg_dumpall -U supabase_admin --exclude-database=postgres || return 1
  printf '\n\\connect postgres\n\n'
  $DB pg_dump -U supabase_admin -d postgres --exclude-table-data=public.id_proofs || return 1
}

# Saves every registered student's photo named in id_proofs.csv.gz that is not saved yet.
archive_photos() {
  local dir="$PHOTOS/$NAME" tmp id sum want n=0 old=0
  mkdir -p "$dir"
  if [ ! -s "$PASSFILE" ]; then echo "   FAILED: $PASSFILE is missing, ID photos not saved"; fail=1; return; fi
  tmp=$(mktemp -d "$ROOT/.photo-XXXXXX")
  # Field 2 is student_id; no field of this export holds a comma or a quote.
  for id in $(zcat "$P/id_proofs.csv.gz" | awk -F, 'NR > 1 && $2 != "" { print $1 }'); do
    case "$id" in *[!0-9a-f-]*|"") echo "   FAILED: $NAME odd photo id"; fail=1; continue ;; esac
    if [ -s "$dir/$id.gpg" ]; then old=$((old + 1)); continue; fi
    want=$($DB psql -U supabase_admin -d postgres -X -tAc "select encode(sha256(image),'hex') from public.id_proofs where id='$id'")
    $DB psql -U supabase_admin -d postgres -X -tAc "select encode(image,'base64') from public.id_proofs where id='$id'" \
      | base64 -d > "$tmp/img" 2>/dev/null
    sum=$(sha256sum "$tmp/img" | cut -d' ' -f1)
    if [ -z "$want" ] || [ "$sum" != "$want" ]; then
      echo "   FAILED: $NAME photo $id did not read back intact"; fail=1; continue
    fi
    if gpg --batch --yes --pinentry-mode loopback --passphrase-file "$PASSFILE" \
         --symmetric --cipher-algo AES256 -o "$dir/$id.gpg.part" "$tmp/img" \
       && mv "$dir/$id.gpg.part" "$dir/$id.gpg"; then
      n=$((n + 1))
    else
      rm -f "$dir/$id.gpg.part"; echo "   FAILED: $NAME photo $id not encrypted"; fail=1
    fi
  done
  rm -rf "$tmp"
  echo "   ID photos: $n new, $old already saved"
}

for conf in "${confs[@]}"; do
  # Fresh variables per project so nothing leaks from the previous one.
  unset NAME BACKEND DB_CONTAINER ID_PROOFS
  # shellcheck disable=SC1090
  . "$conf"
  P="$D/$NAME"
  mkdir -p "$P"
  DB="docker exec $DB_CONTAINER"
  echo "-- $NAME ($DB_CONTAINER)"

  if [ "${ID_PROOFS:-}" = yes ]; then
    dump "$P/public.sql.gz"  $DB pg_dump -U supabase_admin -d postgres --schema=public --no-owner --exclude-table-data=public.id_proofs
    dump "$P/globals.sql.gz" $DB pg_dumpall -U supabase_admin --globals-only
    dump "$P/cluster.sql.gz" cluster_without_photos
    dump "$P/id_proofs.csv.gz" $DB psql -U supabase_admin -d postgres -X -v ON_ERROR_STOP=1 -c \
      "COPY (SELECT $PROOF_COLS, CASE WHEN student_id IS NULL THEN image END AS image FROM public.id_proofs ORDER BY id) TO STDOUT WITH (FORMAT csv, HEADER)"
    archive_photos
  else
    dump "$P/public.sql.gz"  $DB pg_dump    -U supabase_admin -d postgres --schema=public --no-owner
    dump "$P/globals.sql.gz" $DB pg_dumpall -U supabase_admin --globals-only
    dump "$P/cluster.sql.gz" $DB pg_dumpall -U supabase_admin
  fi

  # A dump that stopped half way still gzips cleanly, so check the end marker
  # ("database cluster dump complete", or "database dump complete" for the postgres
  # database that closes a cluster dump without photos; pg_dump 17.6+ writes a
  # \unrestrict line after it, hence the last 8 lines).
  if ! zcat "$P/cluster.sql.gz" 2>/dev/null | tail -8 | grep -qE "database (cluster )?dump complete"; then
    echo "   FAILED: $NAME cluster dump is incomplete"; fail=1
  fi

  # Row counts, so a restore can be checked against them.
  for t in $($DB psql -U supabase_admin -d postgres -X -tAc "select table_schema||'.'||table_name from information_schema.tables where table_schema in ('public') and table_type='BASE TABLE' order by 1"); do
    echo "$t $($DB psql -U supabase_admin -d postgres -X -tAc "select count(*) from $t")"
  done > "$P/row-counts.txt"
  [ -s "$P/row-counts.txt" ] || { echo "   FAILED: $NAME row counts"; fail=1; }

  # Secrets and config that exist only on the server. Missing optional files
  # (functions.env, docker-compose.limits.yml) are skipped.
  rel="${BACKEND#"$HOME"/}"
  files=()
  for f in .env functions.env docker-compose.yml docker-compose.override.yml docker-compose.limits.yml volumes/api volumes/functions; do
    [ -e "$BACKEND/$f" ] && files+=("$rel/$f")
  done
  tar czf "$P/config.tar.gz" -C "$HOME" "${files[@]}" 2>/dev/null \
    || { echo "   FAILED: $NAME config archive"; fail=1; }
done

# Server-wide settings: ops settings, project list, nginx sites and zones.
tar czf "$D/server-config.tar.gz" --ignore-failed-read \
  -C "$HOME" ops/ops.env ops/projects \
  -C / etc/nginx/sites-available etc/nginx/conf.d 2>/dev/null \
  || { echo "   FAILED: server config archive"; fail=1; }

if [ -n "$RCLONE_REMOTE" ]; then
  # The folder holds every secret and all customer data, so it is encrypted
  # into one file before it leaves the server. To open it later:
  #   gpg --batch --passphrase-file backup.passphrase -d FILE.tar.gpg | tar xf -
  ENC="$ROOT/$(basename "$D").tar.gpg"
  if [ ! -s "$PASSFILE" ]; then
    echo "   FAILED: $PASSFILE is missing, refusing to upload unencrypted"; fail=1
  elif tar cf - -C "$ROOT" "$(basename "$D")" \
       | gpg --batch --yes --pinentry-mode loopback --passphrase-file "$PASSFILE" \
             --symmetric --cipher-algo AES256 -o "$ENC" \
       && rclone copy "$ENC" "$RCLONE_REMOTE" --quiet; then
    # Only the dated backup files at the top of the bucket, never photos/.
    rclone delete "$RCLONE_REMOTE" --include "/20??-??-??_????.tar.gpg" --min-age "${KEEP_OFFSITE_DAYS}d" --quiet || true
  else
    echo "   FAILED: encrypted off-server copy to $RCLONE_REMOTE"; fail=1
  fi
  rm -f "$ENC"
  # ID photos (already encrypted, one file each): copy uploads only the ones not there yet.
  if [ -d "$PHOTOS" ] && ! rclone copy "$PHOTOS" "$RCLONE_REMOTE/photos" --exclude "*.part" --quiet; then
    echo "   FAILED: ID photos copy to $RCLONE_REMOTE/photos"; fail=1
  fi
else
  echo "   note: RCLONE_REMOTE not set, backup is on this server only"
fi

# Drop local backups older than KEEP_DAYS. Only touches dated folders.
find "$ROOT" -mindepth 1 -maxdepth 1 -type d -name '20??-??-??_????' -mtime +"$KEEP_DAYS" -exec rm -rf {} +

if [ "$fail" = 0 ]; then
  date -Is > "$ROOT/last-success"
  echo "   ok: $(du -sh "$D" | cut -f1)"
else
  echo "   BACKUP FINISHED WITH ERRORS"
  exit 1
fi
