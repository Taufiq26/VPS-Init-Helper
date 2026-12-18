#!/usr/bin/env bash
#
# vps-init-helper — setup-rocky8.sh
#
# Single-file bootstrap for a fresh Rocky Linux 8 (RHEL-family) VPS.
# Sama scope-nya dengan setup.sh (Debian/Ubuntu), diadaptasi untuk dnf,
# firewalld, dan SELinux: nginx, MySQL/PostgreSQL/MongoDB (interaktif),
# Docker, nvm + Node.js LTS + PM2, htop + misc tools, firewalld, fail2ban,
# user sudo baru.
#
# Script ini biasanya dijalankan otomatis oleh setup.sh (yang mendeteksi OS
# lalu delegasi ke sini kalau OS-nya Rocky Linux). Bisa juga dijalankan
# langsung di Rocky 8: sudo bash setup-rocky8.sh
#
# Safe to re-run (idempotent) — sama seperti setup.sh.
#
set -euo pipefail

# ============================================================
# Globals
# ============================================================

OUTPUT_DIR="/root/vps-init-helper"
STATE_DIR="$OUTPUT_DIR/state"
SCRIPTS_DIR="$OUTPUT_DIR/scripts"
REPORT_FILE="$OUTPUT_DIR/install-report.md"
SECURITY_FILE="$OUTPUT_DIR/security.md"
MIGRATION_FILE="$OUTPUT_DIR/migration.md"
NVM_VERSION="v0.40.1"

# Port bisa diganti lewat environment, mis. kalau port standar dipakai tunnel
# ke server DB lain: PG_PORT=5433 REDIS_PORT=6380 bash setup-rocky8.sh ...
PG_PORT="${PG_PORT:-5432}"
REDIS_PORT="${REDIS_PORT:-6379}"
MINIO_PORT="${MINIO_PORT:-9000}"
MINIO_CONSOLE_PORT="${MINIO_CONSOLE_PORT:-9001}"

# dl.min.io membalas 410 Gone (MinIO Community Edition diarsipkan), jadi dipakai
# binary fork komunitas pgsty/silo (dulu pgsty/minio). Versi + checksum dipin.
MINIO_FORK_TAG="RELEASE.2026-12-07T07-00-00Z"
MINIO_FORK_VERSION="20261207070000.0.0"
MINIO_FORK_SHA256_AMD64="8667a204e198a8f5fa08d1a006dd5016ae7a44e48307c50eb4dcb56153e5e9ed"
MINIO_FORK_SHA256_ARM64="106732f4e7b746cbb44ed7f28218e36b7dc25b3c80cf1062a9a66b557163b9da"

INSTALLED_ITEMS=()
SELECTED_DBS=()
NEW_USER=""
SSH_PORT="22"
OS_ID=""
OS_VERSION_ID=""
CLIENT_NAME=""
MYSQL_UNIT=""
TELEGRAM_ENABLED="no"
TELEGRAM_BOT_TOKEN=""
TELEGRAM_CHAT_ID=""
CF_IP_LOCK="no"
MONIT_INSTALLED="no"
LOGWATCH_INSTALLED="no"
AIDE_INSTALLED="no"
LYNIS_SCORE="N/A"
GDRIVE_BACKUP_ENABLED="no"
SETUP_MODE=""
SELECTED_MODULES=()

COLOR_RESET='\033[0m'
COLOR_INFO='\033[0;32m'
COLOR_WARN='\033[0;33m'
COLOR_ERROR='\033[0;31m'
COLOR_STEP='\033[1;36m'

# ============================================================
# Logging
# ============================================================

log_info()  { echo -e "${COLOR_INFO}[INFO]${COLOR_RESET} $*"; }
log_warn()  { echo -e "${COLOR_WARN}[WARN]${COLOR_RESET} $*"; }
log_error() { echo -e "${COLOR_ERROR}[ERROR]${COLOR_RESET} $*" >&2; }
log_step()  { echo -e "\n${COLOR_STEP}==> $*${COLOR_RESET}"; }

trap 'log_error "Setup gagal di baris $LINENO. Cek pesan error di atas, lalu jalankan ulang setup-rocky8.sh (aman diulang)."' ERR

# ============================================================
# Core helpers
# ============================================================

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    log_error "Script ini harus dijalankan sebagai root. Coba: sudo bash setup-rocky8.sh"
    exit 1
  fi
}

guard_os_family() {
  if [ ! -f /etc/os-release ]; then
    log_warn "Tidak bisa mendeteksi OS (/etc/os-release tidak ditemukan). Melanjutkan asumsi Rocky/RHEL-family."
    return 0
  fi
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="$ID"
  OS_VERSION_ID="${VERSION_ID:-}"

  case "$OS_ID" in
    rocky)
      if [[ "$OS_VERSION_ID" != 8.* ]]; then
        log_warn "Script ini dites di Rocky Linux 8. Terdeteksi Rocky $OS_VERSION_ID — melanjutkan dengan risiko sendiri."
      else
        log_info "Terdeteksi Rocky Linux $OS_VERSION_ID."
      fi
      ;;
    almalinux|rhel|centos)
      log_warn "Terdeteksi ${PRETTY_NAME:-$OS_ID}. Script ini ditulis untuk Rocky Linux 8, kemungkinan besar tetap jalan di RHEL-family lain (pakai dnf/firewalld yang sama) tapi belum dites khusus."
      ;;
    *)
      log_warn "OS terdeteksi ($OS_ID) bukan Rocky/RHEL-family — script ini pakai dnf/firewalld dan kemungkinan besar akan gagal. Melanjutkan karena dijalankan langsung."
      ;;
  esac
}

