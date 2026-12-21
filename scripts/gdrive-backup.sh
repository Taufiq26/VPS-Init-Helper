#!/usr/bin/env bash
# vps-init-helper — gdrive-backup.sh
#
# Backup otomatis terjadwal ke Google Drive (atau remote rclone lain).
# Isi archive sama dengan backup.sh: dump database + config nginx +
# telegram.conf + docker-compose files (+ file tambahan pilihanmu), dienkripsi
# GPG AES-256. Archive dari Google Drive bisa langsung dipulihkan dengan
# restore.sh.
#
# Usage:
#   sudo ./gdrive-backup.sh setup    wizard: rclone + Google Drive, config, cron, uji coba
#   sudo ./gdrive-backup.sh run      backup database & config sekarang (dipakai cron harian)
#   sudo ./gdrive-backup.sh assets   sinkron bucket MinIO ke remote (dipakai cron), bisa terenkripsi
#   sudo ./gdrive-backup.sh status   tampilkan backup terbaru di remote
#   sudo ./gdrive-backup.sh disable  hentikan jadwal otomatis (config & backup di remote tetap)
#   sudo ./gdrive-backup.sh enable   nyalakan lagi jadwal otomatis dari config
#
# Bisa dipakai di server yang di-setup dengan setup.sh maupun server lain:
# cukup copy file ini ke server lalu jalankan "setup", script memasang dirinya
# sendiri ke /root/vps-init-helper/scripts/.

set -euo pipefail
umask 077

BASE_DIR="${VIH_BASE_DIR:-/root/vps-init-helper}"
CONF_FILE="$BASE_DIR/gdrive-backup.conf"
INSTALL_PATH="$BASE_DIR/scripts/gdrive-backup.sh"
LOG_DIR="$BASE_DIR/logs"
TELEGRAM_CONF="$BASE_DIR/telegram.conf"
CRON_FILE="${VIH_CRON_FILE:-/etc/cron.d/vps-init-helper-gdrive-backup}"
LOGROTATE_FILE="${VIH_LOGROTATE_FILE:-/etc/logrotate.d/vps-init-helper-gdrive-backup}"
LOCK_FILE="${VIH_LOCK_FILE:-/run/vps-init-helper-gdrive-backup.lock}"
ARCHIVE_PREFIX="vps-backup"
MINIO_REMOTE="vihminio"
CRYPT_REMOTE="vihcrypt"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
HOST="$(hostname -s 2>/dev/null || hostname)"

# Nilai default, ditimpa oleh gdrive-backup.conf
RCLONE_REMOTE=""
PASSPHRASE_FILE="$BASE_DIR/backup-passphrase"
LOCAL_DIR="$BASE_DIR/backups/gdrive"
LOCAL_KEEP=2
KEEP_DAILY_DAYS=7
KEEP_WEEKLY_DAYS=35
KEEP_MONTHLY_DAYS=180
BACKUP_POSTGRES="no"
PG_BIN_DIR=""
PG_PORT=5432
BACKUP_MYSQL="no"
MYSQL_DEFAULTS_FILE=""
BACKUP_MONGO="no"
MONGO_USER=""
MONGO_AUTH_DB="admin"
MONGO_CONFIG_FILE=""
BACKUP_NGINX="yes"
EXTRA_PATHS=""
ASSETS_ENABLED="no"
ASSETS_SCHEDULE="monthly"
ASSETS_DAY=1
MINIO_ENDPOINT=""
MINIO_ACCESS_KEY=""
MINIO_SECRET_KEY=""
MINIO_BUCKETS=""
ASSETS_REMOTE=""
# yes = berkas MinIO dienkripsi rclone crypt memakai passphrase backup. Kosong (config
# lama) dianggap no, supaya sinkron yang sudah berjalan tidak tiba-tiba upload ulang.
ASSETS_ENCRYPT=""
# Berkas yang dihapus/diganti di MinIO disimpan di deleted/<tanggal>/ selama sekian hari.
# 0 = simpan selamanya.
KEEP_DELETED_DAYS=30
HEALTHCHECK_URL=""
NOTIFY_ON_SUCCESS="no"
DAILY_TIME="02:30"

CONFIG_KEYS=(
  RCLONE_REMOTE PASSPHRASE_FILE LOCAL_DIR LOCAL_KEEP
  KEEP_DAILY_DAYS KEEP_WEEKLY_DAYS KEEP_MONTHLY_DAYS
  BACKUP_POSTGRES PG_BIN_DIR PG_PORT BACKUP_MYSQL MYSQL_DEFAULTS_FILE
  BACKUP_MONGO MONGO_USER MONGO_AUTH_DB MONGO_CONFIG_FILE
  BACKUP_NGINX EXTRA_PATHS
  ASSETS_ENABLED ASSETS_SCHEDULE ASSETS_DAY MINIO_ENDPOINT MINIO_ACCESS_KEY
  MINIO_SECRET_KEY MINIO_BUCKETS ASSETS_REMOTE ASSETS_ENCRYPT KEEP_DELETED_DAYS
  HEALTHCHECK_URL NOTIFY_ON_SUCCESS DAILY_TIME
)

CURRENT_STEP=""
JOB_NAME="backup"
WORKDIR=""
ARCHIVE=""

# ============================================================
# Helpers
# ============================================================

log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
fail() { log "GAGAL: $*" >&2; exit 1; }
step() { CURRENT_STEP="$1"; log "$1"; }

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "Jalankan sebagai root: sudo $0 ${1:-}" >&2
    exit 1
  fi
}

