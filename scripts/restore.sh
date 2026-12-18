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
