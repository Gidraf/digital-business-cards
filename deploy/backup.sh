#!/usr/bin/env bash
#
# Off-server backups for the whole stack.
#
#   ./backup.sh                 # back up everything, upload, email a receipt
#   ./backup.sh postgres mongo  # only those components
#   ./backup.sh --no-upload     # write locally only (for testing)
#   ./backup.sh --prune-clickhouse   # after a successful ClickHouse upload,
#                                    # drop the old traces to reclaim disk
#
# Components: postgres  mongo  minio  clickhouse  volumes
#   postgres = every database on the VM (postgres-<db>.dump) + Postgres containers (pgcontainer-<name>.sql.gz)
#   minio / volumes = mirrored with rclone sync to gdrive:$FILES_PATH/<name> (only changes upload;
#   replaced/deleted files kept KEEP_CHANGED_DAYS in $FILES_PATH/changed/<stamp>/)
#   Databases + mongo + clickhouse go to the dated folder gdrive:$GDRIVE_PATH/<stamp>/ (KEEP_REMOTE_DAYS).
#
# Why not email the archives themselves: Gmail rejects attachments over 25MB,
# and these run to gigabytes. Everything goes to Google Drive through rclone;
# the email is the receipt — what was taken, how big, its checksum, and where
# to find it. Restore with ./restore.sh.
#
# One-time setup on the server:
#   apt install -y rclone
#   rclone config        # create a remote named "gdrive" (Google Drive)
#   rclone lsd gdrive:   # confirm it works
set -uo pipefail

# ── Configuration ────────────────────────────────────────────────────────────
STACK_ROOT="${STACK_ROOT:-/root/ajiriwa}"
[ -d "$STACK_ROOT" ] || STACK_ROOT="$HOME/Projects"

BACKUP_EMAIL="${BACKUP_EMAIL:-orenjagidraf@gmail.com}"
GDRIVE_REMOTE="${GDRIVE_REMOTE:-gdrive}"
GDRIVE_PATH="${GDRIVE_PATH:-ajiriwa-backups}"
# Staging lives on the big volume, not the root disk — these archives are large.
WORK_DIR="${WORK_DIR:-/mnt/HC_Volume_103347833/backup-staging}"
[ -d "$(dirname "$WORK_DIR")" ] || WORK_DIR="${TMPDIR:-/tmp}/backup-staging"
KEEP_REMOTE_DAYS="${KEEP_REMOTE_DAYS:-60}"
# Files (MinIO objects, docker volumes) are MIRRORED, not archived: only what changed uploads.
# Mirrors live outside GDRIVE_PATH so the dated-backup retention never touches them.
FILES_PATH="${FILES_PATH:-ajiriwa-files}"
KEEP_CHANGED_DAYS="${KEEP_CHANGED_DAYS:-30}"    # replaced/deleted files stay this long in <files>/changed/
MINIO_DATA_DIR="${MINIO_DATA_DIR:-/mnt/HC_Volume_103347833/minio-data}"
# Docker volumes to mirror (space separated). cbc-api_poster_data = CBC social poster state.
BACKUP_VOLUMES="${BACKUP_VOLUMES:-cbc-api_poster_data}"

STAMP="$(date +%Y-%m-%d_%H%M)"
DEST="$WORK_DIR/$STAMP"
REMOTE_DIR="$GDRIVE_REMOTE:$GDRIVE_PATH/$STAMP"

UPLOAD=1
PRUNE_CLICKHOUSE=0
COMPONENTS=()
for a in "$@"; do
  case "$a" in
    --no-upload)        UPLOAD=0 ;;
    --prune-clickhouse) PRUNE_CLICKHOUSE=1 ;;
    postgres|mongo|minio|clickhouse|volumes) COMPONENTS+=("$a") ;;
    *) echo "unknown argument: $a" >&2; exit 2 ;;
  esac