# Owner root dan tidak bisa dibaca/ditulis group/other. File ini di-source
# sebagai root, jadi config yang bisa diubah user lain = celah eskalasi.
assert_private_file() {
  local file="$1" owner mode
  owner="$(stat -c '%u' "$file")"
  mode="$(stat -c '%a' "$file")"
  [ "$owner" = "0" ] || fail "$file harus dimiliki root."
  (( (8#$mode & 8#077) == 0 )) || fail "$file harus chmod 600 (sekarang $mode)."
}

load_config() {
  [ -f "$CONF_FILE" ] || fail "Config $CONF_FILE belum ada. Jalankan dulu: sudo $INSTALL_PATH setup"
  assert_private_file "$CONF_FILE"
  # shellcheck disable=SC1090
  . "$CONF_FILE"
  validate_config
}

validate_config() {
  [ -n "$RCLONE_REMOTE" ] || fail "RCLONE_REMOTE kosong di $CONF_FILE."
  case "$RCLONE_REMOTE" in
    *:*) ;;
    *) fail "RCLONE_REMOTE harus berformat nama-remote:folder (contoh gdrive:vps-backups/web)." ;;
  esac
  local key
  for key in LOCAL_KEEP KEEP_DAILY_DAYS KEEP_WEEKLY_DAYS KEEP_MONTHLY_DAYS ASSETS_DAY PG_PORT KEEP_DELETED_DAYS; do
    [[ "${!key}" =~ ^[0-9]+$ ]] || fail "$key harus angka (sekarang '${!key}')."
  done
}

rc() {
  RCLONE_DRIVE_USE_TRASH=false rclone --retries 3 --low-level-retries 10 "$@"
}

# Token bot dikirim lewat config curl di stdin (-K -), bukan argumen,
# supaya tidak terlihat di `ps`.
notify() {
  local message="$1" TELEGRAM_BOT_TOKEN="" TELEGRAM_CHAT_ID=""
  [ -f "$TELEGRAM_CONF" ] || return 0
  # shellcheck disable=SC1090
  . "$TELEGRAM_CONF"
  if [ -z "$TELEGRAM_BOT_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; then
    return 0
  fi
  printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TELEGRAM_BOT_TOKEN" \
    | curl -s -m 15 -o /dev/null -K - \
        --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" \
        --data-urlencode "text=$message" \
    || log "PERINGATAN: notifikasi Telegram gagal terkirim."
}

ping_healthcheck() {
  [ -n "$HEALTHCHECK_URL" ] || return 0
  curl -fsS -m 10 --retry 3 -o /dev/null "${HEALTHCHECK_URL}${1:-}" \
    || log "PERINGATAN: ping healthcheck gagal."
}

on_job_exit() {
  local code=$?
  if [ -n "$WORKDIR" ]; then
    rm -rf "$WORKDIR"
  fi
  if [ "$code" -ne 0 ]; then
    notify "GAGAL $JOB_NAME di $HOST ($TIMESTAMP), langkah: ${CURRENT_STEP:-persiapan}. Cek log di $LOG_DIR."
    ping_healthcheck "/fail"
  fi
  exit "$code"
}

acquire_lock() {
  command -v flock >/dev/null 2>&1 || return 0
  exec 9>"$LOCK_FILE"
  flock -n 9 || fail "Proses backup lain masih berjalan (lock $LOCK_FILE)."
}

require_commands() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || fail "Perintah '$cmd' tidak ditemukan. Jalankan: sudo $INSTALL_PATH setup"
  done
}

# ============================================================
# run: dump database + config -> archive terenkripsi -> remote
# ============================================================

dump_postgres() {
  local bin="pg_dumpall"
  if [ -n "$PG_BIN_DIR" ]; then
    bin="$PG_BIN_DIR/pg_dumpall"
  fi
  command -v "$bin" >/dev/null 2>&1 || fail "pg_dumpall tidak ditemukan ($bin). Isi PG_BIN_DIR di $CONF_FILE."
  step "Dump PostgreSQL (port $PG_PORT)"
  (cd / && runuser -u postgres -- "$bin" -p "$PG_PORT") > "$WORKDIR/postgres-all-databases.sql"
  [ -s "$WORKDIR/postgres-all-databases.sql" ] || fail "Hasil dump PostgreSQL kosong."
}

dump_mysql() {
  local args=(--all-databases --routines --events --triggers --single-transaction)
  require_commands mysqldump
  step "Dump MySQL/MariaDB"
  if [ -n "$MYSQL_DEFAULTS_FILE" ]; then
    mysqldump --defaults-extra-file="$MYSQL_DEFAULTS_FILE" "${args[@]}" > "$WORKDIR/mysql-all-databases.sql"
  else
    mysqldump "${args[@]}" > "$WORKDIR/mysql-all-databases.sql"
  fi
  [ -s "$WORKDIR/mysql-all-databases.sql" ] || fail "Hasil dump MySQL kosong."
}

dump_mongo() {
  local args=(--quiet --out "$WORKDIR/mongodb-dump")
  require_commands mongodump
  step "Dump MongoDB"
  if [ -n "$MONGO_USER" ]; then
    args+=(--username "$MONGO_USER" --authenticationDatabase "$MONGO_AUTH_DB")
  fi
  if [ -n "$MONGO_CONFIG_FILE" ]; then
    args+=(--config "$MONGO_CONFIG_FILE")
  fi
  mongodump "${args[@]}"
}

run_dumps() {
  if [ "$BACKUP_POSTGRES" = "yes" ]; then dump_postgres; fi
  if [ "$BACKUP_MYSQL" = "yes" ]; then dump_mysql; fi
  if [ "$BACKUP_MONGO" = "yes" ]; then dump_mongo; fi
  return 0
}

collect_compose_files() {
  local file
  find /opt /srv /home -maxdepth 4 \( -iname "docker-compose*.yml" -o -iname "compose.yml" -o -iname "compose.yaml" \) 2>/dev/null \
    | while read -r file; do
        mkdir -p "$WORKDIR/docker-compose-files$(dirname "$file")"
        cp "$file" "$WORKDIR/docker-compose-files$(dirname "$file")/"
      done
  return 0
}

# EXTRA_PATHS sengaja tidak di-quote: dipisah spasi dan glob (*) di-expand.
collect_extra_paths() {
  [ -n "$EXTRA_PATHS" ] || return 0
  mkdir -p "$WORKDIR/extra-files"
  local path
  # shellcheck disable=SC2086
  for path in $EXTRA_PATHS; do
    if [ ! -e "$path" ]; then
      log "PERINGATAN: $path tidak ditemukan, dilewati."
      continue
    fi
    cp -a --parents "$path" "$WORKDIR/extra-files/"
  done
}

collect_configs() {
  step "Mengumpulkan file config"
  if [ "$BACKUP_NGINX" = "yes" ] && [ -d /etc/nginx ]; then
    cp -a /etc/nginx "$WORKDIR/nginx-config"
  fi
  if [ -f "$TELEGRAM_CONF" ]; then
    cp -a "$TELEGRAM_CONF" "$WORKDIR/telegram.conf"
  fi
  collect_compose_files
  collect_extra_paths
  if command -v dpkg >/dev/null 2>&1; then
    dpkg -l > "$WORKDIR/installed-packages.txt"
  elif command -v rpm >/dev/null 2>&1; then
    rpm -qa > "$WORKDIR/installed-packages.txt"
  fi
}

build_archive() {
  step "Membuat archive terenkripsi (GPG AES-256)"
  mkdir -p "$LOCAL_DIR"
  ARCHIVE="$LOCAL_DIR/$ARCHIVE_PREFIX-$HOST-$TIMESTAMP.tar.gz.gpg"
  tar -czf - -C "$WORKDIR" . \
    | gpg --batch --yes --pinentry-mode loopback --passphrase-file "$PASSPHRASE_FILE" \
        --symmetric --cipher-algo AES256 --compress-algo none -o "$ARCHIVE"
}

# Buka lagi archive yang barusan dibuat untuk memastikan bisa didekripsi
# dan tar-nya utuh, sebelum dikirim dan sebelum backup lama dihapus.
verify_archive() {
  step "Verifikasi archive"
  gpg --batch --quiet --pinentry-mode loopback --passphrase-file "$PASSPHRASE_FILE" -d "$ARCHIVE" \
    | tar -tzf - > /dev/null
}

upload_archive() {
  local name dow dom
  name="$(basename "$ARCHIVE")"
  dow="${VIH_TODAY_DOW:-$(date +%u)}"
  dom="${VIH_TODAY_DOM:-$(date +%d)}"
  step "Upload ke $RCLONE_REMOTE/daily"
  rc copy "$ARCHIVE" "$RCLONE_REMOTE/daily/"
  if [ "$dow" = "7" ]; then
    step "Salinan mingguan"
    rc copyto "$RCLONE_REMOTE/daily/$name" "$RCLONE_REMOTE/weekly/$name"
  fi
  if [ "$dom" = "01" ]; then
    step "Salinan bulanan"
    rc copyto "$RCLONE_REMOTE/daily/$name" "$RCLONE_REMOTE/monthly/$name"
  fi
}

# Hanya menghapus file archive buatan script ini yang lebih tua dari batas,
# dan hanya dijalankan setelah upload hari ini berhasil.
prune_remote_dir() {
  local dir="$1" days="$2"
  if ! rc lsf "$RCLONE_REMOTE/$dir" > /dev/null 2>&1; then
    return 0
  fi
  rc delete --min-age "${days}d" --include "$ARCHIVE_PREFIX-*.tar.gz.gpg" "$RCLONE_REMOTE/$dir"
}

prune_remote() {
  step "Menghapus backup lama di remote"
  prune_remote_dir daily "$KEEP_DAILY_DAYS"
  prune_remote_dir weekly "$KEEP_WEEKLY_DAYS"
  prune_remote_dir monthly "$KEEP_MONTHLY_DAYS"
}

prune_local() {
  step "Menghapus backup lokal lama (simpan $LOCAL_KEEP terbaru)"
  find "$LOCAL_DIR" -maxdepth 1 -name "$ARCHIVE_PREFIX-*.tar.gz.gpg" -printf '%T@ %p\n' \
    | sort -rn | tail -n +"$((LOCAL_KEEP + 1))" | cut -d' ' -f2- \
    | while read -r old; do rm -f "$old"; done
}

cmd_run() {
  require_root run
  JOB_NAME="backup database"
  trap on_job_exit EXIT
  load_config
  acquire_lock
  require_commands rclone gpg tar runuser
  [ -s "$PASSPHRASE_FILE" ] || fail "File passphrase $PASSPHRASE_FILE tidak ada atau kosong."
  assert_private_file "$PASSPHRASE_FILE"
  WORKDIR="$(mktemp -d)"
  step "Backup dimulai di $HOST"
  run_dumps
  collect_configs
  build_archive
  verify_archive
  upload_archive
  prune_remote
  prune_local
  CURRENT_STEP=""
  log "Backup selesai: $(basename "$ARCHIVE") ($(du -h "$ARCHIVE" | cut -f1))"
  ping_healthcheck ""
  if [ "$NOTIFY_ON_SUCCESS" = "yes" ]; then
    notify "Backup $HOST berhasil: $(basename "$ARCHIVE") ($(du -h "$ARCHIVE" | cut -f1))."
  fi
}

# ============================================================
# assets: sinkron bucket MinIO -> remote
# ============================================================

# Remote MinIO didefinisikan lewat environment variable, jadi access key tidak
# pernah ditulis ke rclone.conf atau muncul di argumen proses.
export_minio_remote() {
  local prefix="RCLONE_CONFIG_${MINIO_REMOTE^^}"
  export "${prefix}_TYPE=s3"
  export "${prefix}_PROVIDER=Minio"
  export "${prefix}_ENV_AUTH=false"
  export "${prefix}_ENDPOINT=$MINIO_ENDPOINT"
  export "${prefix}_ACCESS_KEY_ID=$MINIO_ACCESS_KEY"
  export "${prefix}_SECRET_ACCESS_KEY=$MINIO_SECRET_KEY"
}

assets_encrypted() {
  [ "$ASSETS_ENCRYPT" = "yes" ]
}

# Folder asli di remote. Versi terenkripsi dipisah supaya tidak bercampur dengan
# salinan lama yang belum terenkripsi.
assets_base() {
  if assets_encrypted; then
    echo "${ASSETS_REMOTE:-$RCLONE_REMOTE/assets-enc}"
  else
    echo "${ASSETS_REMOTE:-$RCLONE_REMOTE/assets}"
  fi
}

assets_destination() {
  if assets_encrypted; then
    echo "$CRYPT_REMOTE:"
  else
    assets_base
  fi
}

# usage: remote_join REMOTE PATH  ("x:" + "a" -> "x:a", "x:dir" + "a" -> "x:dir/a")
remote_join() {
  case "$1" in
    *:) echo "$1$2" ;;
    *) echo "$1/$2" ;;
  esac
}