print_banner() {
  echo -e "${COLOR_STEP}"
  echo "============================================================"
  echo " vps-init-helper — VPS kosong menuju production ready (Rocky Linux 8)"
  echo "============================================================"
  echo -e "${COLOR_RESET}"
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

is_done() { [ -f "$STATE_DIR/$1.done" ]; }
mark_done() { mkdir -p "$STATE_DIR"; touch "$STATE_DIR/$1.done"; }

dnf_install_if_missing() {
  local pkgs=("$@")
  local to_install=()
  local p
  for p in "${pkgs[@]}"; do
    rpm -q "$p" >/dev/null 2>&1 || to_install+=("$p")
  done
  if [ ${#to_install[@]} -gt 0 ]; then
    dnf install -y "${to_install[@]}"
  fi
}

# usage: require_free_port PORT NAMA_ENV LABEL
require_free_port() {
  local port="$1" env_name="$2" label="$3"
  if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1024 ] || [ "$port" -gt 65535 ]; then
    log_warn "$env_name='$port' tidak valid (harus 1024-65535)."
    return 1
  fi
  if [ -n "$(ss -Hltn "sport = :$port")" ]; then
    log_warn "Port $port sudah dipakai proses lain. Pilih port lain untuk $label, mis. $env_name=$((port + 1))."
    return 1
  fi
}

# SELinux hanya mengizinkan service listen di port berlabel tipe tertentu.
# usage: allow_selinux_port TIPE PORT
allow_selinux_port() {
  local type="$1" port="$2"
  command_exists selinuxenabled && selinuxenabled || return 0
  dnf_install_if_missing policycoreutils-python-utils
  semanage port -a -t "$type" -p tcp "$port" 2>/dev/null \
    || semanage port -m -t "$type" -p tcp "$port"
}

detect_ssh_port() {
  local port
  port=$(grep -E "^[[:space:]]*Port[[:space:]]+" /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}' | tail -n1)
  echo "${port:-22}"
}

prompt_password_confirmed() {
  # usage: prompt_password_confirmed VARNAME "Prompt text"
  local -n _outvar="$1"
  local prompt_text="$2"
  local pw1 pw2
  while true; do
    read -rsp "$prompt_text: " pw1; echo
    read -rsp "Ulangi password: " pw2; echo
    if [ "$pw1" != "$pw2" ]; then
      log_warn "Password tidak sama, coba lagi."
      continue
    fi
    if [ -z "$pw1" ]; then
      log_warn "Password tidak boleh kosong."
      continue
    fi
    break
  done
  _outvar="$pw1"
}

# ============================================================
# Steps
# ============================================================

ask_client_info() {
  log_step "Info client/project (untuk laporan)"
  read -rp "Nama client atau project (untuk judul laporan, kosongkan untuk skip): " CLIENT_NAME
}

configure_hostname_timezone() {
  log_step "Hostname & Timezone"
  local new_hostname tz
  read -rp "Set hostname baru? (kosongkan untuk skip, sekarang: $(hostname)): " new_hostname
  if [ -n "$new_hostname" ]; then
    hostnamectl set-hostname "$new_hostname"
    log_info "Hostname diubah ke $new_hostname"
  fi

  read -rp "Set timezone (contoh: Asia/Jakarta, kosongkan untuk skip, sekarang: $(timedatectl show -p Timezone --value)): " tz
  if [ -n "$tz" ]; then
    if timedatectl set-timezone "$tz" 2>/dev/null; then
      log_info "Timezone diubah ke $tz"
    else
      log_warn "Timezone '$tz' tidak valid, dilewati."
    fi
  fi
}

system_update() {
  log_step "Update sistem & install paket dasar"
  dnf_install_if_missing epel-release
  dnf_install_if_missing dnf-plugins-core
  dnf update -y
  dnf_install_if_missing curl wget git unzip gnupg2 ca-certificates policycoreutils-python-utils
  INSTALLED_ITEMS+=("System update + paket dasar (curl, wget, git, unzip, gnupg2, dll) + repo EPEL")
}

setup_swap() {
  log_step "Cek & setup swap"
  if swapon --show | grep -q .; then
    log_info "Swap sudah aktif, dilewati."
    return 0
  fi
  local total_mem_mb
  total_mem_mb=$(free -m | awk '/^Mem:/{print $2}')
  if [ "$total_mem_mb" -ge 2048 ]; then
    log_info "RAM cukup besar (${total_mem_mb}MB), swap tidak diperlukan."
    return 0
  fi
  log_info "RAM rendah (${total_mem_mb}MB), membuat swapfile 2G..."
  fallocate -l 2G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  if ! grep -q '^/swapfile' /etc/fstab; then
    echo '/swapfile none swap sw 0 0' >> /etc/fstab
  fi
  INSTALLED_ITEMS+=("Swapfile 2G (/swapfile)")
}

create_new_user() {
  log_step "Buat user baru (pengganti akses root, opsional)"

  if is_done "user_created"; then
    NEW_USER=$(cat "$STATE_DIR/user_created.done")
    if [ -n "$NEW_USER" ]; then
      log_info "User '$NEW_USER' sudah pernah dibuat sebelumnya, lewati."
      INSTALLED_ITEMS+=("User sudo: $NEW_USER (sudah ada sebelumnya)")
    else
      log_info "Sebelumnya kamu memilih skip pembuatan user baru, tetap dilewati."
      INSTALLED_ITEMS+=("User sudo baru: (tidak dibuat, di-skip)")
    fi
    return 0
  fi

  local username
  echo "Kosongkan untuk skip (tidak buat user baru) — pastikan kamu sudah punya akses non-root+sudo lain ke server ini kalau begitu."
  while true; do
    read -rp "Masukkan username baru (non-root, akan diberi akses sudo/wheel, kosongkan untuk skip): " username
    if [ -z "$username" ]; then
      log_warn "Melewati pembuatan user baru. Node.js/PM2 juga akan dilewati (nvm butuh user non-root)."
      mkdir -p "$STATE_DIR"
      : > "$STATE_DIR/user_created.done"
      NEW_USER=""
      INSTALLED_ITEMS+=("User sudo baru: (tidak dibuat, di-skip)")
      return 0
    fi
    if [[ "$username" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
      break
    fi
    log_warn "Username tidak valid. Gunakan huruf kecil, angka, underscore, dash (atau kosongkan untuk skip)."
  done

  if id "$username" >/dev/null 2>&1; then
    log_info "User '$username' sudah ada di sistem, hanya memastikan grup wheel & SSH key."
  else
    useradd -m -c "" "$username"
  fi
  usermod -aG wheel "$username"

  if ! grep -qE '^\s*%wheel\s+ALL=\(ALL(:ALL)?\)\s+ALL' /etc/sudoers /etc/sudoers.d/* 2>/dev/null; then
    echo '%wheel ALL=(ALL) ALL' > /etc/sudoers.d/99-wheel-sudo
    chmod 440 /etc/sudoers.d/99-wheel-sudo
    log_info "Grup wheel belum punya akses sudo penuh di sudoers default, ditambahkan lewat /etc/sudoers.d/99-wheel-sudo."
  fi

  local ssh_dir="/home/$username/.ssh"
  mkdir -p "$ssh_dir"
  echo "Tempel SSH PUBLIC KEY kamu (isi file .pub, contoh: ssh-ed25519 AAAA... user@laptop):"
  local pubkey
  read -rp "> " pubkey
  if [ -n "$pubkey" ]; then
    touch "$ssh_dir/authorized_keys"
    echo "$pubkey" >> "$ssh_dir/authorized_keys"
    sort -u -o "$ssh_dir/authorized_keys" "$ssh_dir/authorized_keys"
  else
    log_warn "Tidak ada public key dimasukkan. Kamu HARUS menambahkannya manual sebelum mengikuti security.md (disable password login)."
    touch "$ssh_dir/authorized_keys"
  fi
  chown -R "$username:$username" "$ssh_dir"
  chmod 700 "$ssh_dir"
  chmod 600 "$ssh_dir/authorized_keys"

  NEW_USER="$username"
  mkdir -p "$STATE_DIR"
  echo "$NEW_USER" > "$STATE_DIR/user_created.done"
  INSTALLED_ITEMS+=("User sudo baru: $NEW_USER (SSH key terpasang, grup wheel)")
}

write_notify_telegram_script() {
  mkdir -p "$SCRIPTS_DIR"
  cat > "$SCRIPTS_DIR/notify-telegram.sh" <<'NOTIFY_SCRIPT_EOF'
#!/usr/bin/env bash
# vps-init-helper — notify-telegram.sh
# Sends a message to Telegram using the bot token/chat id saved by setup.sh.
# Silently no-ops if telegram.conf is missing/incomplete so callers (fail2ban,
# Monit, cron jobs) can always invoke this without checking first.
CONF="/root/vps-init-helper/telegram.conf"
[ -f "$CONF" ] || exit 0
# shellcheck disable=SC1090
. "$CONF"
[ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ] || exit 0
MESSAGE="$*"
curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
  -d chat_id="${TELEGRAM_CHAT_ID}" \
  --data-urlencode "text=${MESSAGE}" >/dev/null
NOTIFY_SCRIPT_EOF
  chmod 700 "$SCRIPTS_DIR/notify-telegram.sh"
}

setup_telegram_alerts() {
  log_step "Notifikasi Telegram (dipakai fail2ban, Monit, logwatch, AIDE)"
  local ans
  read -rp "Aktifkan notifikasi Telegram? [y/N]: " ans
  if [[ ! "$ans" =~ ^[Yy]$ ]]; then
    log_info "Notifikasi Telegram dilewati. Modul lain tetap jalan tanpa notifikasi eksternal."
    TELEGRAM_ENABLED="no"
    return 0
  fi

  echo "Buat bot lewat @BotFather di Telegram untuk dapat token, kirim pesan apa saja ke bot"
  echo "itu, lalu buka https://api.telegram.org/bot<token>/getUpdates untuk dapat chat_id."
  read -rp "Telegram bot token: " TELEGRAM_BOT_TOKEN
  read -rp "Telegram chat ID: " TELEGRAM_CHAT_ID

  if [ -z "$TELEGRAM_BOT_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; then
    log_warn "Token/chat ID kosong, notifikasi Telegram dilewati."
    TELEGRAM_ENABLED="no"
    return 0
  fi

  mkdir -p "$OUTPUT_DIR"
  cat > "$OUTPUT_DIR/telegram.conf" <<EOF
TELEGRAM_BOT_TOKEN=$TELEGRAM_BOT_TOKEN
TELEGRAM_CHAT_ID=$TELEGRAM_CHAT_ID
EOF
  chmod 600 "$OUTPUT_DIR/telegram.conf"

  write_notify_telegram_script

  if "$SCRIPTS_DIR/notify-telegram.sh" "vps-init-helper: notifikasi Telegram aktif di server $(hostname)."; then
    TELEGRAM_ENABLED="yes"
    INSTALLED_ITEMS+=("Notifikasi Telegram aktif (dipakai fail2ban, Monit, logwatch, AIDE)")
    log_info "Test pesan Telegram terkirim. Cek chat kamu."
  else
    TELEGRAM_ENABLED="yes"
    INSTALLED_ITEMS+=("Notifikasi Telegram dikonfigurasi (test pesan gagal terkirim, cek token/chat ID manual)")
    log_warn "Gagal mengirim test pesan Telegram. Cek token/chat ID. Konfigurasi tetap disimpan."
  fi
}

setup_firewall() {
  log_step "Konfigurasi firewalld"
  dnf_install_if_missing firewalld
  systemctl enable --now firewalld >/dev/null 2>&1
  SSH_PORT=$(detect_ssh_port)

  if [ "$SSH_PORT" = "22" ]; then
    firewall-cmd --permanent --zone=public --add-service=ssh >/dev/null
  else
    firewall-cmd --permanent --zone=public --remove-service=ssh >/dev/null 2>&1 || true
    firewall-cmd --permanent --zone=public --add-port="${SSH_PORT}/tcp" >/dev/null
  fi
  firewall-cmd --permanent --zone=public --add-service=http >/dev/null
  firewall-cmd --permanent --zone=public --add-service=https >/dev/null
  firewall-cmd --reload >/dev/null

  INSTALLED_ITEMS+=("firewalld aktif — port terbuka: $SSH_PORT (SSH), 80 (HTTP), 443 (HTTPS)")
  log_info "firewalld aktif. Port terbuka: $SSH_PORT, 80, 443."

  local ans
  read -rp "Batasi port 80/443 hanya dari IP Cloudflare? [y/N]: " ans
  if [[ "$ans" =~ ^[Yy]$ ]]; then
    if apply_cloudflare_ip_lock; then
      CF_IP_LOCK="yes"
    fi
  fi
}

apply_cloudflare_ip_lock() {
  log_step "Membatasi port 80/443 hanya dari IP Cloudflare (firewalld rich rules)"
  local cf_v4 cf_v6
  cf_v4=$(curl -fsSL https://www.cloudflare.com/ips-v4 2>/dev/null || true)
  cf_v6=$(curl -fsSL https://www.cloudflare.com/ips-v6 2>/dev/null || true)
  if [ -z "$cf_v4" ]; then
    log_warn "Gagal mengambil daftar IP Cloudflare. Port 80/443 tetap terbuka untuk semua IP."
    return 1
  fi

  firewall-cmd --permanent --zone=public --remove-service=http >/dev/null 2>&1 || true
  firewall-cmd --permanent --zone=public --remove-service=https >/dev/null 2>&1 || true

  local cidr
  while IFS= read -r cidr; do
    if [ -n "$cidr" ]; then
      firewall-cmd --permanent --zone=public --add-rich-rule="rule family=\"ipv4\" source address=\"$cidr\" port port=\"80\" protocol=\"tcp\" accept" >/dev/null
      firewall-cmd --permanent --zone=public --add-rich-rule="rule family=\"ipv4\" source address=\"$cidr\" port port=\"443\" protocol=\"tcp\" accept" >/dev/null
    fi
  done <<< "$cf_v4"

  if [ -n "$cf_v6" ]; then
    while IFS= read -r cidr; do
      if [ -n "$cidr" ]; then
        firewall-cmd --permanent --zone=public --add-rich-rule="rule family=\"ipv6\" source address=\"$cidr\" port port=\"80\" protocol=\"tcp\" accept" >/dev/null
        firewall-cmd --permanent --zone=public --add-rich-rule="rule family=\"ipv6\" source address=\"$cidr\" port port=\"443\" protocol=\"tcp\" accept" >/dev/null
      fi
    done <<< "$cf_v6"
  fi

  firewall-cmd --reload >/dev/null

  mkdir -p "$STATE_DIR"
  echo "$cf_v4" > "$STATE_DIR/cloudflare-ips-v4.txt"
  echo "$cf_v6" > "$STATE_DIR/cloudflare-ips-v6.txt"

  cat > /etc/cron.weekly/vps-init-helper-cloudflare-refresh <<CRON_EOF
#!/usr/bin/env bash
mkdir -p "$OUTPUT_DIR/logs"
$SCRIPTS_DIR/refresh-cloudflare-ips.sh >> "$OUTPUT_DIR/logs/cloudflare-refresh.log" 2>&1
CRON_EOF
  chmod +x /etc/cron.weekly/vps-init-helper-cloudflare-refresh

  INSTALLED_ITEMS+=("firewalld dibatasi — port 80/443 hanya menerima koneksi dari IP Cloudflare (auto-refresh mingguan aktif)")
  log_info "Port 80/443 sekarang hanya menerima koneksi dari IP Cloudflare. Daftar IP akan di-refresh otomatis tiap minggu."
  return 0
}

setup_fail2ban() {
  log_step "Konfigurasi fail2ban"
  dnf_install_if_missing fail2ban fail2ban-firewalld

  if [ "$TELEGRAM_ENABLED" = "yes" ]; then
    cat > /etc/fail2ban/action.d/telegram.conf <<'F2B_EOF'
[Definition]
actionban = /root/vps-init-helper/scripts/notify-telegram.sh fail2ban: IP <ip> diblokir dari jail <name> di server $(hostname) - percobaan gagal: <failures>
actionunban =
F2B_EOF
  fi

  {
    echo "[DEFAULT]"
    echo "banaction = firewallcmd-rich-rules"
    echo "banaction_allports = firewallcmd-allports"
    echo "bantime = 1h"
    echo "findtime = 10m"
    echo "maxretry = 5"
    if [ "$TELEGRAM_ENABLED" = "yes" ]; then
      echo "action = %(action_)s"
      echo "         telegram"
    fi
    echo
    echo "[sshd]"
    echo "enabled = true"
    echo "port = ${SSH_PORT}"
    echo "backend = systemd"
  } > /etc/fail2ban/jail.local

  systemctl enable --now fail2ban >/dev/null 2>&1
  systemctl restart fail2ban

  local f2b_note=""
  [ "$TELEGRAM_ENABLED" = "yes" ] && f2b_note=", notifikasi Telegram aktif"
  INSTALLED_ITEMS+=("fail2ban — jail sshd aktif (port $SSH_PORT, maxretry 5, bantime 1h, integrasi firewalld)${f2b_note}")
}

install_nginx() {
  log_step "Install nginx"
  dnf_install_if_missing nginx
  systemctl enable --now nginx >/dev/null 2>&1

  if command_exists getenforce && [ "$(getenforce)" = "Enforcing" ]; then
    setsebool -P httpd_can_network_connect 1
    log_info "SELinux: httpd_can_network_connect diaktifkan (wajib supaya nginx bisa reverse-proxy ke app Node.js/PM2 di localhost)."
  fi

  local ver
  ver=$(nginx -v 2>&1 | grep -oP '[0-9.]+' | head -1 || echo "?")
  INSTALLED_ITEMS+=("nginx $ver (SELinux: httpd_can_network_connect diaktifkan untuk reverse proxy)")
}

install_mysql() {
  if is_done "mysql_install"; then
    log_info "MariaDB sudah pernah di-setup sebelumnya, lewati."
    INSTALLED_ITEMS+=("MariaDB (sudah ada sebelumnya)")
    systemctl is-active --quiet mariadb && MYSQL_UNIT="mariadb"
    return 0
  fi
  log_step "Install MariaDB"
  dnf_install_if_missing mariadb-server
  systemctl enable --now mariadb >/dev/null 2>&1
  MYSQL_UNIT="mariadb"

  local my_cnf="/etc/my.cnf.d/mariadb-server.cnf"
  if [ -f "$my_cnf" ] && ! grep -q '^bind-address' "$my_cnf"; then
    sed -i '/^\[mysqld\]/a bind-address = 127.0.0.1' "$my_cnf"
    systemctl restart mariadb
    log_info "MariaDB: bind-address dipaksa ke 127.0.0.1 (default paket Rocky belum membatasi ini)."
  fi

  local mysql_root_password
  prompt_password_confirmed mysql_root_password "Password root MariaDB baru"

  local escaped_pw="${mysql_root_password//\'/''}"
  # Dikirim lewat stdin (heredoc), bukan argumen -e, supaya password tidak
  # muncul di `ps`/`/proc/<pid>/cmdline` (bisa dibaca user lokal lain).
  mysql -u root <<SQL 2>/dev/null || log_warn "Sebagian perintah MariaDB secure-setup gagal (kemungkinan sudah pernah dijalankan sebelumnya)."
ALTER USER 'root'@'localhost' IDENTIFIED BY '${escaped_pw}';
DELETE FROM mysql.user WHERE User='';
DELETE FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost','127.0.0.1','::1');
DROP DATABASE IF EXISTS test;
FLUSH PRIVILEGES;
SQL

  mark_done "mysql_install"
  INSTALLED_ITEMS+=("MariaDB — root password sudah diset (SIMPAN sendiri, tidak disimpan script ini)")
  log_info "MariaDB root password sudah diset. SIMPAN baik-baik, script ini tidak menyimpannya."
  return 0
}

install_postgresql() {
  if is_done "postgresql_install"; then
    log_info "PostgreSQL sudah pernah di-setup sebelumnya, lewati."
    INSTALLED_ITEMS+=("PostgreSQL (sudah ada sebelumnya)")
    return 0
  fi
  log_step "Install PostgreSQL (port $PG_PORT)"
  require_free_port "$PG_PORT" PG_PORT PostgreSQL || return 1
  dnf_install_if_missing postgresql-server postgresql-contrib || return 1

  if [ ! -d /var/lib/pgsql/data/base ]; then
    /usr/bin/postgresql-setup --initdb || return 1
  fi

  # Default PG 10-13 menyimpan password sebagai md5, yang ditolak pg_hba
  # scram-sha-256. Harus diset sebelum password pertama dibuat.
  local pg_conf="/var/lib/pgsql/data/postgresql.conf"
  sed -i -E '/^\s*(port|password_encryption)\s*=/d' "$pg_conf"
  printf "port = %s\npassword_encryption = 'scram-sha-256'\n" "$PG_PORT" >> "$pg_conf"

  local pg_hba="/var/lib/pgsql/data/pg_hba.conf"
  sed -i -E 's/^(\s*host\s+all\s+all\s+(127\.0\.0\.1\/32|::1\/128)\s+)ident/\1scram-sha-256/' "$pg_hba"

  allow_selinux_port postgresql_port_t "$PG_PORT" || return 1
  systemctl enable postgresql >/dev/null 2>&1
  if ! systemctl restart postgresql; then
    log_warn "PostgreSQL gagal start. Cek: journalctl -u postgresql -n 50"
    return 1
  fi

  local pg_password
  prompt_password_confirmed pg_password "Password baru untuk user 'postgres'"
  local escaped_pw="${pg_password//\'/''}"
  # Dikirim lewat stdin, bukan argumen -c, supaya password tidak muncul di
  # `ps`/`/proc/<pid>/cmdline`.
  (cd / && sudo -u postgres psql -v ON_ERROR_STOP=1 -p "$PG_PORT") >/dev/null <<SQL || return 1
ALTER USER postgres WITH PASSWORD '${escaped_pw}';
SQL

  mark_done "postgresql_install"
  INSTALLED_ITEMS+=("PostgreSQL (127.0.0.1:${PG_PORT}) — password user 'postgres' sudah diset (SIMPAN sendiri, tidak disimpan script ini)")
  log_info "Password user 'postgres' sudah diset. SIMPAN baik-baik, script ini tidak menyimpannya."
  return 0
}

install_mongodb() {
  if is_done "mongodb_install"; then
    log_info "MongoDB sudah pernah di-setup sebelumnya, lewati."
    INSTALLED_ITEMS+=("MongoDB (sudah ada sebelumnya)")
    return 0
  fi
  log_step "Install MongoDB"

  cat > /etc/yum.repos.d/mongodb-org-7.0.repo <<'REPO_EOF'
[mongodb-org-7.0]
name=MongoDB Repository
baseurl=https://repo.mongodb.org/yum/redhat/8/mongodb-org/7.0/x86_64/
gpgcheck=1
enabled=1
gpgkey=https://pgp.mongodb.com/server-7.0.asc
REPO_EOF

  if ! dnf install -y mongodb-org; then
    log_warn "Gagal install paket mongodb-org. Melewati instalasi MongoDB."
    rm -f /etc/yum.repos.d/mongodb-org-7.0.repo
    return 1
  fi

  systemctl enable --now mongod >/dev/null 2>&1

  # MongoDB's FTDC (background diagnostics collector, samples every ~1s)
  # membaca beberapa path /proc/sys yang tidak diizinkan oleh SELinux policy
  # default paket mongodb-org di Rocky/RHEL, menyebabkan ribuan AVC denial per
  # jam dan bikin setroubleshootd makan CPU terus-menerus. Generate custom
  # policy otomatis di sini (permissive learning mode sebentar) supaya tidak
  # kejadian di produksi.
  if command_exists getenforce && [ "$(getenforce)" = "Enforcing" ]; then
    log_step "Menyesuaikan SELinux policy untuk MongoDB FTDC"
    systemctl is-active --quiet auditd || systemctl enable --now auditd >/dev/null 2>&1
    if command_exists semanage && command_exists ausearch && command_exists audit2allow; then
      semanage permissive -a mongod_t 2>/dev/null || true
      sleep 15
      (
        cd "$(mktemp -d)" || exit 0
        ausearch -m avc -ts recent -c ftdc 2>/dev/null | audit2allow -M mongod-ftdc-fix >/dev/null 2>&1
        [ -f mongod-ftdc-fix.pp ] && semodule -i mongod-ftdc-fix.pp 2>/dev/null
      )
      semanage permissive -d mongod_t 2>/dev/null || true
      log_info "SELinux: policy tambahan untuk MongoDB FTDC otomatis di-generate (mencegah CPU tinggi di setroubleshootd)."
    else
      log_warn "semanage/ausearch/audit2allow tidak ditemukan, lewati penyesuaian SELinux FTDC (bisa muncul CPU tinggi di setroubleshootd nanti, lihat security.md)."
    fi
  fi

  local mongo_password
  prompt_password_confirmed mongo_password "Password untuk MongoDB admin user"
  local bs_squote=$'\\\''
  local escaped_pw="${mongo_password//\'/$bs_squote}"
  local create_user_js="db.getSiblingDB('admin').createUser({user:'admin',pwd:'${escaped_pw}',roles:[{role:'root',db:'admin'}]})"
  # Dikirim lewat stdin (here-string), bukan argumen --eval, supaya password
  # tidak muncul di `ps`/`/proc/<pid>/cmdline`.
  if command_exists mongosh; then
    mongosh --quiet <<< "$create_user_js"
  else
    mongo --quiet <<< "$create_user_js"
  fi

  if ! grep -q "^security:" /etc/mongod.conf; then
    printf '\nsecurity:\n  authorization: enabled\n' >> /etc/mongod.conf
  fi
  systemctl restart mongod

  mark_done "mongodb_install"
  INSTALLED_ITEMS+=("MongoDB — admin user dibuat, authorization aktif (SIMPAN password sendiri)")
  log_info "MongoDB admin user dibuat, authorization diaktifkan. SIMPAN password baik-baik."
  return 0
}

# usage: download_minio_binary amd64|arm64
download_minio_binary() {
  local arch="$1" sha256="$MINIO_FORK_SHA256_AMD64" tmp
  [ "$arch" = "arm64" ] && sha256="$MINIO_FORK_SHA256_ARM64"
  local url="https://github.com/pgsty/silo/releases/download/${MINIO_FORK_TAG}/silo_${MINIO_FORK_VERSION}_linux_${arch}.tar.gz"

  tmp="$(mktemp -d)"
  if ! curl -fsSL "$url" -o "$tmp/minio.tar.gz"; then
    log_warn "Gagal mengunduh $url. Melewati instalasi MinIO."
    rm -rf "$tmp"; return 1
  fi
  if ! echo "$sha256  $tmp/minio.tar.gz" | sha256sum -c --status; then
    log_warn "Checksum binary MinIO tidak cocok. Melewati instalasi MinIO."
    rm -rf "$tmp"; return 1
  fi
  if ! tar -xzf "$tmp/minio.tar.gz" -C "$tmp" \
    || ! install -m 755 "$(find "$tmp" -type f -name silo | head -1)" /usr/local/bin/minio; then
    log_warn "Gagal memasang binary MinIO."
    rm -rf "$tmp"; return 1
  fi
  rm -rf "$tmp"
}

install_minio() {
  if is_done "minio_install"; then
    log_info "MinIO sudah pernah di-setup sebelumnya, lewati."
    INSTALLED_ITEMS+=("MinIO (sudah ada sebelumnya)")
    return 0
  fi
  log_step "Install MinIO (AGPLv3 — Community Edition)"

  local arch
  case "$(uname -m)" in
    x86_64)  arch="amd64" ;;
    aarch64) arch="arm64" ;;
    *) log_warn "Arsitektur $(uname -m) tidak didukung binary resmi MinIO. Melewati instalasi MinIO."; return 1 ;;
  esac

  require_free_port "$MINIO_PORT" MINIO_PORT "MinIO API" || return 1
  require_free_port "$MINIO_CONSOLE_PORT" MINIO_CONSOLE_PORT "MinIO Console" || return 1
  download_minio_binary "$arch" || return 1

  getent group minio-user >/dev/null || groupadd -r minio-user
  id minio-user >/dev/null 2>&1 || useradd -M -r -g minio-user -s /usr/sbin/nologin minio-user

  mkdir -p /var/lib/minio/data
  chown -R minio-user:minio-user /var/lib/minio
  chmod 750 /var/lib/minio/data

  local minio_user minio_password minio_password2
  read -rp "Username root MinIO (kosongkan untuk 'minioadmin'): " minio_user
  minio_user="${minio_user:-minioadmin}"
  while true; do
    read -rsp "Password root MinIO baru (min. 8 karakter): " minio_password; echo
    if [ "${#minio_password}" -lt 8 ]; then
      log_warn "Password minimal 8 karakter (syarat MinIO)."
      continue
    fi
    read -rsp "Ulangi password: " minio_password2; echo
    if [ "$minio_password" != "$minio_password2" ]; then
      log_warn "Password tidak sama, coba lagi."
      continue
    fi
    break
  done

  # EnvironmentFile dibaca systemd (root) sebelum proses drop privilege ke
  # minio-user, jadi chmod 600 root-only sudah cukup (pola sama seperti
  # telegram.conf).
  cat > /etc/default/minio <<EOF
MINIO_ROOT_USER=${minio_user}
MINIO_ROOT_PASSWORD=${minio_password}
MINIO_VOLUMES="/var/lib/minio/data"
MINIO_OPTS="--address 127.0.0.1:${MINIO_PORT} --console-address 127.0.0.1:${MINIO_CONSOLE_PORT}"
EOF
  chmod 600 /etc/default/minio

  cat > /etc/systemd/system/minio.service <<'MINIO_UNIT_EOF'
[Unit]
Description=MinIO
Documentation=https://docs.min.io
Wants=network-online.target
After=network-online.target
AssertFileIsExecutable=/usr/local/bin/minio

[Service]
WorkingDirectory=/usr/local/
User=minio-user
Group=minio-user
EnvironmentFile=-/etc/default/minio
ExecStart=/usr/local/bin/minio server $MINIO_OPTS $MINIO_VOLUMES
Restart=always
LimitNOFILE=65536
TasksMax=infinity
TimeoutStopSec=infinity
SendSIGKILL=no

[Install]
WantedBy=multi-user.target
MINIO_UNIT_EOF

  systemctl daemon-reload
  systemctl enable minio >/dev/null 2>&1
  if ! systemctl restart minio \
    || ! curl -fsS --retry 10 --retry-delay 1 --retry-connrefused -o /dev/null "http://127.0.0.1:${MINIO_PORT}/minio/health/live"; then
    log_warn "MinIO gagal start. Cek: journalctl -u minio -n 50"
    return 1
  fi

  mark_done "minio_install"
  INSTALLED_ITEMS+=("MinIO (fork pgsty/silo, AGPLv3) — API 127.0.0.1:${MINIO_PORT}, Console 127.0.0.1:${MINIO_CONSOLE_PORT}, root user: ${minio_user} (password SIMPAN sendiri, tidak disimpan script ini). Hanya localhost; akses dari luar lewat nginx reverse proxy.")
  log_info "MinIO aktif (systemd service 'minio') di 127.0.0.1:${MINIO_PORT}, Console 127.0.0.1:${MINIO_CONSOLE_PORT} — hanya localhost."
  return 0
}

install_redis() {
  if is_done "redis_install"; then
    log_info "Redis sudah pernah di-setup sebelumnya, lewati."
    INSTALLED_ITEMS+=("Redis (sudah ada sebelumnya)")
    return 0
  fi
  log_step "Install Redis (port $REDIS_PORT)"
  require_free_port "$REDIS_PORT" REDIS_PORT Redis || return 1
  # Default Rocky 8 adalah Redis 5; BullMQ menyarankan minimal 6.2.
  if ! rpm -q redis >/dev/null 2>&1; then
    dnf module reset -y redis >/dev/null && dnf module enable -y redis:6 >/dev/null || return 1
  fi
  dnf_install_if_missing redis || return 1

  local redis_conf="/etc/redis/redis.conf"
  [ -f "$redis_conf" ] || redis_conf="/etc/redis.conf"

  local redis_password
  prompt_password_confirmed redis_password "Password Redis (requirepass) baru"

  sed -i -E '/^\s*(requirepass|port)\s+/d' "$redis_conf"
  printf 'port %s\nrequirepass "%s"\n' "$REDIS_PORT" "$redis_password" >> "$redis_conf"
  allow_selinux_port redis_port_t "$REDIS_PORT" || return 1
  systemctl enable redis >/dev/null 2>&1
  if ! systemctl restart redis; then
    log_warn "Redis gagal start. Cek: journalctl -u redis -n 50"
    return 1
  fi

  mark_done "redis_install"
  INSTALLED_ITEMS+=("Redis — requirepass sudah diset (SIMPAN sendiri, tidak disimpan script ini), 127.0.0.1:${REDIS_PORT}")
  log_info "Redis aktif, requirepass sudah diset. SIMPAN baik-baik, script ini tidak menyimpannya."
  return 0
}

select_and_install_databases() {
  log_step "Pemilihan database & storage"
  local ans
  read -rp "Install MySQL/MariaDB? [y/N]: " ans
  [[ "$ans" =~ ^[Yy]$ ]] && SELECTED_DBS+=("mysql")
  read -rp "Install PostgreSQL? [y/N]: " ans
  [[ "$ans" =~ ^[Yy]$ ]] && SELECTED_DBS+=("postgresql")
  read -rp "Install MongoDB? [y/N]: " ans
  [[ "$ans" =~ ^[Yy]$ ]] && SELECTED_DBS+=("mongodb")
  read -rp "Install MinIO (S3-compatible object storage, AGPLv3)? [y/N]: " ans
  [[ "$ans" =~ ^[Yy]$ ]] && SELECTED_DBS+=("minio")
  read -rp "Install Redis? [y/N]: " ans
  [[ "$ans" =~ ^[Yy]$ ]] && SELECTED_DBS+=("redis")

  if [ ${#SELECTED_DBS[@]} -eq 0 ]; then
    log_info "Tidak ada database/storage dipilih, melewati langkah ini."
    return 0
  fi

  local db
  for db in "${SELECTED_DBS[@]}"; do
    case "$db" in
      mysql)      if ! install_mysql; then log_warn "Instalasi MariaDB gagal, lanjut ke langkah berikutnya."; fi ;;
      postgresql) if ! install_postgresql; then log_warn "Instalasi PostgreSQL gagal, lanjut ke langkah berikutnya."; fi ;;
      mongodb)    if ! install_mongodb; then log_warn "Instalasi MongoDB gagal, lanjut ke langkah berikutnya."; fi ;;
      minio)      if ! install_minio; then log_warn "Instalasi MinIO gagal, lanjut ke langkah berikutnya."; fi ;;
      redis)      if ! install_redis; then log_warn "Instalasi Redis gagal, lanjut ke langkah berikutnya."; fi ;;
    esac
  done
}

install_docker() {
  if is_done "docker_install"; then
    log_info "Docker sudah pernah di-install sebelumnya, lewati."
    INSTALLED_ITEMS+=("Docker (sudah ada sebelumnya)")
    usermod -aG docker "$NEW_USER" 2>/dev/null || true
    return 0
  fi
  log_step "Install Docker + Docker Compose"

  dnf_install_if_missing dnf-plugins-core
  # Docker tidak menerbitkan repo khusus "rocky", tapi repo "centos" resmi
  # kompatibel penuh (Rocky adalah rebuild RHEL) — ini pola standar yang
  # dipakai banyak panduan Rocky/Alma.
  if ! dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo; then
    log_warn "Gagal menambahkan repo Docker. Melewati instalasi Docker."
    return 1
  fi

  if ! dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; then
    log_warn "Gagal install paket Docker. Melewati instalasi Docker."
    return 1
  fi

  systemctl enable --now docker >/dev/null 2>&1
  if [ -n "$NEW_USER" ]; then
    usermod -aG docker "$NEW_USER"
  fi

  mark_done "docker_install"
  local ver
  ver=$(docker --version 2>/dev/null | grep -oP '[0-9.]+' | head -1 || echo "?")
  if [ -n "$NEW_USER" ]; then
    INSTALLED_ITEMS+=("Docker $ver + Compose plugin (user $NEW_USER ditambahkan ke grup docker)")
  else
    INSTALLED_ITEMS+=("Docker $ver + Compose plugin (tidak ada user non-root untuk ditambahkan ke grup docker)")
  fi
  return 0
}

install_node_pm2() {
  if [ -z "$NEW_USER" ]; then
    log_warn "Tidak ada user non-root (pembuatan user di-skip) — Node.js/PM2 dilewati. nvm butuh user non-root untuk diinstall dengan benar; install manual nanti kalau perlu."
    return 1
  fi
  if is_done "node_pm2_install"; then
    log_info "Node.js/PM2 sudah pernah di-install sebelumnya, lewati."
    INSTALLED_ITEMS+=("Node.js/PM2 (sudah ada sebelumnya)")
    return 0
  fi
  log_step "Install nvm + Node.js LTS + PM2 (untuk user $NEW_USER)"

  if ! sudo -u "$NEW_USER" -H bash -lc "
    curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/${NVM_VERSION}/install.sh | bash
    export NVM_DIR=\"\$HOME/.nvm\"
    [ -s \"\$NVM_DIR/nvm.sh\" ] && . \"\$NVM_DIR/nvm.sh\"
    nvm install --lts
    nvm alias default 'lts/*'
    npm install -g pm2
  "; then
    log_warn "Gagal install nvm/Node/PM2. Melewati langkah ini."
    return 1
  fi

  local startup_cmd
  startup_cmd=$(sudo -u "$NEW_USER" -H bash -lc "
    export NVM_DIR=\"\$HOME/.nvm\"
    . \"\$NVM_DIR/nvm.sh\"
    pm2 startup systemd -u ${NEW_USER} --hp /home/${NEW_USER}
  " 2>/dev/null | grep '^sudo ' || true)

  if [ -n "$startup_cmd" ]; then
    eval "$startup_cmd" || log_warn "Gagal menjalankan perintah pm2 startup, jalankan manual nanti sebagai user $NEW_USER: pm2 startup"
  else
    log_warn "Tidak bisa auto-setup pm2 startup, jalankan manual nanti sebagai user $NEW_USER: pm2 startup"
  fi

  sudo -u "$NEW_USER" -H bash -lc "
    export NVM_DIR=\"\$HOME/.nvm\"
    . \"\$NVM_DIR/nvm.sh\"
    pm2 save
  " || true

  mark_done "node_pm2_install"
  local node_ver
  node_ver=$(sudo -u "$NEW_USER" -H bash -lc "export NVM_DIR=\$HOME/.nvm; . \$NVM_DIR/nvm.sh; node -v" 2>/dev/null || echo "?")
  INSTALLED_ITEMS+=("Node.js $node_ver (via nvm, user $NEW_USER) + PM2 (pm2 startup + pm2 save dikonfigurasi)")
  return 0
}

install_misc_tools() {
  log_step "Install tools tambahan (htop, tmux, ncdu, net-tools, dnf-automatic)"
  dnf_install_if_missing htop tmux ncdu net-tools dnf-automatic
  sed -i 's/^apply_updates.*/apply_updates = yes/' /etc/dnf/automatic.conf
  systemctl enable --now dnf-automatic.timer >/dev/null 2>&1
  INSTALLED_ITEMS+=("htop, tmux, ncdu, net-tools")
  INSTALLED_ITEMS+=("dnf-automatic (auto security updates, setara unattended-upgrades)")
}

monit_alert_action() {
  local message="$1"
  if [ "$TELEGRAM_ENABLED" = "yes" ]; then
    echo "exec \"$SCRIPTS_DIR/notify-telegram.sh ${message}\""
  else
    echo "alert"
  fi
}

monit_process_block() {
  local label="$1" matching="$2" unit="$3"
  echo "check process $label matching \"$matching\""
  echo "  start program = \"/bin/systemctl start $unit\""
  echo "  stop program = \"/bin/systemctl stop $unit\""
  echo "  if does not exist for 2 cycles then restart"
  echo "  if 3 restarts within 5 cycles then $(monit_alert_action "Peringatan: $label terus down di server $(hostname), Monit sudah mencoba restart 3x")"
  echo
}

install_monit() {
  local ans
  read -rp "Install Monit (watchdog auto-restart service + alert)? [y/N]: " ans
  if [[ ! "$ans" =~ ^[Yy]$ ]]; then
    log_info "Monit dilewati."
    return 0
  fi

  log_step "Install Monit"
  dnf_install_if_missing monit

  local conf="/etc/monit.d/vps-init-helper.conf"
  mkdir -p /etc/monit.d
  {
    echo "set daemon 120"
    echo "set log /var/log/monit.log"
    echo "set httpd port 2812 and"
    echo "    use address localhost"
    echo "    allow localhost"
    echo
    echo "check system \$HOST"
    echo "  if loadavg (5min) > 4 then $(monit_alert_action "Peringatan: load average tinggi di server $(hostname)")"
    echo "  if memory usage > 90% then $(monit_alert_action "Peringatan: penggunaan RAM di atas 90% di server $(hostname)")"
    echo
    echo "check filesystem rootfs with path /"
    echo "  if space usage > 85% then $(monit_alert_action "Peringatan: disk di atas 85% penuh di server $(hostname)")"
    echo
    monit_process_block "nginx" "nginx: master process" "nginx"
    if [ -n "$MYSQL_UNIT" ]; then
      monit_process_block "mariadb" "mysqld" "$MYSQL_UNIT"
    fi
    if is_done "postgresql_install"; then
      monit_process_block "postgresql" "postgres" "postgresql"
    fi
    if is_done "mongodb_install"; then
      monit_process_block "mongod" "mongod" "mongod"
    fi
    if is_done "docker_install"; then
      monit_process_block "docker" "dockerd" "docker"
    fi
    if is_done "minio_install"; then
      monit_process_block "minio" "minio server" "minio"
    fi
    if is_done "redis_install"; then
      monit_process_block "redis" "redis-server" "redis"
    fi
  } > "$conf"

  if ! grep -q "^include /etc/monit.d" /etc/monitrc 2>/dev/null; then
    echo "include /etc/monit.d/*" >> /etc/monitrc
  fi

  systemctl enable --now monit >/dev/null 2>&1
  monit reload >/dev/null 2>&1 || true

  MONIT_INSTALLED="yes"
  INSTALLED_ITEMS+=("Monit — watchdog auto-restart nginx/DB/docker + alert (web UI port 2812, localhost only)")
  return 0
}

install_logwatch() {
  local ans
  read -rp "Install logwatch (ringkasan log harian)? [y/N]: " ans
  if [[ ! "$ans" =~ ^[Yy]$ ]]; then
    log_info "logwatch dilewati."
    return 0
  fi

  log_step "Install logwatch"
  dnf_install_if_missing logwatch
  mkdir -p "$OUTPUT_DIR/logs"

  cat > /etc/cron.daily/vps-init-helper-logwatch <<CRON_EOF
#!/usr/bin/env bash
OUTFILE="$OUTPUT_DIR/logs/logwatch-\$(date +%Y%m%d).txt"
/usr/sbin/logwatch --output stdout --format text --range yesterday > "\$OUTFILE" 2>/dev/null
CRON_EOF

  if [ "$TELEGRAM_ENABLED" = "yes" ]; then
    cat >> /etc/cron.daily/vps-init-helper-logwatch <<CRON_EOF
SUMMARY=\$(head -c 3500 "\$OUTFILE")
$SCRIPTS_DIR/notify-telegram.sh "Ringkasan log harian \$(hostname):
\$SUMMARY"
CRON_EOF
  fi

  chmod +x /etc/cron.daily/vps-init-helper-logwatch

  LOGWATCH_INSTALLED="yes"
  INSTALLED_ITEMS+=("logwatch — ringkasan log harian (disimpan di $OUTPUT_DIR/logs)")
  return 0
}

install_aide() {
  local ans
  read -rp "Install AIDE (file integrity monitoring)? [y/N]: " ans
  if [[ ! "$ans" =~ ^[Yy]$ ]]; then
    log_info "AIDE dilewati."
    return 0
  fi

  log_step "Install AIDE (membuat baseline bisa memakan waktu beberapa menit)"
  dnf_install_if_missing aide

  if ! is_done "aide_baseline"; then
    aide --init >/dev/null 2>&1 || true
    if [ -f /var/lib/aide/aide.db.new.gz ]; then
      cp /var/lib/aide/aide.db.new.gz /var/lib/aide/aide.db.gz
    elif [ -f /var/lib/aide/aide.db.new ]; then
      cp /var/lib/aide/aide.db.new /var/lib/aide/aide.db
    fi
    mark_done "aide_baseline"
  fi

  if [ -x /etc/cron.daily/aide ]; then
    chmod -x /etc/cron.daily/aide
  fi

  mkdir -p "$OUTPUT_DIR/logs"
  cat > /etc/cron.daily/vps-init-helper-aide <<CRON_EOF
#!/usr/bin/env bash
REPORT="$OUTPUT_DIR/logs/aide-\$(date +%Y%m%d).txt"
if ! aide --check > "\$REPORT" 2>&1; then
CRON_EOF

  if [ "$TELEGRAM_ENABLED" = "yes" ]; then
    cat >> /etc/cron.daily/vps-init-helper-aide <<CRON_EOF
  SUMMARY=\$(head -c 3500 "\$REPORT")
  $SCRIPTS_DIR/notify-telegram.sh "Peringatan AIDE: perubahan file sistem terdeteksi di \$(hostname):
\$SUMMARY"
CRON_EOF
  fi

  cat >> /etc/cron.daily/vps-init-helper-aide <<'CRON_EOF2'
fi
CRON_EOF2

  chmod +x /etc/cron.daily/vps-init-helper-aide

  AIDE_INSTALLED="yes"
  INSTALLED_ITEMS+=("AIDE — file integrity monitoring aktif (baseline sudah dibuat)")
  return 0
}

install_lynis() {
  log_step "Install & jalankan Lynis (audit keamanan)"
  dnf_install_if_missing lynis

  lynis audit system --quiet --no-colors > "$OUTPUT_DIR/lynis-report.txt" 2>&1 || true

  LYNIS_SCORE=$(grep -oP '^hardening_index=\K[0-9]+' /var/log/lynis-report.dat 2>/dev/null | tail -n1)
  LYNIS_SCORE="${LYNIS_SCORE:-N/A}"

  INSTALLED_ITEMS+=("Lynis — audit keamanan dijalankan, hardening index: $LYNIS_SCORE/100 (lihat lynis-report.txt)")
  log_info "Lynis hardening index: $LYNIS_SCORE/100"
}

# ============================================================
# Output generation
# ============================================================

write_helper_scripts() {
  log_step "Menulis backup.sh & restore.sh ke $SCRIPTS_DIR"
  mkdir -p "$SCRIPTS_DIR"

  cat > "$SCRIPTS_DIR/backup.sh" <<'BACKUP_SCRIPT_EOF'
#!/usr/bin/env bash
# vps-init-helper — backup.sh
# Dumps every database installed by setup.sh (MySQL/MariaDB, PostgreSQL, MongoDB)
# plus nginx config, telegram.conf, and any docker-compose files, into one
# GPG-encrypted (AES-256) timestamped archive.
#
# Usage: sudo ./backup.sh [output-dir]
#   output-dir defaults to /root/vps-init-helper/backups

set -euo pipefail

BACKUP_DIR="${1:-/root/vps-init-helper/backups}"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

if [ "$(id -u)" -ne 0 ]; then
  echo "Jalankan sebagai root: sudo ./backup.sh" >&2
  exit 1
fi

mkdir -p "$BACKUP_DIR"
echo "==> Backup dimulai ($TIMESTAMP)"

if command -v mysqldump >/dev/null 2>&1 && { systemctl is-active --quiet mysql 2>/dev/null || systemctl is-active --quiet mariadb 2>/dev/null; }; then
  echo "  - Dumping MySQL/MariaDB..."
  read -rsp "    MySQL root password: " MYSQL_PW; echo
  MYSQL_DEFAULTS="$(mktemp)"
  chmod 600 "$MYSQL_DEFAULTS"
  printf '[client]\nuser=root\npassword=%s\n' "$MYSQL_PW" > "$MYSQL_DEFAULTS"
  mysqldump --defaults-extra-file="$MYSQL_DEFAULTS" --all-databases --routines --events --triggers \
    > "$WORKDIR/mysql-all-databases.sql"
  rm -f "$MYSQL_DEFAULTS"
  unset MYSQL_PW
fi

if command -v pg_dumpall >/dev/null 2>&1 && systemctl is-active --quiet postgresql 2>/dev/null; then
  echo "  - Dumping PostgreSQL..."
  sudo -u postgres pg_dumpall > "$WORKDIR/postgres-all-databases.sql"
fi

if command -v mongodump >/dev/null 2>&1 && systemctl is-active --quiet mongod 2>/dev/null; then
  echo "  - Dumping MongoDB..."
  read -rp "    MongoDB admin user (kosongkan jika tanpa auth): " MONGO_USER
  MONGO_ARGS=()
  if [ -n "$MONGO_USER" ]; then
    # --password tanpa nilai bikin mongodump prompt password secara interaktif
    # (masked), supaya password tidak pernah muncul di `ps`/`/proc/<pid>/cmdline`.
    MONGO_ARGS=(--username "$MONGO_USER" --password --authenticationDatabase admin)
  fi
  mongodump --out "$WORKDIR/mongodb-dump" "${MONGO_ARGS[@]}"
fi

if [ -d /etc/nginx ]; then
  echo "  - Archiving nginx config..."
  cp -r /etc/nginx "$WORKDIR/nginx-config"
fi

if [ -f /root/vps-init-helper/telegram.conf ]; then
  echo "  - Menyertakan konfigurasi notifikasi Telegram..."
  cp /root/vps-init-helper/telegram.conf "$WORKDIR/telegram.conf"
fi

echo "  - Mencari docker-compose files di /opt, /srv, /home..."
find /opt /srv /home -maxdepth 4 \( -iname "docker-compose*.yml" -o -iname "compose.yml" -o -iname "compose.yaml" \) 2>/dev/null \
  | while read -r f; do
      mkdir -p "$WORKDIR/docker-compose-files$(dirname "$f")"
      cp "$f" "$WORKDIR/docker-compose-files$(dirname "$f")/"
    done

if command -v dpkg >/dev/null 2>&1; then
  dpkg -l > "$WORKDIR/installed-packages.txt"
elif command -v rpm >/dev/null 2>&1; then
  rpm -qa > "$WORKDIR/installed-packages.txt"
fi

TAR_TMP="$(mktemp)"
tar -czf "$TAR_TMP" -C "$WORKDIR" .

echo "==> Mengenkripsi backup (AES-256 via GPG)..."
while true; do
  read -rsp "    Buat passphrase enkripsi backup: " GPG_PASS; echo
  read -rsp "    Ulangi passphrase: " GPG_PASS2; echo
  if [ "$GPG_PASS" != "$GPG_PASS2" ]; then
    echo "    Passphrase tidak sama, coba lagi." >&2
    continue
  fi
  if [ -z "$GPG_PASS" ]; then
    echo "    Passphrase tidak boleh kosong." >&2
    continue
  fi
  break
done

ARCHIVE="$BACKUP_DIR/vps-backup-$TIMESTAMP.tar.gz.gpg"
# Passphrase dikirim lewat stdin (--passphrase-fd 0), bukan argumen
# --passphrase, supaya tidak muncul di `ps`/`/proc/<pid>/cmdline`.
gpg --batch --yes --pinentry-mode loopback --passphrase-fd 0 --symmetric --cipher-algo AES256 -o "$ARCHIVE" "$TAR_TMP" <<< "$GPG_PASS"
unset GPG_PASS GPG_PASS2
rm -f "$TAR_TMP"

echo "==> Backup selesai: $ARCHIVE"
echo "    SIMPAN passphrase di atas — tanpa itu backup TIDAK BISA di-restore, dan script ini tidak menyimpannya."
echo "    Salin file ini ke server baru (scp) lalu jalankan restore.sh di sana setelah setup.sh selesai."
BACKUP_SCRIPT_EOF

  cat > "$SCRIPTS_DIR/restore.sh" <<'RESTORE_SCRIPT_EOF'
#!/usr/bin/env bash
# vps-init-helper — restore.sh
# Restores a GPG-encrypted backup archive produced by backup.sh onto a server
# that has already been provisioned by setup.sh (so the DB engines/nginx
# already exist).
#
# Usage: sudo ./restore.sh <backup-archive.tar.gz.gpg>
#        sudo PG_PORT=5433 ./restore.sh <archive>   # PostgreSQL di port lain
#
# PG_PORT diambil dari env, lalu dari /root/vps-init-helper/gdrive-backup.conf,
# lalu default 5432. Database PostgreSQL yang sudah ada di server TIDAK ditimpa:
# restore dibatalkan sebelum apa pun dipulihkan. Untuk memulihkan satu database
# saja, lihat README bagian "Restore satu database saja".

set -euo pipefail

ARCHIVE="${1:-}"
if [ -z "$ARCHIVE" ]; then
  echo "Usage: sudo ./restore.sh <backup-archive.tar.gz.gpg>" >&2
  exit 1
fi
if [ ! -f "$ARCHIVE" ]; then
  echo "Archive tidak ditemukan: $ARCHIVE" >&2
  exit 1
fi
if [ "$(id -u)" -ne 0 ]; then
  echo "Jalankan sebagai root: sudo ./restore.sh <archive>" >&2
  exit 1
fi

GDRIVE_CONF="/root/vps-init-helper/gdrive-backup.conf"
if [ -z "${PG_PORT:-}" ] && [ -f "$GDRIVE_CONF" ]; then
  PG_PORT="$(sed -n "s/^PG_PORT=['\"]\{0,1\}\([0-9][0-9]*\)['\"]\{0,1\}$/\1/p" "$GDRIVE_CONF" | tail -n 1)"
fi
PG_PORT="${PG_PORT:-5432}"
if ! [[ "$PG_PORT" =~ ^[0-9]+$ ]]; then
  echo "PG_PORT harus angka (sekarang '$PG_PORT')." >&2
  exit 1
fi

TAR_TMP="$(mktemp)"
read -rsp "Passphrase backup: " GPG_PASS; echo
# Passphrase dikirim lewat stdin (--passphrase-fd 0), bukan argumen
# --passphrase, supaya tidak muncul di `ps`/`/proc/<pid>/cmdline`.
if ! gpg --batch --yes --pinentry-mode loopback --passphrase-fd 0 --decrypt -o "$TAR_TMP" "$ARCHIVE" 2>/dev/null <<< "$GPG_PASS"; then
  echo "Gagal decrypt — passphrase salah atau file bukan backup GPG yang valid." >&2
  rm -f "$TAR_TMP"
  exit 1
fi
unset GPG_PASS

WORKDIR="$(mktemp -d)"
echo "==> Mengekstrak backup..."
tar -xzf "$TAR_TMP" -C "$WORKDIR"
rm -f "$TAR_TMP"

pg_psql() {
  (cd / && sudo -u postgres psql -p "$PG_PORT" "$@")
}

abort_restore() {
  echo "$1" >&2
  rm -rf "$WORKDIR"
  exit 1
}

# pg_dumpall tidak memakai --clean: kalau database tujuan sudah ada, CREATE DATABASE
# gagal lalu datanya ditambahkan ke database lama (data campur/duplikat). Karena
# itu restore dibatalkan sebelum apa pun dipulihkan, termasuk MySQL dan nginx.
check_postgres_targets() {
  local dump="$WORKDIR/postgres-all-databases.sql" server_dbs existing
  [ -f "$dump" ] && command -v psql >/dev/null 2>&1 || return 0
  server_dbs="$(pg_psql -Atc 'SELECT datname FROM pg_database')" \
    || abort_restore "Tidak bisa terhubung ke PostgreSQL di port $PG_PORT. Set PG_PORT kalau portnya lain."
  existing="$(sed -n 's/^CREATE DATABASE "\{0,1\}\([^" ]*\)"\{0,1\} .*/\1/p' "$dump" \
    | grep -Fxf <(printf '%s\n' "$server_dbs") || true)"
  [ -z "$existing" ] && return 0
  echo "Dibatalkan: database berikut sudah ada di PostgreSQL port $PG_PORT:" >&2
  printf '  - %s\n' $existing >&2
  abort_restore "Tidak ada yang dipulihkan. Pilih salah satu:
  - restore satu database saja (README: \"Restore satu database saja\"), atau
  - kalau memang ingin mengganti semuanya, hapus dulu database itu lalu ulangi."
}
check_postgres_targets

# --- MySQL / MariaDB ---
if [ -f "$WORKDIR/mysql-all-databases.sql" ]; then
  if command -v mysql >/dev/null 2>&1; then
    echo "==> Restoring MySQL/MariaDB..."
    read -rsp "    MySQL root password (server ini): " MYSQL_PW; echo
    MYSQL_DEFAULTS="$(mktemp)"
    chmod 600 "$MYSQL_DEFAULTS"
    printf '[client]\nuser=root\npassword=%s\n' "$MYSQL_PW" > "$MYSQL_DEFAULTS"
    mysql --defaults-extra-file="$MYSQL_DEFAULTS" < "$WORKDIR/mysql-all-databases.sql"
    rm -f "$MYSQL_DEFAULTS"
    unset MYSQL_PW
  else
    echo "  ! Dump MySQL ditemukan tapi 'mysql' client tidak terinstall di server ini. Lewati." >&2
  fi
fi

# --- PostgreSQL ---
if [ -f "$WORKDIR/postgres-all-databases.sql" ]; then
  if command -v psql >/dev/null 2>&1; then
    echo "==> Restoring PostgreSQL (port $PG_PORT)..."
    # Dibaca root lalu dialirkan lewat stdin: WORKDIR (mktemp -d) chmod 700,
    # jadi user postgres tidak bisa membuka file di dalamnya dengan psql -f.
    pg_psql < "$WORKDIR/postgres-all-databases.sql"
  else
    echo "  ! Dump PostgreSQL ditemukan tapi 'psql' tidak terinstall di server ini. Lewati." >&2
  fi
fi

# --- MongoDB ---
if [ -d "$WORKDIR/mongodb-dump" ]; then
  if command -v mongorestore >/dev/null 2>&1; then
    echo "==> Restoring MongoDB..."
    read -rp "    MongoDB admin user (kosongkan jika tanpa auth): " MONGO_USER
    MONGO_ARGS=()
    if [ -n "$MONGO_USER" ]; then
      # --password tanpa nilai bikin mongorestore prompt password secara
      # interaktif (masked), supaya password tidak pernah muncul di
      # `ps`/`/proc/<pid>/cmdline`.
      MONGO_ARGS=(--username "$MONGO_USER" --password --authenticationDatabase admin)
    fi
    mongorestore "${MONGO_ARGS[@]}" "$WORKDIR/mongodb-dump"
  else
    echo "  ! Dump MongoDB ditemukan tapi 'mongorestore' tidak terinstall di server ini. Lewati." >&2
  fi
fi

# --- nginx config ---
if [ -d "$WORKDIR/nginx-config" ]; then
  echo "==> Restoring nginx config..."
  TS="$(date +%Y%m%d-%H%M%S)"
  if [ -d /etc/nginx ]; then
    cp -r /etc/nginx "/etc/nginx.bak-$TS"
    echo "    Config lama dicadangkan ke /etc/nginx.bak-$TS"
  fi
  cp -r "$WORKDIR/nginx-config/." /etc/nginx/
  if nginx -t; then
    systemctl reload nginx
    echo "    nginx config valid, reloaded."
  else
    echo "  ! nginx config tidak valid setelah restore — cek manual sebelum reload." >&2
  fi
fi

# --- telegram.conf ---
if [ -f "$WORKDIR/telegram.conf" ]; then
  echo "==> Memulihkan konfigurasi notifikasi Telegram..."
  mkdir -p /root/vps-init-helper
  cp "$WORKDIR/telegram.conf" /root/vps-init-helper/telegram.conf
  chmod 600 /root/vps-init-helper/telegram.conf
fi

echo
echo "==> Restore selesai."
if [ -d "$WORKDIR/docker-compose-files" ]; then
  echo "    docker-compose files ditemukan di backup — review manual dan pindahkan ke lokasi yang sesuai:"
  echo "    $WORKDIR/docker-compose-files"
  echo "    (folder ini TIDAK dihapus otomatis supaya kamu sempat meninjau isinya)"
else
  rm -rf "$WORKDIR"
fi

echo
echo "Catatan: baseline AIDE dan laporan Lynis TIDAK ikut ter-restore (memang harus"
echo "dibuat ulang di server baru karena filesystem state-nya berbeda). Jalankan ulang"
echo "modul AIDE/Lynis di setup.sh kalau kamu pakai keduanya."
RESTORE_SCRIPT_EOF

  cat > "$SCRIPTS_DIR/refresh-cloudflare-ips.sh" <<'CFREFRESH_SCRIPT_EOF'
#!/usr/bin/env bash
# vps-init-helper — refresh-cloudflare-ips.sh
# Re-fetches Cloudflare's published IP ranges and re-applies the UFW/firewalld
# allowlist for ports 80/443, replacing whatever was applied previously.
# Safe to run repeatedly (idempotent) — meant to run weekly via cron so the
# origin firewall stays in sync if Cloudflare adds/rotates IP ranges.
#
# Usage: sudo ./refresh-cloudflare-ips.sh

set -euo pipefail

STATE_DIR="/root/vps-init-helper/state"
OLD_V4="$STATE_DIR/cloudflare-ips-v4.txt"
OLD_V6="$STATE_DIR/cloudflare-ips-v6.txt"
mkdir -p "$STATE_DIR"

if [ "$(id -u)" -ne 0 ]; then
  echo "Jalankan sebagai root: sudo ./refresh-cloudflare-ips.sh" >&2
  exit 1
fi

NEW_V4="$(curl -fsSL https://www.cloudflare.com/ips-v4 2>/dev/null || true)"
NEW_V6="$(curl -fsSL https://www.cloudflare.com/ips-v6 2>/dev/null || true)"

if [ -z "$NEW_V4" ]; then
  echo "Gagal mengambil daftar IP Cloudflare. Rule firewall TIDAK diubah." >&2
  exit 1
fi

OLD_V4_CONTENT="$( [ -f "$OLD_V4" ] && cat "$OLD_V4" || true )"
OLD_V6_CONTENT="$( [ -f "$OLD_V6" ] && cat "$OLD_V6" || true )"

if [ "$NEW_V4" = "$OLD_V4_CONTENT" ] && [ "$NEW_V6" = "$OLD_V6_CONTENT" ]; then
  echo "Daftar IP Cloudflare tidak berubah, rule firewall tidak perlu diupdate."
  exit 0
fi

echo "Daftar IP Cloudflare berubah — memperbarui rule firewall..."

if command -v ufw >/dev/null 2>&1; then
  # --- UFW (Debian/Ubuntu) ---
  if [ -n "$OLD_V4_CONTENT" ]; then
    while IFS= read -r cidr; do
      [ -n "$cidr" ] && ufw delete allow from "$cidr" to any port 80,443 proto tcp >/dev/null 2>&1 || true
    done <<< "$OLD_V4_CONTENT"
  fi
  if [ -n "$OLD_V6_CONTENT" ]; then
    while IFS= read -r cidr; do
      [ -n "$cidr" ] && ufw delete allow from "$cidr" to any port 80,443 proto tcp >/dev/null 2>&1 || true
    done <<< "$OLD_V6_CONTENT"
  fi

  while IFS= read -r cidr; do
    [ -n "$cidr" ] && ufw allow from "$cidr" to any port 80,443 proto tcp comment 'Cloudflare' >/dev/null
  done <<< "$NEW_V4"
  while IFS= read -r cidr; do
    [ -n "$cidr" ] && ufw allow from "$cidr" to any port 80,443 proto tcp comment 'Cloudflare' >/dev/null
  done <<< "$NEW_V6"

elif command -v firewall-cmd >/dev/null 2>&1; then
  # --- firewalld (Rocky/RHEL) ---
  if [ -n "$OLD_V4_CONTENT" ]; then
    while IFS= read -r cidr; do
      if [ -n "$cidr" ]; then
        firewall-cmd --permanent --zone=public --remove-rich-rule="rule family=\"ipv4\" source address=\"$cidr\" port port=\"80\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
        firewall-cmd --permanent --zone=public --remove-rich-rule="rule family=\"ipv4\" source address=\"$cidr\" port port=\"443\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
      fi
    done <<< "$OLD_V4_CONTENT"
  fi
  if [ -n "$OLD_V6_CONTENT" ]; then
    while IFS= read -r cidr; do
      if [ -n "$cidr" ]; then
        firewall-cmd --permanent --zone=public --remove-rich-rule="rule family=\"ipv6\" source address=\"$cidr\" port port=\"80\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
        firewall-cmd --permanent --zone=public --remove-rich-rule="rule family=\"ipv6\" source address=\"$cidr\" port port=\"443\" protocol=\"tcp\" accept" >/dev/null 2>&1 || true
      fi
    done <<< "$OLD_V6_CONTENT"
  fi

  while IFS= read -r cidr; do
    if [ -n "$cidr" ]; then
      firewall-cmd --permanent --zone=public --add-rich-rule="rule family=\"ipv4\" source address=\"$cidr\" port port=\"80\" protocol=\"tcp\" accept" >/dev/null
      firewall-cmd --permanent --zone=public --add-rich-rule="rule family=\"ipv4\" source address=\"$cidr\" port port=\"443\" protocol=\"tcp\" accept" >/dev/null
    fi
  done <<< "$NEW_V4"
  while IFS= read -r cidr; do
    if [ -n "$cidr" ]; then
      firewall-cmd --permanent --zone=public --add-rich-rule="rule family=\"ipv6\" source address=\"$cidr\" port port=\"80\" protocol=\"tcp\" accept" >/dev/null
      firewall-cmd --permanent --zone=public --add-rich-rule="rule family=\"ipv6\" source address=\"$cidr\" port port=\"443\" protocol=\"tcp\" accept" >/dev/null
    fi
  done <<< "$NEW_V6"

  firewall-cmd --reload >/dev/null
else
  echo "Tidak ditemukan ufw maupun firewall-cmd. Tidak bisa update rule firewall." >&2
  exit 1
fi

echo "$NEW_V4" > "$OLD_V4"
echo "$NEW_V6" > "$OLD_V6"

echo "Rule firewall Cloudflare berhasil diperbarui ($(date '+%Y-%m-%d %H:%M:%S'))."

if [ -x /root/vps-init-helper/scripts/notify-telegram.sh ]; then
  /root/vps-init-helper/scripts/notify-telegram.sh "vps-init-helper: daftar IP Cloudflare berubah, rule firewall $(hostname) sudah diperbarui otomatis."
fi
CFREFRESH_SCRIPT_EOF

  chmod +x "$SCRIPTS_DIR/backup.sh" "$SCRIPTS_DIR/restore.sh" "$SCRIPTS_DIR/refresh-cloudflare-ips.sh"
}

# ============================================================
# Auto backup ke Google Drive (gdrive-backup.sh)
# ============================================================

write_gdrive_backup_script() {
  mkdir -p "$SCRIPTS_DIR"
  cat > "$SCRIPTS_DIR/gdrive-backup.sh" <<'GDRIVE_BACKUP_SCRIPT_EOF'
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
  if command -v apt-get >/dev/null 2>&1; then
    pkg_install gnupg curl tar unzip util-linux
  else
    pkg_install gnupg2 curl tar unzip util-linux
  fi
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
GDRIVE_BACKUP_SCRIPT_EOF
  chmod 700 "$SCRIPTS_DIR/gdrive-backup.sh"
}

setup_gdrive_backup() {
  log_step "Auto backup harian ke Google Drive (opsional)"
  write_gdrive_backup_script
  local ans
  read -rp "Aktifkan auto backup harian ke Google Drive sekarang? [y/N]: " ans
  if [[ ! "$ans" =~ ^[Yy]$ ]]; then
    log_info "Dilewati. Aktifkan kapan saja dengan: sudo $SCRIPTS_DIR/gdrive-backup.sh setup"
    return 0
  fi
  if "$SCRIPTS_DIR/gdrive-backup.sh" setup; then
    GDRIVE_BACKUP_ENABLED="yes"
    INSTALLED_ITEMS+=("Auto backup harian ke Google Drive (gdrive-backup.sh, cron /etc/cron.d/vps-init-helper-gdrive-backup)")
  else
    log_warn "Setup auto backup Google Drive gagal. Ulangi nanti: sudo $SCRIPTS_DIR/gdrive-backup.sh setup"
  fi
}

generate_report() {
  log_step "Membuat install-report.md"
  mkdir -p "$OUTPUT_DIR"
  {
    echo "# Install Report — vps-init-helper"
    echo
    echo "Tanggal: $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "Host: $(hostname)"
    echo "OS: $OS_ID $OS_VERSION_ID"
    echo
    echo "## Yang ter-install"
    echo
    local item
    for item in "${INSTALLED_ITEMS[@]}"; do
      echo "- $item"
    done
    echo
    echo "## Akun & akses"
    echo
    if [ -n "$NEW_USER" ]; then
      echo "- User sudo baru: \`$NEW_USER\`"
    else
      echo "- User sudo baru: (tidak dibuat — di-skip saat setup, pastikan sudah ada akses non-root+sudo lain)"
    fi
    echo "- SSH port saat ini: \`$SSH_PORT\` (belum diubah, password login SSH masih aktif — lihat security.md)"
    echo
    echo "## Audit keamanan & monitoring"
    echo
    echo "- Lynis hardening index: **$LYNIS_SCORE/100** (detail: \`$OUTPUT_DIR/lynis-report.txt\`)"
    echo "- Notifikasi Telegram: $( [ "$TELEGRAM_ENABLED" = "yes" ] && echo "aktif" || echo "tidak aktif" )"
    echo "- Monit (watchdog): $( [ "$MONIT_INSTALLED" = "yes" ] && echo "aktif" || echo "tidak diinstall" )"
    echo "- logwatch (ringkasan harian): $( [ "$LOGWATCH_INSTALLED" = "yes" ] && echo "aktif" || echo "tidak diinstall" )"
    echo "- AIDE (file integrity): $( [ "$AIDE_INSTALLED" = "yes" ] && echo "aktif" || echo "tidak diinstall" )"
    echo "- Auto backup Google Drive: $( [ "$GDRIVE_BACKUP_ENABLED" = "yes" ] && echo "aktif (cek: sudo $SCRIPTS_DIR/gdrive-backup.sh status)" || echo "tidak aktif (aktifkan: sudo $SCRIPTS_DIR/gdrive-backup.sh setup)" )"
    echo "- firewalld dibatasi ke IP Cloudflare saja (port 80/443): $( [ "$CF_IP_LOCK" = "yes" ] && echo "ya" || echo "tidak" )"
    echo "- SELinux: $(command_exists getenforce && getenforce || echo "tidak diketahui") (dibiarkan enforcing — jangan dimatikan)"
    echo
    echo "## Lokasi penting"
    echo
    echo "- Semua output helper ini: \`$OUTPUT_DIR\`"
    echo "- Script backup: \`$SCRIPTS_DIR/backup.sh\`"
    echo "- Script restore: \`$SCRIPTS_DIR/restore.sh\`"
    echo "- Panduan hardening keamanan: \`$SECURITY_FILE\`"
    echo "- Panduan migrasi server: \`$MIGRATION_FILE\`"
    echo "- Laporan client (untuk dikirim ke client): \`$OUTPUT_DIR/client-report.md\` / \`.html\`"
    echo
    echo "## Langkah selanjutnya"
    echo
    echo "1. Baca dan ikuti **$SECURITY_FILE** untuk hardening keamanan (SSH key-only, disable root login, dll)."
    echo "2. Simpan semua password database yang barusan kamu buat — script ini TIDAK menyimpannya di mana pun."
    echo "3. Kalau nanti pindah server, baca **$MIGRATION_FILE**."
  } > "$REPORT_FILE"
  log_info "Report tersimpan di $REPORT_FILE"
}

generate_security_md() {
  log_step "Membuat security.md"
  cat > "$SECURITY_FILE" <<EOF
# Panduan Hardening Keamanan — vps-init-helper (Rocky Linux 8)

Langkah-langkah di bawah ini **sengaja tidak dijalankan otomatis oleh setup.sh**
karena berisiko mengunci akses kamu sendiri ke server kalau ada kesalahan
(salah paste SSH key, port firewall belum sesuai, dll). Ikuti urutan ini,
dan JANGAN skip langkah verifikasi.

$( if [ -n "$NEW_USER" ]; then echo "User sudo yang dibuat: \`$NEW_USER\`"; else echo "**User sudo baru TIDAK dibuat** (pembuatan user di-skip saat setup)."; fi )
SSH port saat ini: \`$SSH_PORT\`

## 0. WAJIB: Verifikasi dulu sebelum lanjut

$( if [ -n "$NEW_USER" ]; then cat <<VERIFY_WITH_USER
Buka **terminal/sesi baru** (jangan tutup sesi root yang sedang jalan ini) dan
pastikan kamu bisa login sebagai user baru pakai SSH key:

\`\`\`
ssh -p $SSH_PORT $NEW_USER@<ip-server>
\`\`\`

Kalau berhasil login TANPA diminta password, lanjut ke langkah 1.
Kalau gagal, JANGAN lanjutkan — perbaiki dulu \`/home/$NEW_USER/.ssh/authorized_keys\`
lewat sesi root yang masih terbuka.
VERIFY_WITH_USER
else cat <<VERIFY_NO_USER
Kamu memilih SKIP pembuatan user baru saat setup, jadi setup-rocky8.sh TIDAK
membuatkan akses non-root untukmu. Sebelum lanjut ke langkah 1 (disable
password/root login SSH), pastikan dulu salah satu dari ini SUDAH ADA dan
SUDAH DITES BERHASIL dari sesi terpisah:

- User non-root lain di server ini dengan SSH key + akses sudo/wheel, ATAU
- Mekanisme akses lain di luar SSH (misal console/VNC dari provider VPS)

**Kalau tidak ada satupun dari itu, JANGAN lanjutkan ke langkah 1** — kamu
akan terkunci total dari server ini begitu password/root login SSH dimatikan.
VERIFY_NO_USER
fi )

## 1. Disable login SSH via password (wajib SSH key)

Edit \`/etc/ssh/sshd_config\`:

\`\`\`
PasswordAuthentication no
PermitRootLogin no
\`\`\`

Lalu:

\`\`\`
sudo systemctl restart sshd
\`\`\`

Setelah ini root TIDAK BISA login via SSH sama sekali (baik password maupun
key) — $( [ -n "$NEW_USER" ] && echo "semua akses lewat user \`$NEW_USER\` + \`sudo\`." || echo "pastikan akses non-root+sudo alternatifmu (lihat langkah 0) sudah teruji." )

## 2. (Opsional tapi direkomendasikan) Ganti port SSH default

Mengurangi noise dari bot yang scan port 22. Di Rocky/RHEL, SELinux akan
**menolak sshd bind ke port baru** kecuali port itu dilabeli dulu — beda
dengan Debian/Ubuntu. WAJIB jalankan \`semanage\` ini SEBELUM restart sshd:

\`\`\`
sudo semanage port -a -t ssh_port_t -p tcp <port-baru>
\`\`\`

(paket \`policycoreutils-python-utils\` yang menyediakan \`semanage\` sudah
terinstall oleh setup-rocky8.sh). Baru edit \`/etc/ssh/sshd_config\`:

\`\`\`
Port <port-baru>
\`\`\`

Lalu buka port baru di firewalld SEBELUM restart SSH (supaya tidak ter-lockout):

\`\`\`
sudo firewall-cmd --permanent --add-port=<port-baru>/tcp
sudo firewall-cmd --reload
sudo systemctl restart sshd
\`\`\`

Verifikasi login pakai port baru dari sesi terpisah dulu, baru:

\`\`\`
sudo firewall-cmd --permanent --remove-service=ssh
sudo firewall-cmd --permanent --remove-port=$SSH_PORT/tcp 2>/dev/null || true
sudo firewall-cmd --reload
\`\`\`

## 3. Batasi akses database ke localhost saja

Database yang di-install setup-rocky8.sh secara default sudah dipaksa listen
di \`127.0.0.1\` saja. Kalau kamu memang butuh akses remote ke database, baru:

- **MariaDB**: edit \`bind-address\` di \`/etc/my.cnf.d/mariadb-server.cnf\`,
  lalu buka port dengan \`sudo firewall-cmd --permanent --add-rich-rule='rule family="ipv4" source address="<ip-trusted>" port port="3306" protocol="tcp" accept'\`
  (JANGAN buka ke semua IP).
- **PostgreSQL**: edit \`listen_addresses\` di \`/var/lib/pgsql/data/postgresql.conf\`
  dan tambahkan rule di \`/var/lib/pgsql/data/pg_hba.conf\`, lalu buka port
  serupa dengan firewalld dibatasi IP tertentu.
- **MongoDB**: edit \`bindIp\` di \`/etc/mongod.conf\`, buka port serupa dengan
  firewalld dibatasi IP tertentu.
- **Redis**: sudah bind ke \`127.0.0.1\` secara default (paket redis), tidak
  perlu diubah kecuali memang butuh akses remote — kalau begitu, edit \`bind\`
  di \`/etc/redis/redis.conf\` (atau \`/etc/redis.conf\`), lalu buka port serupa
  dengan firewalld dibatasi IP tertentu.
- **MinIO**: API dan Console hanya listen di \`127.0.0.1\`. Kalau butuh akses
  dari luar, taruh nginx reverse proxy + TLS di depannya.

Kalau semua aplikasi kamu jalan di server yang sama (akses via localhost),
biarkan default ini — jangan buka port DB/MinIO ke publik sama sekali.

## 4. Review firewalld, fail2ban & SELinux

\`\`\`
sudo firewall-cmd --list-all
sudo fail2ban-client status sshd
sudo getenforce
\`\`\`

Pastikan hanya port yang benar-benar perlu yang muncul di \`firewall-cmd --list-all\`,
dan SELinux tetap \`Enforcing\` (JANGAN di-set ke \`permissive\`/\`disabled\` — kalau
ada masalah "permission denied" yang aneh dari service tertentu, cari tahu dulu
lewat \`sudo ausearch -m avc -ts recent\` dan perbaiki policy-nya, bukan matikan
SELinux-nya).

## 5. Cek dnf-automatic aktif

\`\`\`
sudo systemctl status dnf-automatic.timer
cat /etc/dnf/automatic.conf | grep apply_updates
\`\`\`

## 6. Kalau server ini menghadap publik dengan domain

- Pasang SSL lewat Let's Encrypt: \`sudo dnf install -y certbot python3-certbot-nginx\`
  lalu \`sudo certbot --nginx -d domain-kamu.com\`.
- Pastikan config nginx untuk tiap site tidak expose \`server_tokens\` versi nginx
  (\`server_tokens off;\` di \`/etc/nginx/nginx.conf\`).

## 7. Kalau domain di belakang Cloudflare (rekomendasi kalau kamu selalu pakai Cloudflare)

- Set mode SSL/TLS di dashboard Cloudflare ke **Full (Strict)** — bukan
  "Flexible" (Flexible membuat koneksi Cloudflare↔origin server TIDAK
  terenkripsi, meskipun visitor↔Cloudflare terlihat aman).
- Untuk Full (Strict), origin server butuh sertifikat valid. Dua opsi:
  - **Cloudflare Origin CA certificate** (gratis, valid 15 tahun): dashboard
    Cloudflare > SSL/TLS > Origin Server > Create Certificate, lalu pasang
    hasilnya ke nginx (\`ssl_certificate\` / \`ssl_certificate_key\`).
  - Atau tetap pakai Let's Encrypt certbot seperti poin 6 — keduanya valid
    untuk mode Full (Strict).
$( [ "$CF_IP_LOCK" = "yes" ] && cat <<'CFNOTE'
- firewalld di server ini SUDAH dibatasi hanya menerima port 80/443 dari IP
  resmi Cloudflare (diaktifkan saat setup). Origin server tidak bisa diakses
  langsung lewat IP asli untuk trafik web.
CFNOTE
)
$( [ "$CF_IP_LOCK" != "yes" ] && cat <<'CFNOTE2'
- Port 80/443 di server ini MASIH terbuka untuk semua IP (bukan hanya
  Cloudflare). Kalau mau membatasi supaya origin server tidak bisa diserang
  langsung (bypass Cloudflare), jalankan ulang setup.sh dan pilih "Ya" saat
  ditanya soal pembatasan IP Cloudflare, atau terapkan manual dengan
  mengambil https://www.cloudflare.com/ips-v4 dan ips-v6 lalu buat
  firewalld rich-rule untuk tiap range.
CFNOTE2
)

## 8. Monitoring & notifikasi yang sudah aktif di server ini

$( [ "$TELEGRAM_ENABLED" = "yes" ] && echo "- Notifikasi Telegram AKTIF — fail2ban, Monit, logwatch, AIDE akan kirim alert ke chat yang kamu daftarkan." || echo "- Notifikasi Telegram TIDAK aktif — modul monitoring di bawah ini (kalau ada) hanya mencatat ke log lokal, tidak mengirim alert eksternal." )
$( [ "$MONIT_INSTALLED" = "yes" ] && echo "- Monit aktif — cek status: \`sudo monit status\` (butuh login lokal, web UI hanya di localhost:2812)." )
$( [ "$LOGWATCH_INSTALLED" = "yes" ] && echo "- logwatch aktif — laporan harian tersimpan di \`$OUTPUT_DIR/logs/\`." )
$( [ "$AIDE_INSTALLED" = "yes" ] && echo "- AIDE aktif — baseline file integrity sudah dibuat. Kalau kamu SENGAJA mengubah file sistem (upgrade, config baru), jalankan \`sudo aide --init\` ulang dan salin hasilnya ke \`/var/lib/aide/aide.db.gz\` supaya baseline tidak terus memicu alert palsu." )

## 9. Audit keamanan berkala dengan Lynis

Lynis sudah dijalankan sekali saat setup (hardening index: lihat
\`install-report.md\`). Jalankan ulang kapan saja untuk memantau progres:

\`\`\`
sudo lynis audit system
\`\`\`

Bandingkan skor dari waktu ke waktu — target realistis adalah peningkatan
bertahap, bukan skor sempurna dalam sekali jalan.

---

Setelah semua langkah di atas selesai, VPS ini sudah dalam kondisi hardened.
Simpan file ini sebagai referensi — file yang sama juga akan ditulis ulang
kalau kamu jalankan setup.sh lagi di VPS baru saat migrasi.
EOF
  log_info "Panduan keamanan tersimpan di $SECURITY_FILE"
}

generate_migration_md() {
  log_step "Membuat migration.md"
  cat > "$MIGRATION_FILE" <<'EOF'
# Panduan Migrasi Server — vps-init-helper

Cara pindah dari VPS lama ke VPS baru tanpa kehilangan data.

## Ringkasan alur

```
[VPS LAMA]                          [VPS BARU]
scripts/backup.sh   --archive.tar.gz-->  scp   --> setup.sh  --> scripts/restore.sh archive.tar.gz
```

## Langkah detail

### 1. Di VPS lama — buat backup

```
sudo /root/vps-init-helper/scripts/backup.sh
```

Ini akan mendump semua database yang terinstall (MySQL/MariaDB, PostgreSQL,
MongoDB — sesuai yang benar-benar aktif), meng-archive config nginx dan
konfigurasi notifikasi Telegram (`telegram.conf`, kalau ada), mengumpulkan
file docker-compose yang ditemukan, lalu mengenkripsi semuanya (AES-256 via
GPG) menjadi satu file:

```
/root/vps-init-helper/backups/vps-backup-<timestamp>.tar.gz.gpg
```

Kamu akan diminta membuat **passphrase enkripsi** saat backup dibuat —
**catat passphrase ini di password manager**, karena tanpa itu backup tidak
bisa di-restore sama sekali, dan script tidak menyimpannya di mana pun.

`backup.sh`/`restore.sh` sendiri tidak bergantung pada OS tertentu (cuma
memanggil `mysqldump`/`pg_dumpall`/`mongodump` kalau ada), jadi tetap bisa
dipakai untuk migrasi dari VPS Debian/Ubuntu ke Rocky atau sebaliknya, selama
engine database yang sama tersedia di server tujuan.

**Catatan MinIO:** data objek MinIO (`/var/lib/minio/data`) TIDAK ikut di
dalam archive backup.sh (bisa sangat besar, tidak cocok untuk dump SQL biasa).
Migrasikan data MinIO terpisah, misalnya dengan `mc mirror` (MinIO Client)
dari server lama ke server baru setelah MinIO di server baru aktif.

### 2. Pindahkan archive ke VPS baru

```
scp /root/vps-init-helper/backups/vps-backup-<timestamp>.tar.gz.gpg root@<ip-vps-baru>:/root/
```

### 3. Di VPS baru — jalankan setup.sh

Jalankan `setup.sh` yang sama seperti pertama kali dulu. Script ini akan
mendeteksi OS VPS baru secara otomatis (Debian/Ubuntu atau Rocky Linux 8) dan
menjalankan alur instalasi yang sesuai — kamu tidak perlu memilih manual:

```
sudo bash setup.sh
```

Saat diminta memilih database, pilih database YANG SAMA dengan yang dipakai
di VPS lama (cek `install-report.md` di VPS lama kalau lupa).

### 4. Di VPS baru — restore data

```
sudo /root/vps-init-helper/scripts/restore.sh /root/vps-backup-<timestamp>.tar.gz.gpg
```

Kamu akan diminta passphrase yang dibuat saat backup. Ini akan restore semua
database dump, config nginx, dan `telegram.conf` (kalau ada, supaya
notifikasi tetap jalan dengan bot/chat yang sama). Kalau ada file
docker-compose di dalam backup, script TIDAK menaruhnya otomatis (untuk
menghindari overwrite yang tidak diinginkan) — cek pesan di akhir restore.sh
untuk lokasi filenya, lalu pindahkan manual ke tempat yang sesuai dan jalankan
`docker compose up -d`.

**Catatan penting:** baseline AIDE dan laporan Lynis TIDAK ikut ter-backup/restore
— keduanya harus dibuat ulang di server baru (state filesystem berbeda). Kalau
kamu pakai AIDE/Lynis, jalankan modulnya lagi lewat `setup.sh` di server baru
(sudah otomatis kalau kamu jalankan ulang setup.sh dan pilih "Ya" pada modul
yang bersangkutan).

### 5. Verifikasi

- `systemctl status nginx mariadb mysql postgresql mongod docker` (sesuai yang di-install)
- Test akses aplikasi kamu lewat browser/curl
- Cek `pm2 list` sebagai user sudo (bukan root) untuk lihat apakah proses Node
  perlu di-deploy ulang (backup.sh tidak menyalin source code aplikasi, hanya
  database & config — deploy ulang source code seperti biasa, misalnya lewat
  git pull + pm2 restart)

### 6. Ulangi hardening

Ikuti `/root/vps-init-helper/security.md` di VPS baru dari awal — hardening
tidak ikut ter-backup/restore (SSH key & firewall rules bersifat per-server).

### 7. Setelah yakin semua jalan normal

Baru matikan/hapus VPS lama. Jangan buru-buru — biarkan VPS lama tetap hidup
beberapa hari sebagai fallback sampai kamu yakin VPS baru stabil.
EOF
  log_info "Panduan migrasi tersimpan di $MIGRATION_FILE"
}

generate_client_report() {
  log_step "Membuat client-report.md dan client-report.html"

  local db_list=""
  local db
  for db in "${SELECTED_DBS[@]}"; do
    case "$db" in
      mysql) db_list="${db_list}- MySQL/MariaDB
" ;;
      postgresql) db_list="${db_list}- PostgreSQL
" ;;
      mongodb) db_list="${db_list}- MongoDB
" ;;
      minio) db_list="${db_list}- MinIO (Object Storage, S3-compatible, AGPLv3)
" ;;
      redis) db_list="${db_list}- Redis
" ;;
    esac
  done
  [ -z "$db_list" ] && db_list="Tidak ada database yang diinstall pada server ini."

  local title="Laporan Setup & Keamanan Server"
  [ -n "$CLIENT_NAME" ] && title="Laporan Setup & Keamanan Server — $CLIENT_NAME"

  {
    echo "# $title"
    echo
    echo "**Tanggal:** $(date '+%d %B %Y')  "
    echo "**Server:** \`$(hostname)\`  "
    [ -n "$CLIENT_NAME" ] && echo "**Client/Project:** $CLIENT_NAME  "
    echo
    echo "## Ringkasan"
    echo
    echo "Server ini telah disiapkan dan diamankan mengikuti praktik hardening"
    echo "standar industri untuk lingkungan production, mencakup pengerasan akses,"
    echo "firewall, deteksi intrusi, monitoring otomatis, dan backup terenkripsi."
    echo
    echo "## Skor Audit Keamanan"
    echo
    echo "**Hardening Index (Lynis): $LYNIS_SCORE / 100**"
    echo
    echo "Lynis adalah tool audit keamanan open-source yang mengukur konfigurasi"
    echo "server terhadap praktik terbaik industri (mengacu pada prinsip CIS"
    echo "Benchmark). Skor ini adalah baseline hari ini — direkomendasikan untuk"
    echo "diperiksa ulang secara berkala."
    echo
    echo "## Yang Sudah Diterapkan"
    echo
    echo "### Akses & Autentikasi"
    echo "- Login SSH menggunakan kunci kriptografi (SSH key), bukan password"
    echo "- Akses langsung sebagai root dinonaktifkan setelah verifikasi akun administratif baru"
    echo "- Firewall (firewalld) aktif dengan kebijakan default menolak semua koneksi masuk kecuali yang diizinkan eksplisit"
    echo "- SELinux aktif (enforcing) sebagai lapisan pertahanan tambahan di level kernel"
    if [ "$CF_IP_LOCK" = "yes" ]; then
      echo "- Akses web (port 80/443) dibatasi hanya melalui jaringan Cloudflare, origin server tidak bisa diakses langsung"
    fi
    echo
    echo "### Deteksi & Pencegahan Intrusi"
    echo "- fail2ban aktif, otomatis memblokir alamat IP yang melakukan percobaan login berulang kali gagal"
    if [ "$AIDE_INSTALLED" = "yes" ]; then
      echo "- AIDE (File Integrity Monitoring) aktif, mendeteksi perubahan file sistem yang tidak sah"
    fi
    echo
    echo "### Monitoring & Notifikasi"
    if [ "$MONIT_INSTALLED" = "yes" ]; then
      echo "- Monit aktif, otomatis merestart service kritikal (web server, database, dll) jika berhenti bekerja"
    fi
    if [ "$TELEGRAM_ENABLED" = "yes" ]; then
      echo "- Notifikasi real-time ke Telegram untuk kejadian keamanan (percobaan intrusi, service down, dll)"
    fi
    if [ "$LOGWATCH_INSTALLED" = "yes" ]; then
      echo "- Ringkasan aktivitas log dikirim setiap hari"
    fi
    if [ "$MONIT_INSTALLED" != "yes" ] && [ "$TELEGRAM_ENABLED" != "yes" ] && [ "$LOGWATCH_INSTALLED" != "yes" ]; then
      echo "- (Tidak ada modul monitoring tambahan yang diaktifkan pada server ini)"
    fi
    echo
    echo "### Backup & Disaster Recovery"
    echo "- Prosedur backup database terenkripsi (AES-256) siap dipakai kapan saja"
    echo "- Prosedur migrasi terdokumentasi untuk pemulihan cepat ke server baru bila diperlukan"
    echo
    echo "## Database Terinstall"
    echo
    echo "$db_list"
    echo "## Rekomendasi Selanjutnya"
    echo
    echo "- Pasang sertifikat SSL/TLS untuk domain yang digunakan (Let's Encrypt atau Cloudflare Origin Certificate, disarankan mode Cloudflare \"Full (Strict)\")"
    echo "- Jadwalkan review skor Lynis secara berkala untuk memastikan tingkat keamanan terus meningkat"
    echo "- Pastikan kredensial database disimpan di password manager tim, bukan dokumen biasa"
    echo "- Jadwalkan backup rutin (mingguan/harian sesuai kebutuhan) menggunakan \`backup.sh\`"
    echo
    echo "---"
    echo "*Laporan ini dibuat otomatis oleh vps-init-helper pada $(date '+%d %B %Y, %H:%M %Z').*"
  } > "$OUTPUT_DIR/client-report.md"

  generate_client_report_html "$title"

  log_info "Laporan client tersimpan di $OUTPUT_DIR/client-report.md dan client-report.html"
}

generate_client_report_html() {
  local title="$1"
  local title_html="${title//&/&amp;}"
  title_html="${title_html//</&lt;}"
  title_html="${title_html//>/&gt;}"
  title_html="${title_html//\"/&quot;}"
  title_html="${title_html//\'/&#39;}"
  local db_items=""
  local db
  for db in "${SELECTED_DBS[@]}"; do
    case "$db" in
      mysql) db_items="${db_items}<li>MySQL/MariaDB</li>" ;;
      postgresql) db_items="${db_items}<li>PostgreSQL</li>" ;;
      mongodb) db_items="${db_items}<li>MongoDB</li>" ;;
      minio) db_items="${db_items}<li>MinIO (Object Storage, S3-compatible, AGPLv3)</li>" ;;
      redis) db_items="${db_items}<li>Redis</li>" ;;
    esac
  done
  [ -z "$db_items" ] && db_items="<li>Tidak ada database yang diinstall pada server ini</li>"

  local score_color="#16a34a"
  if [ "$LYNIS_SCORE" != "N/A" ]; then
    if [ "$LYNIS_SCORE" -lt 50 ] 2>/dev/null; then
      score_color="#dc2626"
    elif [ "$LYNIS_SCORE" -lt 75 ] 2>/dev/null; then
      score_color="#d97706"
    fi
  fi

  cat > "$OUTPUT_DIR/client-report.html" <<HTML_EOF
<!doctype html>
<html lang="id">
<head>
<meta charset="utf-8">
<title>${title_html}</title>
<style>
  body { font-family: -apple-system, "Segoe UI", Roboto, Helvetica, Arial, sans-serif; max-width: 800px; margin: 40px auto; padding: 0 20px; color: #1f2937; line-height: 1.6; }
  h1 { font-size: 1.6rem; border-bottom: 3px solid #2563eb; padding-bottom: 10px; }
  h2 { font-size: 1.2rem; color: #2563eb; margin-top: 2rem; }
  h3 { font-size: 1rem; margin-top: 1.5rem; }
  .meta { color: #6b7280; font-size: 0.9rem; margin-bottom: 2rem; }
  .score-badge { display: inline-block; font-size: 2rem; font-weight: bold; color: ${score_color}; }
  .score-box { background: #f3f4f6; border-radius: 8px; padding: 20px; margin: 1rem 0; }
  ul { padding-left: 1.4rem; }
  li { margin-bottom: 0.4rem; }
  footer { margin-top: 3rem; font-size: 0.8rem; color: #9ca3af; border-top: 1px solid #e5e7eb; padding-top: 1rem; }
  @media print { body { margin: 0; } }
</style>
</head>
<body>
<h1>${title_html}</h1>
<div class="meta">
  Tanggal: $(date '+%d %B %Y')<br>
  Server: <code>$(hostname)</code>
</div>

<h2>Ringkasan</h2>
<p>Server ini telah disiapkan dan diamankan mengikuti praktik hardening standar industri
untuk lingkungan production, mencakup pengerasan akses, firewall, deteksi intrusi,
monitoring otomatis, dan backup terenkripsi.</p>

<h2>Skor Audit Keamanan</h2>
<div class="score-box">
  <span class="score-badge">${LYNIS_SCORE}/100</span><br>
  <span>Hardening Index (Lynis)</span>
</div>
<p>Lynis adalah tool audit keamanan open-source yang mengukur konfigurasi server
terhadap praktik terbaik industri (mengacu pada prinsip CIS Benchmark). Skor ini
adalah baseline hari ini — direkomendasikan untuk diperiksa ulang secara berkala.</p>

<h2>Yang Sudah Diterapkan</h2>

<h3>Akses &amp; Autentikasi</h3>
<ul>
  <li>Login SSH menggunakan kunci kriptografi (SSH key), bukan password</li>
  <li>Akses langsung sebagai root dinonaktifkan setelah verifikasi akun administratif baru</li>
  <li>Firewall (firewalld) aktif dengan kebijakan default menolak semua koneksi masuk kecuali yang diizinkan eksplisit</li>
  <li>SELinux aktif (enforcing) sebagai lapisan pertahanan tambahan di level kernel</li>
  $( [ "$CF_IP_LOCK" = "yes" ] && echo "<li>Akses web (port 80/443) dibatasi hanya melalui jaringan Cloudflare, origin server tidak bisa diakses langsung</li>" )
</ul>

<h3>Deteksi &amp; Pencegahan Intrusi</h3>
<ul>
  <li>fail2ban aktif, otomatis memblokir alamat IP yang melakukan percobaan login berulang kali gagal</li>
  $( [ "$AIDE_INSTALLED" = "yes" ] && echo "<li>AIDE (File Integrity Monitoring) aktif, mendeteksi perubahan file sistem yang tidak sah</li>" )
</ul>

<h3>Monitoring &amp; Notifikasi</h3>
<ul>
  $( [ "$MONIT_INSTALLED" = "yes" ] && echo "<li>Monit aktif, otomatis merestart service kritikal jika berhenti bekerja</li>" )
  $( [ "$TELEGRAM_ENABLED" = "yes" ] && echo "<li>Notifikasi real-time ke Telegram untuk kejadian keamanan</li>" )
  $( [ "$LOGWATCH_INSTALLED" = "yes" ] && echo "<li>Ringkasan aktivitas log dikirim setiap hari</li>" )
  $( [ "$MONIT_INSTALLED" != "yes" ] && [ "$TELEGRAM_ENABLED" != "yes" ] && [ "$LOGWATCH_INSTALLED" != "yes" ] && echo "<li>(Tidak ada modul monitoring tambahan yang diaktifkan pada server ini)</li>" )
</ul>

<h3>Backup &amp; Disaster Recovery</h3>
<ul>
  <li>Prosedur backup database terenkripsi (AES-256) siap dipakai kapan saja</li>
  <li>Prosedur migrasi terdokumentasi untuk pemulihan cepat ke server baru bila diperlukan</li>
</ul>

<h2>Database Terinstall</h2>
<ul>
${db_items}
</ul>

<h2>Rekomendasi Selanjutnya</h2>
<ul>
  <li>Pasang sertifikat SSL/TLS untuk domain yang digunakan (Let's Encrypt atau Cloudflare Origin Certificate, disarankan mode Cloudflare "Full (Strict)")</li>
  <li>Jadwalkan review skor Lynis secara berkala untuk memastikan tingkat keamanan terus meningkat</li>
  <li>Pastikan kredensial database disimpan di password manager tim, bukan dokumen biasa</li>
  <li>Jadwalkan backup rutin menggunakan backup.sh</li>
</ul>

<footer>
  Laporan ini dibuat otomatis oleh vps-init-helper pada $(date '+%d %B %Y, %H:%M %Z').
</footer>
</body>
</html>
HTML_EOF
}

print_summary() {
  echo -e "\n${COLOR_STEP}============================================================${COLOR_RESET}"
  echo -e "${COLOR_INFO} Setup selesai!${COLOR_RESET}"
  echo -e "${COLOR_STEP}============================================================${COLOR_RESET}"
  echo "Lynis hardening index: $LYNIS_SCORE/100"
  echo
  echo "Baca laporan lengkap: $REPORT_FILE"
  echo "WAJIB baca sebelum lanjut pakai server ini: $SECURITY_FILE"
  echo "Kalau nanti migrasi server: $MIGRATION_FILE"
  echo "Laporan untuk client: $OUTPUT_DIR/client-report.md (atau .html untuk versi rapi)"
  echo
  if [ -n "$NEW_USER" ]; then
    echo "User sudo baru: $NEW_USER"
    echo "Test login SEKARANG dari sesi terminal terpisah sebelum menutup sesi ini:"
    echo "  ssh -p $SSH_PORT $NEW_USER@<ip-server-ini>"
  else
    echo "User sudo baru: (tidak dibuat, di-skip saat setup)"
    echo "PENTING: pastikan kamu sudah punya akses non-root+sudo lain yang teruji sebelum mengikuti security.md (disable password/root login SSH)."
  fi
}

# ============================================================
# Main
# ============================================================

# ============================================================
# Mode setup: full atau partial (pilih modul)
# ============================================================

MODULE_KEYS=(system user telegram firewall fail2ban nginx databases docker node tools monitoring gdrive lynis reports)

module_label() {
  case "$1" in
    system)     echo "Sistem dasar: hostname, timezone, update paket, swap" ;;
    user)       echo "User sudo baru + SSH key" ;;
    telegram)   echo "Notifikasi Telegram" ;;
    firewall)   echo "Firewall + opsi kunci port 80/443 ke IP Cloudflare" ;;
    fail2ban)   echo "fail2ban (proteksi brute-force SSH)" ;;
    nginx)      echo "nginx" ;;
    databases)  echo "Database & storage: MySQL/MariaDB, PostgreSQL, MongoDB, Redis, MinIO" ;;
    docker)     echo "Docker + Docker Compose" ;;
    node)       echo "nvm + Node.js LTS + PM2 (butuh user non-root)" ;;
    tools)      echo "Tools tambahan: htop, tmux, ncdu, net-tools, unattended-upgrades" ;;
    monitoring) echo "Monitoring: Monit, logwatch, AIDE" ;;
    gdrive)     echo "Auto backup harian ke Google Drive" ;;
    lynis)      echo "Audit keamanan Lynis" ;;
    reports)    echo "Laporan: install-report, security.md, migration.md, client-report" ;;
  esac
}

is_valid_module() {
  local key
  for key in "${MODULE_KEYS[@]}"; do
    [ "$key" = "$1" ] && return 0
  done
  return 1
}

module_selected() {
  [ "$SETUP_MODE" = "full" ] && return 0
  local key
  for key in "${SELECTED_MODULES[@]}"; do
    [ "$key" = "$1" ] && return 0
  done
  return 1
}

usage_setup() {
  echo "Usage: sudo bash setup.sh [--full | --only=modul1,modul2]"
  echo "Tanpa argumen, mode dipilih lewat menu. Modul: ${MODULE_KEYS[*]}"
}

# --full / --only=a,b melewati menu, berguna untuk menjalankan ulang modul
# tertentu di server yang sudah berjalan.
parse_args() {
  local arg key
  for arg in "$@"; do
    case "$arg" in
      --full) SETUP_MODE="full" ;;
      --only=*)
        SETUP_MODE="partial"
        IFS=',' read -ra SELECTED_MODULES <<< "${arg#--only=}"
        for key in "${SELECTED_MODULES[@]}"; do
          is_valid_module "$key" || { log_error "Modul '$key' tidak dikenal."; usage_setup; exit 1; }
        done
        [ "${#SELECTED_MODULES[@]}" -gt 0 ] || { log_error "--only butuh minimal satu modul."; usage_setup; exit 1; }
        ;;
      -h|--help) usage_setup; exit 0 ;;
      *) log_error "Argumen tidak dikenal: $arg"; usage_setup; exit 1 ;;
    esac
  done
}

select_modules() {
  local i=1 key input number is_valid
  echo
  for key in "${MODULE_KEYS[@]}"; do
    printf '  %2d) %s\n' "$i" "$(module_label "$key")"
    i=$((i + 1))
  done
  while true; do
    read -rp "Nomor modul, pisahkan spasi atau koma (contoh: 7 12): " input
    SELECTED_MODULES=()
    is_valid="yes"
    for number in ${input//,/ }; do
      if [[ "$number" =~ ^[0-9]+$ ]] && [ "$number" -ge 1 ] && [ "$number" -le "${#MODULE_KEYS[@]}" ]; then
        SELECTED_MODULES+=("${MODULE_KEYS[$((number - 1))]}")
      else
        log_warn "Nomor '$number' tidak valid."
        is_valid="no"
      fi
    done
    if [ "$is_valid" = "yes" ] && [ "${#SELECTED_MODULES[@]}" -gt 0 ]; then
      break
    fi
    log_warn "Pilih minimal satu nomor yang valid."
  done
}

choose_setup_mode() {
  [ -z "$SETUP_MODE" ] || return 0
  log_step "Mode setup"
  echo "  1) Full    — semua langkah step-by-step (untuk VPS baru)"
  echo "  2) Partial — pilih modul tertentu saja (untuk server yang sudah berjalan)"
  local ans
  read -rp "Pilih [1/2] (default 1): " ans
  case "${ans:-1}" in
    1) SETUP_MODE="full" ;;
    2) SETUP_MODE="partial"; select_modules ;;
    *) log_warn "Pilihan tidak dikenal, memakai mode Full."; SETUP_MODE="full" ;;
  esac
}

# Mode partial melewati langkah user/Telegram, jadi hasil setup sebelumnya
# dibaca ulang supaya modul lain (Node/PM2, Docker, Monit) tetap memakainya.
load_previous_state() {
  if [ -z "$NEW_USER" ] && [ -f "$STATE_DIR/user_created.done" ]; then
    NEW_USER="$(cat "$STATE_DIR/user_created.done")"
  fi
  if [ -f "$OUTPUT_DIR/telegram.conf" ] && [ -x "$SCRIPTS_DIR/notify-telegram.sh" ]; then
    TELEGRAM_ENABLED="yes"
  fi
}

print_partial_summary() {
  echo -e "\n${COLOR_STEP}============================================================${COLOR_RESET}"
  echo -e "${COLOR_INFO} Setup partial selesai: ${SELECTED_MODULES[*]}${COLOR_RESET}"
  echo -e "${COLOR_STEP}============================================================${COLOR_RESET}"
  local item
  for item in "${INSTALLED_ITEMS[@]}"; do
    echo "- $item"
  done
  echo
  echo "Laporan lama di $OUTPUT_DIR tidak diubah. Jalankan modul 'reports' untuk memperbaruinya."
}

run_selected_modules() {
  if module_selected reports; then ask_client_info; fi
  if [ "$SETUP_MODE" = "partial" ] && ! module_selected system; then refresh_package_index; fi
  if module_selected system; then
    configure_hostname_timezone
    system_update
    setup_swap
  fi
  if module_selected user; then create_new_user; fi
  if module_selected telegram; then setup_telegram_alerts; fi
  if module_selected firewall; then setup_firewall; fi
  if module_selected fail2ban; then setup_fail2ban; fi
  if module_selected nginx; then install_nginx; fi
  if module_selected databases; then select_and_install_databases; fi
  if module_selected docker && ! install_docker; then
    log_warn "Docker tidak ter-install. Kamu bisa coba install manual nanti."
  fi
  if module_selected node && ! install_node_pm2; then
    log_warn "Node.js/PM2 tidak ter-install. Kamu bisa coba install manual nanti."
  fi
  if module_selected tools; then install_misc_tools; fi
  if module_selected monitoring; then
    install_monit
    install_logwatch
    install_aide
  fi
  # Selalu ditulis: dipakai cron refresh IP Cloudflare dan untuk migrasi.
  write_helper_scripts
  if module_selected gdrive; then setup_gdrive_backup; fi
  if module_selected lynis; then install_lynis; fi
  if module_selected reports; then
    generate_report
    generate_security_md
    generate_migration_md
    generate_client_report
  fi
}

refresh_package_index() {
  log_step "Memperbarui metadata paket (dnf makecache)"
  dnf makecache -y > /dev/null || log_warn "dnf makecache gagal, lanjut."
}

main() {
  require_root
  guard_os_family
  parse_args "$@"
  print_banner

  mkdir -p "$OUTPUT_DIR" "$STATE_DIR" "$SCRIPTS_DIR"

  load_previous_state
  choose_setup_mode
  run_selected_modules
  if [ "$SETUP_MODE" = "full" ]; then
    print_summary
  else
    print_partial_summary
  fi
}

main "$@"