done
[ ${#COMPONENTS[@]} -eq 0 ] && COMPONENTS=(postgres mongo minio clickhouse volumes)

say()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m!!  %s\033[0m\n' "$*" >&2; }

mkdir -p "$WORK_DIR"
# One run at a time: the first MinIO mirror (120k files) can take longer than a day, and two
# rclone syncs to the same Drive folder would fight. A run that finds the lock taken exits.
exec 9>"$WORK_DIR/.backup.lock"
if ! flock -n 9; then
  warn "another backup run is still going (lock $WORK_DIR/.backup.lock); this one exits"
  exit 0
fi

mkdir -p "$DEST"

# Collected for the receipt: "name|status|size|sha256"
REPORT=()
FAILURES=0

record() { REPORT+=("$1|$2|$3|$4"); }

# Compress, checksum and record one finished dump.
finish_artifact() {
  local name=$1 path=$2
  if [ ! -s "$path" ]; then
    warn "$name produced nothing"
    record "$name" "FAILED" "-" "-"
    FAILURES=$((FAILURES + 1))
    return 1
  fi
  local size sha
  size=$(du -h "$path" | cut -f1)
  sha=$(sha256sum "$path" | cut -c1-16)
  record "$name" "OK" "$size" "$sha"
  say "$name -> $(basename "$path") ($size)"
}

# ── Postgres: EVERY database on the VM + Postgres containers (CBC's Langfuse) ─────────────────
# One file per database: postgres-<db>.dump (pg_dump -Fc, restore one with pg_restore).
# Done as the postgres OS user (cron runs as root), so no password is needed or stored.
# Without that user (dev machine) it falls back to the old single dump from Reactive-Resume's URL.
backup_postgres() {
  command -v pg_dump >/dev/null || { warn "pg_dump missing (apt install postgresql-client)"; record postgres FAILED - -; FAILURES=$((FAILURES+1)); return; }

  local dbs=""
  if id postgres >/dev/null 2>&1; then
    dbs=$(runuser -u postgres -- psql -Atc "SELECT datname FROM pg_database WHERE NOT datistemplate ORDER BY 1" 2>/dev/null)
  fi

  if [ -n "$dbs" ]; then
    local db
    for db in $dbs; do
      say "dumping PostgreSQL database $db"
      runuser -u postgres -- pg_dump -Fc "$db" > "$DEST/postgres-$db.dump" 2>"$DEST/pg.err" \
        || warn "pg_dump $db reported: $(tail -2 "$DEST/pg.err" | tr '\n' ' ')"
      rm -f "$DEST/pg.err"
      finish_artifact "pg:$db" "$DEST/postgres-$db.dump"
    done
  else
    # Reuse the app's own connection string; host.docker.internal is a
    # container-only name, so rewrite it for this host.
    local url="${BACKUP_DATABASE_URL:-}"
    if [ -z "$url" ] && [ -f "$STACK_ROOT/Reactive-Resume/.env" ]; then
      url=$(grep -E '^[[:space:]]*(export[[:space:]]+)?DATABASE_URL=' "$STACK_ROOT/Reactive-Resume/.env" \
            | tail -1 | sed -E 's/^[[:space:]]*(export[[:space:]]+)?DATABASE_URL=//; s/^["'"'"']//; s/["'"'"']$//')
    fi
    [ -n "$url" ] || { warn "no DATABASE_URL found"; record postgres FAILED - -; FAILURES=$((FAILURES+1)); return; }
    url="${url//host.docker.internal/127.0.0.1}"
    say "dumping PostgreSQL"
    pg_dump -Fc "$url" > "$DEST/postgres.dump" 2>"$DEST/postgres.err" \
      || warn "pg_dump reported: $(tail -2 "$DEST/postgres.err" | tr '\n' ' ')"
    rm -f "$DEST/postgres.err"
    finish_artifact postgres "$DEST/postgres.dump"
  fi

  # Postgres running inside containers (e.g. cbc-api-langfuse-db-1): pg_dumpall with the
  # container's own POSTGRES_USER, so no credentials are written here.
  local c
  for c in $(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null | awk '$2 ~ /^postgres/ {print $1}'); do
    say "dumping PostgreSQL container $c"
    docker exec "$c" sh -c 'pg_dumpall -U "${POSTGRES_USER:-postgres}"' 2>"$DEST/pg.err" \
      | gzip > "$DEST/pgcontainer-$c.sql.gz" \
      || warn "pg_dumpall $c reported: $(tail -2 "$DEST/pg.err" | tr '\n' ' ')"
    rm -f "$DEST/pg.err"
    # an empty gzip is ~20 bytes: treat under 1 KB as nothing produced
    [ "$(stat -c %s "$DEST/pgcontainer-$c.sql.gz" 2>/dev/null || echo 0)" -gt 1024 ] || : > "$DEST/pgcontainer-$c.sql.gz"
    finish_artifact "pg:$c" "$DEST/pgcontainer-$c.sql.gz"
  done
}

# ── MongoDB (CVPAP container) ────────────────────────────────────────────────
backup_mongo() {
  local c
  c=$(docker ps --format '{{.Names}}' | grep -m1 'mongodb' || true)
  [ -n "$c" ] || { warn "no running mongodb container"; record mongo SKIPPED - -; return; }

  say "dumping MongoDB from $c"
  # Credentials come from the container's own environment, so they are never
  # written into this script.
  docker exec "$c" sh -c \
    'mongodump --username "$MONGO_INITDB_ROOT_USERNAME" --password "$MONGO_INITDB_ROOT_PASSWORD" \
       --authenticationDatabase admin --archive --gzip' \
    > "$DEST/mongo.archive.gz" 2>"$DEST/mongo.err" \
    || warn "mongodump reported: $(tail -2 "$DEST/mongo.err" | tr '\n' ' ')"
  rm -f "$DEST/mongo.err"
  finish_artifact mongo "$DEST/mongo.archive.gz"
}

# ── Files: MinIO objects + docker volumes, mirrored to Drive ─────────────────────────────────────
# A tarball of 25+ GB every night would fill the staging disk and re-upload everything. Instead
# `rclone sync` keeps <FILES_PATH>/<name> on Drive identical to the folder, uploading only what
# changed; anything it would overwrite or delete is moved to <FILES_PATH>/changed/<stamp>/<name>
# first and kept KEEP_CHANGED_DAYS. MinIO's own on-disk format is mirrored as is (with
# .minio.sys), so a restore = stop MinIO, copy the folder back, start MinIO (see restore.sh).
mirror_dir() {   # name, local dir
  local name=$1 dir=$2
  [ -d "$dir" ] || { warn "$name: $dir not found"; record "$name" SKIPPED - -; return; }
  local size; size=$(du -sh "$dir" 2>/dev/null | cut -f1)
  if [ "$UPLOAD" -ne 1 ]; then
    record "$name" "DRY" "$size" "(mirror skipped: --no-upload)"; return
  fi
  command -v rclone >/dev/null && rclone listremotes 2>/dev/null | grep -q "^$GDRIVE_REMOTE:" \
    || { warn "$name: rclone remote '$GDRIVE_REMOTE' missing"; record "$name" FAILED "$size" -; FAILURES=$((FAILURES+1)); return; }
  say "mirroring $name ($size) to $GDRIVE_REMOTE:$FILES_PATH/$name"
  local log="$WORK_DIR/mirror-$name.log"
  if rclone sync "$dir" "$GDRIVE_REMOTE:$FILES_PATH/$name" \
       --backup-dir "$GDRIVE_REMOTE:$FILES_PATH/changed/$STAMP/$name" \
       --exclude ".minio.sys/tmp/**" --exclude ".minio.sys/multipart/**" \
       --transfers 8 --checkers 16 --fast-list --stats-one-line --stats 60s \
       --log-file "$log" --log-level NOTICE; then
    record "$name" "OK" "$size" "mirror"
  else
    warn "$name: rclone sync failed, see $log"
    record "$name" "FAILED" "$size" "see $log"
    FAILURES=$((FAILURES+1))
  fi
}

backup_minio() {
  mirror_dir minio "$MINIO_DATA_DIR"
}

backup_volumes() {
  local v mp
  for v in $BACKUP_VOLUMES; do
    mp=$(docker volume inspect -f '{{.Mountpoint}}' "$v" 2>/dev/null || true)
    [ -n "$mp" ] || { warn "docker volume $v not found"; record "vol:$v" SKIPPED - -; continue; }
    mirror_dir "vol-$v" "$mp"
  done
}

prune_changed() {
  [ "$UPLOAD" -eq 1 ] || return 0
  rclone delete "$GDRIVE_REMOTE:$FILES_PATH/changed" --min-age "${KEEP_CHANGED_DAYS}d" 2>/dev/null || true
  rclone rmdirs "$GDRIVE_REMOTE:$FILES_PATH/changed" --leave-root 2>/dev/null || true
}

# ── ClickHouse (Langfuse traces) ─────────────────────────────────────────────
backup_clickhouse() {
  local c
  c=$(docker ps --format '{{.Names}}' | grep -m1 'clickhouse' || true)
  [ -n "$c" ] || { warn "no running clickhouse container"; record clickhouse SKIPPED - -; return; }

  say "exporting ClickHouse (Langfuse traces) from $c"
  # Native format keeps types and restores straight back with INSERT FROM INFILE.
  local tables
  tables=$(docker exec "$c" clickhouse-client --query \
    "SELECT name FROM system.tables WHERE database='default' AND engine NOT LIKE '%View%'" 2>/dev/null)
  [ -n "$tables" ] || { warn "could not list ClickHouse tables"; record clickhouse FAILED - -; FAILURES=$((FAILURES+1)); return; }

  mkdir -p "$DEST/clickhouse"
  local t
  for t in $tables; do
    docker exec "$c" clickhouse-client --query \
      "SELECT * FROM default.\`$t\` FORMAT Native" 2>/dev/null \
      | gzip > "$DEST/clickhouse/$t.native.gz"
  done
  tar -cf "$DEST/clickhouse.tar" -C "$DEST" clickhouse && rm -rf "$DEST/clickhouse"
  finish_artifact clickhouse "$DEST/clickhouse.tar"
}

# ── Upload ───────────────────────────────────────────────────────────────────
upload() {
  [ "$UPLOAD" -eq 1 ] || { warn "--no-upload: archives left in $DEST"; return 1; }
  command -v rclone >/dev/null || { warn "rclone missing — archives kept in $DEST"; return 1; }
  rclone listremotes 2>/dev/null | grep -q "^$GDRIVE_REMOTE:" \
    || { warn "rclone remote '$GDRIVE_REMOTE' not configured — run: rclone config"; return 1; }

  say "uploading to $REMOTE_DIR"
  rclone copy "$DEST" "$REMOTE_DIR" --transfers 2 --stats-one-line --stats 30s || return 1

  # Retention: old backups age out so Drive does not fill up either.
  rclone delete "$GDRIVE_REMOTE:$GDRIVE_PATH" --min-age "${KEEP_REMOTE_DAYS}d" 2>/dev/null || true
  rclone rmdirs "$GDRIVE_REMOTE:$GDRIVE_PATH" --leave-root 2>/dev/null || true
  return 0
}

# ── Email receipt ────────────────────────────────────────────────────────────
send_receipt() {
  local uploaded=$1

  # Read the mail settings the app already uses rather than assuming a provider:
  # this deployment runs its own SMTP server, not Gmail. Mirrors how CVPAP
  # resolves them in app/services/__init__.py.
  local env_file="$STACK_ROOT/CVPAP/.env"
  envget() {
    [ -f "$env_file" ] || return 0
    grep -E "^[[:space:]]*(export[[:space:]]+)?$1=" "$env_file" 2>/dev/null \
      | tail -1 | sed -E "s/^[[:space:]]*(export[[:space:]]+)?$1=//; s/^[\"']//; s/[\"']$//"
  }
  # Values like ADMIN_EMAIL=gidraf@${DOMAIN} are filled in by docker compose, not by grep:
  # expand ${VAR} and $VAR from the same .env (one level deep is all the file uses).
  envexp() {
    local v; v="$(envget "$1")"
    local ref val n=0
    while [ $n -lt 5 ] && [[ "$v" =~ \$\{?([A-Za-z_][A-Za-z0-9_]*)\}? ]]; do
      n=$((n+1))
      ref="${BASH_REMATCH[0]}"; val="$(envget "${BASH_REMATCH[1]}")"
      v="${v//"$ref"/$val}"
    done
    printf '%s' "$v"
  }

  local smtp_user="${ADMIN_EMAIL:-$(envexp ADMIN_EMAIL)}"
  local smtp_pass="${ADMIN_EMAIL_PASSWORD:-$(envget ADMIN_EMAIL_PASSWORD)}"   # a password may contain $: never expand it
  [ -n "$smtp_user" ] || smtp_user="$(envexp MAIL_USERNAME)"

  # Host: MAIL_SERVER, then SMTP_SERVER, then mail.$DOMAIN — CVPAP's own order.
  local smtp_host="${MAIL_SERVER:-$(envexp MAIL_SERVER)}"
  [ -n "$smtp_host" ] || smtp_host="$(envexp SMTP_SERVER)"
  if [ -z "$smtp_host" ]; then
    local domain; domain="$(envexp DOMAIN)"
    [ -n "$domain" ] && smtp_host="mail.$domain"
  fi

  local smtp_port="${MAIL_PORT:-$(envexp MAIL_PORT)}"
  [ -n "$smtp_port" ] || smtp_port="$(envexp SMTP_PORT)"
  [ -n "$smtp_port" ] || smtp_port=587
  local use_ssl; use_ssl="$(envget MAIL_USE_SSL)"

  local rows="" line name status size sha
  for line in "${REPORT[@]}"; do
    IFS='|' read -r name status size sha <<< "$line"
    rows="$rows  $(printf '%-12s %-8s %-8s %s' "$name" "$status" "$size" "$sha")"$'\n'
  done

  local where disk
  where=$([ "$uploaded" -eq 0 ] && echo "$REMOTE_DIR" || echo "NOT UPLOADED — still on the server at $DEST")
  disk=$(df -h "$WORK_DIR" 2>/dev/null | awk 'NR==2{print $4" free of "$2}')

  local subject="[Backup $( [ $FAILURES -eq 0 ] && echo OK || echo "$FAILURES FAILED" )] Ajiriwa stack — $STAMP"
  local body="Backup run $STAMP

Component   Status   Size     SHA256 (first 16)
$rows
Location: $where
Files (MinIO, volumes) mirror: $GDRIVE_REMOTE:$FILES_PATH (changed/deleted kept ${KEEP_CHANGED_DAYS} days in changed/)
Staging disk: $disk

Restore with:  ./deploy/restore.sh $STAMP
List backups:  rclone ls $GDRIVE_REMOTE:$GDRIVE_PATH

This is a receipt, not the backup itself — the archives are gigabytes and
Gmail rejects attachments over 25MB. Copy them from Drive to keep your own
offline copy."

  if [ -z "$smtp_user" ] || [ -z "$smtp_pass" ] || [ -z "$smtp_host" ]; then
    warn "mail is not configured (need ADMIN_EMAIL, ADMIN_EMAIL_PASSWORD and MAIL_SERVER in $env_file) — printing the receipt instead"
    printf '%s\n' "$body"
    return
  fi

  # curl speaks SMTP, so no mail transfer agent has to be installed.
  local mail_file="$DEST/receipt.eml"
  {
    printf 'From: %s\r\n' "$smtp_user"
    printf 'To: %s\r\n' "$BACKUP_EMAIL"
    printf 'Subject: %s\r\n' "$subject"
    printf 'Content-Type: text/plain; charset=utf-8\r\n\r\n'
    printf '%s\r\n' "$body"
  } > "$mail_file"

  # Port 465 (or MAIL_USE_SSL) means implicit TLS, which is smtps://. Anything
  # else — 587 in particular — is STARTTLS on smtp://, negotiated by --ssl-reqd.
  # Getting this backwards fails as a TLS handshake error, not a login error.
  local url
  if [ "$(printf '%s' "$use_ssl" | tr 'A-Z' 'a-z')" = "true" ] || [ "$smtp_port" = "465" ]; then
    url="smtps://$smtp_host:$smtp_port"
  else
    url="smtp://$smtp_host:$smtp_port"
  fi

  local tls_opts=(--ssl-reqd)
  # A self-hosted server often presents a self-signed certificate.
  [ "${MAIL_INSECURE_TLS:-$(envget MAIL_INSECURE_TLS)}" = "true" ] && tls_opts+=(--insecure)

  # Keep curl's error: "authentication failed" and "connection refused" need
  # very different fixes, and -s alone would hide both.
  say "sending receipt via $url as $smtp_user"
  local smtp_err="$DEST/smtp.err"
  if curl -s --show-error "${tls_opts[@]}" --url "$url" \
       --user "$smtp_user:$smtp_pass" \
       --mail-from "$smtp_user" --mail-rcpt "$BACKUP_EMAIL" \
       --upload-file "$mail_file" 2>"$smtp_err"; then
    say "receipt emailed to $BACKUP_EMAIL"
    rm -f "$mail_file" "$smtp_err"
  else
    warn "could not send the receipt via $url: $(tr '\n' ' ' < "$smtp_err")"
    # Keep the receipt somewhere this run does not delete.
    local kept="${WORK_DIR}/last-failed-receipt.eml"
    mv -f "$mail_file" "$kept" 2>/dev/null && warn "receipt kept at $kept"
    rm -f "$smtp_err"
    warn "check MAIL_SERVER/MAIL_PORT/ADMIN_EMAIL/ADMIN_EMAIL_PASSWORD in $env_file; set MAIL_INSECURE_TLS=true if the server uses a self-signed certificate"
  fi
}

# ── Reclaim ClickHouse space (only after a verified upload) ──────────────────
prune_clickhouse() {
  [ "$PRUNE_CLICKHOUSE" -eq 1 ] || return 0
  local c
  c=$(docker ps --format '{{.Names}}' | grep -m1 'clickhouse' || true)
  [ -n "$c" ] || return 0
  if [ ! -s "$DEST/clickhouse.tar" ]; then
    warn "refusing to prune ClickHouse: no export was produced"
    return 0
  fi
  if [ "$1" -ne 0 ]; then
    warn "refusing to prune ClickHouse: the upload did not succeed"
    return 0
  fi

  say "truncating Langfuse trace tables (export is safely uploaded)"
  # Only the high-volume observability tables. Prompts and project config live
  # in Langfuse's PostgreSQL, not here, so they are untouched.
  local t
  for t in traces observations scores event_log; do
    docker exec "$c" clickhouse-client --query "TRUNCATE TABLE IF EXISTS default.\`$t\`" 2>/dev/null \
      && echo "  truncated $t"
  done
}

# ── Run ──────────────────────────────────────────────────────────────────────
for comp in "${COMPONENTS[@]}"; do
  case "$comp" in
    postgres)   backup_postgres ;;
    mongo)      backup_mongo ;;
    minio)      backup_minio ;;
    volumes)    backup_volumes ;;
    clickhouse) backup_clickhouse ;;
  esac
done

upload; uploaded=$?
prune_changed
send_receipt "$uploaded"
prune_clickhouse "$uploaded"

# Local staging is disposable once it is on Drive.
if [ "$uploaded" -eq 0 ]; then
  rm -rf "$DEST"
  say "done — uploaded and local staging cleared"
else
  warn "done — archives kept locally at $DEST"
fi

exit $([ $FAILURES -eq 0 ] && echo 0 || echo 1)