# Remote crypt juga lewat environment variable: passphrase tidak pernah ditulis ke
# rclone.conf. Isi dan nama file di remote terenkripsi; untuk membukanya cukup
# passphrase yang sama (lihat README, "Restore aset MinIO terenkripsi").
export_crypt_remote() {
  local prefix="RCLONE_CONFIG_${CRYPT_REMOTE^^}" obscured
  [ -s "$PASSPHRASE_FILE" ] || fail "File passphrase $PASSPHRASE_FILE tidak ada atau kosong."
  assert_private_file "$PASSPHRASE_FILE"
  obscured="$(rclone obscure - < "$PASSPHRASE_FILE")"
  export "${prefix}_TYPE=crypt"
  export "${prefix}_REMOTE=$(assets_base)"
  export "${prefix}_PASSWORD=$obscured"
}

# Umur dihitung dari nama folder deleted/<tanggal-sinkron>/, bukan dari tanggal file:
# file lama yang baru dihapus hari ini tetap disimpan KEEP_DELETED_DAYS hari penuh.
prune_deleted_assets() {
  local dest="$1" cutoff dir
  [ "$KEEP_DELETED_DAYS" -gt 0 ] || return 0
  cutoff="$(date -d "${VIH_NOW:-now} -${KEEP_DELETED_DAYS} days" +%Y%m%d-%H%M%S)"
  step "Menghapus berkas di deleted/ yang lebih tua dari $KEEP_DELETED_DAYS hari"
  local dirs
  # Folder deleted/ belum ada sampai ada berkas yang pertama kali dihapus/diganti.
  dirs="$(rc lsf --dirs-only "$(remote_join "$dest" deleted)" 2>/dev/null)" || return 0
  for dir in $dirs; do
    dir="${dir%/}"
    [[ "$dir" =~ ^[0-9]{8}-[0-9]{6}$ ]] || continue
    if [[ "$dir" < "$cutoff" ]]; then
      rc purge "$(remote_join "$dest" "deleted/$dir")"
    fi
  done
}

# sync + --backup-dir: file yang dihapus/diubah di MinIO tidak hilang dari
# backup, tetapi dipindah ke folder deleted/<tanggal> (lihat KEEP_DELETED_DAYS).
cmd_assets() {
  require_root assets
  load_config
  if [ "$ASSETS_ENABLED" != "yes" ]; then
    log "Backup aset MinIO tidak aktif (ASSETS_ENABLED=no)."
    return 0
  fi
  JOB_NAME="sinkron aset MinIO"
  trap on_job_exit EXIT
  acquire_lock
  require_commands rclone
  [ -n "$MINIO_BUCKETS" ] || fail "MINIO_BUCKETS kosong di $CONF_FILE."
  export_minio_remote
  if assets_encrypted; then export_crypt_remote; fi
  local dest bucket
  dest="$(assets_destination)"
  for bucket in $MINIO_BUCKETS; do
    step "Sinkron bucket $bucket ke $(assets_base)/current/$bucket$(assets_encrypted && echo ' (terenkripsi)')"
    rc sync "$MINIO_REMOTE:$bucket" "$(remote_join "$dest" "current/$bucket")" \
      --backup-dir "$(remote_join "$dest" "deleted/$TIMESTAMP/$bucket")"
  done
  prune_deleted_assets "$dest"
  CURRENT_STEP=""
  log "Sinkron aset selesai."
  if [ "$NOTIFY_ON_SUCCESS" = "yes" ]; then
    notify "Sinkron aset MinIO $HOST berhasil ($MINIO_BUCKETS)."
  fi
}

# ============================================================
# status
# ============================================================

cmd_status() {
  require_root status
  load_config
  local dir
  if [ -f "$CRON_FILE" ]; then
    echo "== Jadwal otomatis: aktif ($CRON_FILE)"
  else
    echo "== Jadwal otomatis: NONAKTIF (nyalakan lagi: sudo $INSTALL_PATH enable)"
  fi
  for dir in daily weekly monthly; do
    echo "== $RCLONE_REMOTE/$dir (3 terbaru)"
    rc lsl "$RCLONE_REMOTE/$dir" 2>/dev/null | sort -k2,3 | tail -n 3 || echo "   (belum ada)"
  done
  if [ "$ASSETS_ENABLED" = "yes" ]; then
    if assets_encrypted; then export_crypt_remote; fi
    echo "== Aset: $(assets_base)/current$(assets_encrypted && echo ' (terenkripsi)')"
    rc size "$(remote_join "$(assets_destination)" current)" 2>/dev/null || echo "   (belum ada)"
  fi
  echo "== Log terakhir"
  tail -n 5 "$LOG_DIR/gdrive-backup.log" 2>/dev/null || echo "   (belum ada log)"
}

# ============================================================
# disable / enable: hentikan atau nyalakan lagi jadwal otomatis
# ============================================================

# Hanya jadwal cron yang dihapus. Config, passphrase, remote rclone, dan
# backup di remote tetap ada, jadi "enable" tidak perlu wizard ulang.
cmd_disable() {
  require_root disable
  if [ ! -f "$CRON_FILE" ]; then
    log "Jadwal otomatis sudah nonaktif."
    return 0
  fi
  rm -f "$CRON_FILE"
  log "Jadwal otomatis dihentikan. Backup manual tetap bisa: sudo $INSTALL_PATH run"
  log "Backup lama di remote tidak dihapus otomatis selama nonaktif."
  log "Nyalakan lagi: sudo $INSTALL_PATH enable"
}

cmd_enable() {
  require_root enable
  load_config
  write_cron
  log "Jadwal otomatis aktif: backup harian jam $DAILY_TIME waktu server ($(date +%Z))."
}

# ============================================================
# setup: wizard interaktif
# ============================================================

ask() {
  local -n ask_target="$1"
  local prompt="$2" default="${3:-}" answer
  read -rp "$prompt${default:+ [$default]}: " answer
  ask_target="${answer:-$default}"
}

ask_secret() {
  local -n secret_target="$1"
  read -rsp "$2: " secret_target
  echo
}

ask_yn() {
  local prompt="$1" default="$2" hint="y/N" answer
  if [ "$default" = "y" ]; then hint="Y/n"; fi
  read -rp "$prompt [$hint]: " answer
  answer="${answer:-$default}"
  [[ "$answer" =~ ^[Yy]$ ]]
}

yn_default() {
  if [ "$1" = "yes" ]; then echo y; else echo n; fi
}

pkg_install() {
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" > /dev/null
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y "$@" > /dev/null
  else
    fail "Package manager tidak dikenal. Install manual: $*"
  fi
}

install_dependencies() {
  log "Memastikan gpg, curl, tar, unzip, flock tersedia..."
  local gpg_pkg="gnupg2" missing=() cmd
  command -v apt-get >/dev/null 2>&1 && gpg_pkg="gnupg"
  command -v gpg >/dev/null 2>&1 || missing+=("$gpg_pkg")
  for cmd in curl tar unzip; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  command -v flock >/dev/null 2>&1 || missing+=("util-linux")
  if [ ${#missing[@]} -eq 0 ]; then
    log "Semua sudah tersedia, tidak perlu install paket."
    return 0
  fi
  log "Menginstall: ${missing[*]}"
  pkg_install "${missing[@]}"
}

install_rclone() {
  if command -v rclone >/dev/null 2>&1; then
    log "rclone sudah terpasang: $(rclone version | head -n 1)"
    return 0
  fi
  log "Menginstall rclone..."
  pkg_install rclone 2>/dev/null || true
  if ! command -v rclone >/dev/null 2>&1; then
    local installer
    installer="$(mktemp)"
    curl -fsSL https://rclone.org/install.sh -o "$installer"
    bash "$installer"
    rm -f "$installer"
  fi
  command -v rclone >/dev/null 2>&1 || fail "rclone gagal diinstall."
}

ensure_cron() {
  local pkg="cronie" service="crond"
  if command -v apt-get >/dev/null 2>&1; then
    pkg="cron"
    service="cron"
  fi
  if ! command -v crontab >/dev/null 2>&1; then
    pkg_install "$pkg"
  fi
  systemctl enable --now "$service" > /dev/null 2>&1 \
    || log "PERINGATAN: service $service gagal diaktifkan, cek manual."
}

install_self() {
  mkdir -p "$BASE_DIR/scripts" "$LOG_DIR"
  local source_path target_path
  source_path="$(readlink -f "$0")"
  target_path="$(readlink -f "$INSTALL_PATH" 2>/dev/null || echo "$INSTALL_PATH")"
  if [ "$source_path" != "$target_path" ]; then
    install -m 700 "$source_path" "$INSTALL_PATH"
    log "Script dipasang ke $INSTALL_PATH"
  fi
}

print_rclone_guide() {
  cat <<'GUIDE'

  Wizard rclone akan dibuka. Isi seperti ini:
    1. n (New remote), name: gdrive
    2. Storage: pilih "drive" (Google Drive)
    3. client_id dan client_secret: kosongkan (Enter)
    4. scope: pilih "drive.file" (rclone hanya bisa melihat file buatannya sendiri)
    5. service_account_file: kosongkan, Edit advanced config: n
    6. Use web browser to automatically authenticate?: n (server tidak punya browser)
    7. rclone menampilkan perintah  rclone authorize "drive" "..."
       Jalankan perintah itu di laptop yang sudah terinstall rclone, login akun
       Google tujuan backup, lalu tempel token hasilnya ke sini.
    8. Configure this as a Shared Drive?: n, lalu y (Keep this remote), lalu q (Quit)

GUIDE
}

setup_remote() {
  echo
  echo "== Langkah 1/6: Hubungkan Google Drive =="
  local remotes name folder
  remotes="$(rclone listremotes 2>/dev/null || true)"
  if [ -z "$remotes" ] || ask_yn "Buat remote rclone baru?" n; then
    print_rclone_guide
    rclone config
    remotes="$(rclone listremotes 2>/dev/null || true)"
  fi
  echo "Remote yang tersedia:"
  echo "${remotes:-  (tidak ada)}" | sed 's/^/  /'
  name="${RCLONE_REMOTE%%:*}"
  folder="${RCLONE_REMOTE#*:}"
  ask name "Nama remote yang dipakai" "${name:-gdrive}"
  ask folder "Folder tujuan backup" "${folder:-vps-backups/$HOST}"
  name="${name%:}"
  rc lsd "$name:" > /dev/null || fail "Remote '$name:' tidak bisa diakses. Cek dengan: rclone config"
  rc mkdir "$name:$folder"
  RCLONE_REMOTE="$name:$folder"
  log "Tujuan backup: $RCLONE_REMOTE"
}

setup_passphrase() {
  echo
  echo "== Langkah 2/6: Passphrase enkripsi =="
  if [ -s "$PASSPHRASE_FILE" ]; then
    log "Passphrase lama tetap dipakai ($PASSPHRASE_FILE)."
    return 0
  fi
  local pass="" confirm="" generated="no"
  if ask_yn "Buat passphrase acak otomatis?" y; then
    pass="$(head -c 32 /dev/urandom | base64 | tr -d '\n')"
    generated="yes"
  else
    while [ -z "$pass" ] || [ "$pass" != "$confirm" ]; do
      ask_secret pass "Passphrase"
      ask_secret confirm "Ulangi passphrase"
      if [ -z "$pass" ] || [ "$pass" != "$confirm" ]; then echo "Kosong atau tidak sama, ulangi."; fi
    done
  fi
  mkdir -p "$(dirname "$PASSPHRASE_FILE")"
  printf '%s' "$pass" > "$PASSPHRASE_FILE"
  chmod 600 "$PASSPHRASE_FILE"
  if [ "$generated" = "yes" ]; then
    echo
    echo "  PASSPHRASE BACKUP: $pass"
  fi
  echo "  SIMPAN passphrase ini di password manager SEKARANG. Kalau server ini rusak,"
  echo "  file $PASSPHRASE_FILE ikut hilang dan backup di Google Drive TIDAK BISA dibuka."
  read -rp "  Tekan Enter setelah passphrase disimpan..." _
}

detect_pg_bin_dir() {
  local dir
  dir="$(find /usr -maxdepth 2 -type d -path '/usr/pgsql-*/bin' 2>/dev/null | sort -V | tail -n 1)"
  echo "$dir"
}

setup_postgres_choice() {
  local detected_dir
  detected_dir="$(detect_pg_bin_dir)"
  if ! command -v pg_dumpall >/dev/null 2>&1 && [ -z "$detected_dir" ]; then
    BACKUP_POSTGRES="no"
    return 0
  fi
  if ! ask_yn "PostgreSQL terdeteksi. Ikut di-backup?" y; then
    BACKUP_POSTGRES="no"
    return 0
  fi
  BACKUP_POSTGRES="yes"
  PG_BIN_DIR="${PG_BIN_DIR:-$detected_dir}"
  ask PG_PORT "Port PostgreSQL di server ini (bukan port tunnel)" "$PG_PORT"
  [[ "$PG_PORT" =~ ^[0-9]+$ ]] || fail "Port PostgreSQL harus angka."
  if [ -n "$PG_BIN_DIR" ]; then
    log "Memakai pg_dumpall dari $PG_BIN_DIR (versinya harus >= versi server PostgreSQL)."
  fi
}

setup_mysql_choice() {
  if ! command -v mysqldump >/dev/null 2>&1; then
    BACKUP_MYSQL="no"
    return 0
  fi
  if ! ask_yn "MySQL/MariaDB terdeteksi. Ikut di-backup?" y; then
    BACKUP_MYSQL="no"
    return 0
  fi
  BACKUP_MYSQL="yes"
  if mysql -e 'SELECT 1' > /dev/null 2>&1; then
    MYSQL_DEFAULTS_FILE=""
    log "root bisa login MySQL tanpa password (unix socket)."
    return 0
  fi
  local password
  ask_secret password "Password MySQL root"
  MYSQL_DEFAULTS_FILE="$BASE_DIR/mysql-backup.cnf"
  printf '[client]\nuser=root\npassword="%s"\n' "$password" > "$MYSQL_DEFAULTS_FILE"
  chmod 600 "$MYSQL_DEFAULTS_FILE"
}

setup_mongo_choice() {
  if ! command -v mongodump >/dev/null 2>&1; then
    BACKUP_MONGO="no"
    return 0
  fi
  if ! ask_yn "MongoDB terdeteksi. Ikut di-backup?" y; then
    BACKUP_MONGO="no"
    return 0
  fi
  BACKUP_MONGO="yes"
  ask MONGO_USER "User admin MongoDB (kosongkan jika tanpa auth)" "$MONGO_USER"
  if [ -z "$MONGO_USER" ]; then
    MONGO_CONFIG_FILE=""
    return 0
  fi
  local password
  ask_secret password "Password MongoDB untuk $MONGO_USER"
  MONGO_CONFIG_FILE="$BASE_DIR/mongodump.yaml"
  printf "password: '%s'\n" "${password//\'/\'\'}" > "$MONGO_CONFIG_FILE"
  chmod 600 "$MONGO_CONFIG_FILE"
}

setup_databases() {
  echo
  echo "== Langkah 3/6: Database & file =="
  setup_postgres_choice
  setup_mysql_choice
  setup_mongo_choice
  echo "File tambahan yang ikut di-backup, pisahkan dengan spasi, boleh pakai *."
  echo "Contoh: /home/deploy/www/*/.env /home/deploy/www/*/ecosystem.config.js"
  ask EXTRA_PATHS "File tambahan (Enter untuk lewati)" "$EXTRA_PATHS"
}

setup_assets() {
  echo
  echo "== Langkah 4/6: Aset MinIO =="
  if ! ask_yn "Sinkron bucket MinIO ke Google Drive?" "$(yn_default "$ASSETS_ENABLED")"; then
    ASSETS_ENABLED="no"
    return 0
  fi
  ASSETS_ENABLED="yes"
  local secret schedule
  ask MINIO_ENDPOINT "Endpoint MinIO" "${MINIO_ENDPOINT:-http://127.0.0.1:9000}"
  ask MINIO_ACCESS_KEY "Access key MinIO" "$MINIO_ACCESS_KEY"
  ask_secret secret "Secret key MinIO${MINIO_SECRET_KEY:+ (Enter = pakai yang lama)}"
  MINIO_SECRET_KEY="${secret:-$MINIO_SECRET_KEY}"
  ask MINIO_BUCKETS "Nama bucket (pisahkan spasi)" "$MINIO_BUCKETS"
  ask schedule "Jadwal sinkron: daily, weekly (Minggu), atau monthly" "$ASSETS_SCHEDULE"
  case "$schedule" in
    daily|weekly|monthly) ASSETS_SCHEDULE="$schedule" ;;
    *) fail "Jadwal harus daily, weekly, atau monthly." ;;
  esac
  if [ "$ASSETS_SCHEDULE" = "monthly" ]; then
    ask ASSETS_DAY "Tanggal sinkron tiap bulan (1-28)" "$ASSETS_DAY"
  fi
  local encrypt_default="y"
  if [ "$ASSETS_ENCRYPT" = "no" ]; then encrypt_default="n"; fi
  if ask_yn "Enkripsi berkas MinIO dengan passphrase backup (disarankan)?" "$encrypt_default"; then
    ASSETS_ENCRYPT="yes"
  else
    ASSETS_ENCRYPT="no"
    log "PERINGATAN: berkas MinIO tersimpan TANPA enkripsi di $(assets_base)."
  fi
  ask KEEP_DELETED_DAYS "Simpan berkas yang dihapus/diganti di MinIO berapa hari (0 = selamanya)" "$KEEP_DELETED_DAYS"
  [[ "$KEEP_DELETED_DAYS" =~ ^[0-9]+$ ]] || fail "Jumlah hari harus angka."
  export_minio_remote
  rc lsd "$MINIO_REMOTE:" > /dev/null || fail "Tidak bisa terhubung ke MinIO $MINIO_ENDPOINT dengan access key tersebut."
  log "Koneksi MinIO OK."
}

setup_telegram() {
  if [ -f "$TELEGRAM_CONF" ]; then
    log "Notifikasi gagal dikirim lewat Telegram ($TELEGRAM_CONF)."
    return 0
  fi
  if ! ask_yn "Telegram belum dikonfigurasi. Atur sekarang untuk notifikasi backup gagal?" y; then
    log "PERINGATAN: tanpa notifikasi, backup yang gagal tidak akan ketahuan."
    return 0
  fi
  local token chat_id
  ask token "Telegram bot token" ""
  ask chat_id "Telegram chat ID" ""
  printf 'TELEGRAM_BOT_TOKEN=%s\nTELEGRAM_CHAT_ID=%s\n' "$token" "$chat_id" > "$TELEGRAM_CONF"
  chmod 600 "$TELEGRAM_CONF"
}

setup_notifications() {
  echo
  echo "== Langkah 5/6: Notifikasi =="
  setup_telegram
  echo "Opsional: URL ping healthchecks.io. Kalau cron berhenti jalan (misalnya setelah"
  echo "pindah server), healthchecks.io yang memberi tahu karena ping tidak datang."
  ask HEALTHCHECK_URL "URL healthcheck (Enter untuk lewati)" "$HEALTHCHECK_URL"
  if ask_yn "Kirim notifikasi juga saat backup berhasil?" "$(yn_default "$NOTIFY_ON_SUCCESS")"; then
    NOTIFY_ON_SUCCESS="yes"
  else
    NOTIFY_ON_SUCCESS="no"
  fi
}

setup_schedule() {
  echo
  echo "== Langkah 6/6: Jadwal =="
  echo "Zona waktu server: $(timedatectl show -p Timezone --value 2>/dev/null || date +%Z) (UTC$(date +%z)), jam server sekarang $(date +%H:%M)."
  echo "Cron memakai jam server. Pilih jam sepi pengguna menurut zona itu; sinkron MinIO berjalan 1 jam setelahnya."
  ask DAILY_TIME "Jam backup harian (HH:MM, zona waktu server)" "$DAILY_TIME"
  [[ "$DAILY_TIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || fail "Format jam harus HH:MM, contoh 02:30."
}

write_config() {
  local tmp key
  tmp="$(mktemp "$BASE_DIR/.gdrive-backup.conf.XXXXXX")"
  {
    echo "# vps-init-helper — gdrive-backup.conf ($(date '+%Y-%m-%d %H:%M:%S'))"
    echo "# Ubah lewat: sudo $INSTALL_PATH setup  (atau edit manual, tetap chmod 600)"
    for key in "${CONFIG_KEYS[@]}"; do
      printf '%s=%q\n' "$key" "${!key}"
    done
  } > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$CONF_FILE"
}

write_cron() {
  local hour minute assets_hour assets_when
  hour=$((10#${DAILY_TIME%%:*}))
  minute=$((10#${DAILY_TIME##*:}))
  assets_hour=$(( (hour + 1) % 24 ))
  assets_when="$minute $assets_hour $ASSETS_DAY * *"
  if [ "$ASSETS_SCHEDULE" = "weekly" ]; then
    assets_when="$minute $assets_hour * * 0"
  elif [ "$ASSETS_SCHEDULE" = "daily" ]; then
    assets_when="$minute $assets_hour * * *"
  fi
  {
    echo "# vps-init-helper — auto backup ke Google Drive. Ubah lewat: sudo $INSTALL_PATH setup"
    echo "SHELL=/bin/bash"
    echo "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    echo "$minute $hour * * * root $INSTALL_PATH run >> $LOG_DIR/gdrive-backup.log 2>&1"
    if [ "$ASSETS_ENABLED" = "yes" ]; then
      echo "$assets_when root $INSTALL_PATH assets >> $LOG_DIR/gdrive-assets.log 2>&1"
    fi
  } > "$CRON_FILE"
  chmod 644 "$CRON_FILE"
}

write_logrotate() {
  cat > "$LOGROTATE_FILE" <<EOF
$LOG_DIR/gdrive-backup.log $LOG_DIR/gdrive-assets.log {
  monthly
  rotate 6
  compress
  missingok
  notifempty
}
EOF
  chmod 644 "$LOGROTATE_FILE"
}

print_setup_summary() {
  echo
  echo "== Ringkasan =="
  echo "  Tujuan       : $RCLONE_REMOTE  (daily/ weekly/ monthly/)"
  echo "  Simpan       : harian $KEEP_DAILY_DAYS hari, mingguan $KEEP_WEEKLY_DAYS hari, bulanan $KEEP_MONTHLY_DAYS hari"
  echo "  Database     : PostgreSQL=$BACKUP_POSTGRES MySQL=$BACKUP_MYSQL MongoDB=$BACKUP_MONGO"
  echo "  File tambahan: ${EXTRA_PATHS:-(tidak ada)}"
  echo "  Aset MinIO   : $ASSETS_ENABLED${MINIO_BUCKETS:+ ($MINIO_BUCKETS, $ASSETS_SCHEDULE$(assets_encrypted && echo ', terenkripsi'), berkas terhapus disimpan ${KEEP_DELETED_DAYS} hari)}"
  echo "  Jadwal       : setiap hari jam $DAILY_TIME waktu server, $(date +%Z) (cron: $CRON_FILE)"
  echo "  Config       : $CONF_FILE"
  echo "  Log          : $LOG_DIR/gdrive-backup.log"
}

cmd_setup() {
  require_root setup
  install_self
  if [ -f "$CONF_FILE" ]; then
    assert_private_file "$CONF_FILE"
    # shellcheck disable=SC1090
    . "$CONF_FILE"
    log "Config lama ditemukan, nilainya dipakai sebagai default."
  fi
  install_dependencies
  install_rclone
  ensure_cron
  setup_remote
  setup_passphrase
  setup_databases
  setup_assets
  setup_notifications
  setup_schedule
  write_config
  write_cron
  write_logrotate
  print_setup_summary
  if ask_yn "Jalankan backup pertama sekarang untuk uji coba?" y; then
    if "$INSTALL_PATH" run 2>&1 | tee -a "$LOG_DIR/gdrive-backup.log"; then
      log "Uji coba berhasil. Cek folder $RCLONE_REMOTE/daily di Google Drive."
    else
      log "Uji coba GAGAL. Perbaiki sesuai pesan di atas, lalu jalankan: sudo $INSTALL_PATH run"
    fi
  fi
}

usage() {
  sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'
}

main() {
  # Folder aktif pemanggil bisa sudah terhapus; tar dan runuser butuh cwd yang valid.
  cd / || fail "Tidak bisa pindah ke /."
  case "${1:-}" in
    setup)  cmd_setup ;;
    run)    cmd_run ;;
    assets) cmd_assets ;;
    status) cmd_status ;;
    disable) cmd_disable ;;
    enable)  cmd_enable ;;
    *)      usage; exit 1 ;;
  esac
}

main "$@"
