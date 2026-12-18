#!/usr/bin/env bash
# Dijalankan di dalam container oleh gdrive-backup.test.sh.
set -uo pipefail

PASS=0; FAILED=0
ok()  { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAILED=$((FAILED + 1)); }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

echo "== Persiapan container"
apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  postgresql rclone gnupg curl util-linux cron sudo >/dev/null || { echo "apt gagal"; exit 1; }
service postgresql start >/dev/null
runuser -u postgres -- psql -qc "CREATE DATABASE appdb;"
runuser -u postgres -- psql -qd appdb -c "CREATE TABLE t(v text); INSERT INTO t VALUES ('baris-uji-123');"
mkdir -p /srv/app/a /srv/app/b && echo "SECRET=a" > /srv/app/a/.env && echo "SECRET=b" > /srv/app/b/.env

install -D -m 700 /repo/scripts/gdrive-backup.sh /root/vps-init-helper/scripts/gdrive-backup.sh
install -m 700 /repo/scripts/restore.sh /root/restore.sh
SCRIPT=/root/vps-init-helper/scripts/gdrive-backup.sh
CONF=/root/vps-init-helper/gdrive-backup.conf
DRIVE=/srv/drive/vps
rclone config create fake local >/dev/null
TEST_PASSPHRASE="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
printf '%s' "$TEST_PASSPHRASE" > /root/vps-init-helper/backup-passphrase && chmod 600 /root/vps-init-helper/backup-passphrase

write_conf() {
  cat > "$CONF" <<CONF
RCLONE_REMOTE=fake:$DRIVE
BACKUP_POSTGRES=yes
EXTRA_PATHS=/srv/app/\*/.env
ASSETS_ENABLED=yes
MINIO_ENDPOINT=http://$MINIO_HOST:9000
MINIO_ACCESS_KEY=$TEST_MINIO_USER
MINIO_SECRET_KEY=$TEST_MINIO_SECRET
MINIO_BUCKETS=kbp-assets
$1
CONF
  chmod 600 "$CONF"
}
decrypt() { gpg --batch -q --pinentry-mode loopback --passphrase "$TEST_PASSPHRASE" -d "$1" | tar -xzf - -C "$2"; }

echo "== 1. Backup harian"
write_conf ""
VIH_TODAY_DOW=3 VIH_TODAY_DOM=15 "$SCRIPT" run > /tmp/run1.log 2>&1
check "run sukses" test $? -eq 0
ARCH="$(ls $DRIVE/daily/vps-backup-*.tar.gz.gpg 2>/dev/null | head -n1)"
check "archive ada di daily/" test -n "$ARCH"
check "tidak ada weekly/monthly di hari biasa" test ! -e $DRIVE/weekly -a ! -e $DRIVE/monthly
mkdir -p /tmp/x1 && decrypt "$ARCH" /tmp/x1
check "dump PostgreSQL berisi data" grep -q "baris-uji-123" /tmp/x1/postgres-all-databases.sql
check "glob EXTRA_PATHS ikut (.env a & b)" test -f /tmp/x1/extra-files/srv/app/a/.env -a -f /tmp/x1/extra-files/srv/app/b/.env

echo "== 2. Salinan mingguan & bulanan + pruning"
touch -d '10 days ago' "$DRIVE/daily/vps-backup-lama-20200101-000000.tar.gz.gpg"
touch -d '10 days ago' "$DRIVE/daily/file-lain-milik-user.txt"
sleep 1
VIH_TODAY_DOW=7 VIH_TODAY_DOM=01 "$SCRIPT" run > /tmp/run2.log 2>&1
check "run sukses" test $? -eq 0
check "salinan weekly ada" test -n "$(ls $DRIVE/weekly/ 2>/dev/null)"
check "salinan monthly ada" test -n "$(ls $DRIVE/monthly/ 2>/dev/null)"
check "archive lama (>7 hari) dihapus" test ! -e "$DRIVE/daily/vps-backup-lama-20200101-000000.tar.gz.gpg"
check "file lain milik user TIDAK dihapus" test -e "$DRIVE/daily/file-lain-milik-user.txt"
check "backup terbaru tetap ada (2 archive)" test "$(ls $DRIVE/daily/vps-backup-*.tar.gz.gpg | wc -l)" -eq 2

echo "== 3. Retensi lokal"
sleep 1; VIH_TODAY_DOW=3 VIH_TODAY_DOM=15 "$SCRIPT" run > /tmp/run3.log 2>&1
check "lokal hanya simpan 2 terbaru" test "$(ls /root/vps-init-helper/backups/gdrive/ | wc -l)" -eq 2

echo "== 4. Kegagalan harus terdeteksi"
before="$(ls $DRIVE/daily | wc -l)"
write_conf "PG_BIN_DIR=/tidak/ada"
"$SCRIPT" run > /tmp/run4.log 2>&1; code=$?
check "exit code non-zero saat dump gagal" test "$code" -ne 0
check "pesan GAGAL tertulis di log" grep -q "GAGAL" /tmp/run4.log
check "tidak ada upload saat gagal" test "$(ls $DRIVE/daily | wc -l)" -eq "$before"
write_conf ""; chmod 644 "$CONF"
"$SCRIPT" run > /tmp/run5.log 2>&1; code=$?
check "menolak config yang bisa dibaca user lain" test "$code" -ne 0
printf "TELEGRAM_BOT_TOKEN=x\nTELEGRAM_CHAT_ID=1\n" > /root/vps-init-helper/telegram.conf; chmod 600 /root/vps-init-helper/telegram.conf
bash -x "$SCRIPT" run > /tmp/run6.log 2>&1
check "config rusak tetap memicu notifikasi Telegram" grep -q "api.telegram.org" /tmp/run6.log
rm -f /root/vps-init-helper/telegram.conf
chmod 600 "$CONF"
check "workdir sementara dibersihkan" test -z "$(find /tmp -maxdepth 1 -name 'tmp.*' -type d -newer /tmp/run1.log -exec test -e '{}/postgres-all-databases.sql' ';' -print)"

echo "== 5. Kompatibel dengan restore.sh"
runuser -u postgres -- psql -qc "DROP DATABASE appdb;"
LATEST="$(ls -t $DRIVE/daily/vps-backup-*.tar.gz.gpg | head -n1)"
printf '%s\n' "$TEST_PASSPHRASE" | /root/restore.sh "$LATEST" > /tmp/restore.log 2>&1
check "restore.sh sukses" test $? -eq 0
check "data PostgreSQL kembali" test "$(runuser -u postgres -- psql -Atd appdb -c 'select v from t')" = "baris-uji-123"
runuser -u postgres -- psql -qd appdb -c "INSERT INTO t VALUES ('data-baru-setelah-restore');"
printf '%s\n' "$TEST_PASSPHRASE" | /root/restore.sh "$LATEST" > /tmp/restore2.log 2>&1; code=$?
check "restore ditolak kalau database sudah ada" bash -c "test $code -ne 0 && grep -q 'sudah ada' /tmp/restore2.log && grep -q appdb /tmp/restore2.log"
check "database yang sudah ada tidak disentuh" test "$(runuser -u postgres -- psql -Atd appdb -c 'select count(*) from t')" = "2"
runuser -u postgres -- psql -qd appdb -c "DELETE FROM t WHERE v = 'data-baru-setelah-restore';"

echo "== 6. Sinkron aset MinIO"
export RCLONE_CONFIG_SRC_TYPE=s3 RCLONE_CONFIG_SRC_PROVIDER=Minio RCLONE_CONFIG_SRC_ENDPOINT="http://$MINIO_HOST:9000" \
  RCLONE_CONFIG_SRC_ACCESS_KEY_ID="$TEST_MINIO_USER" RCLONE_CONFIG_SRC_SECRET_ACCESS_KEY="$TEST_MINIO_SECRET"
rclone mkdir src:kbp-assets && echo gambar1 > /tmp/a.jpg && echo gambar2 > /tmp/b.jpg
rclone copy /tmp/a.jpg src:kbp-assets/img/ && rclone copy /tmp/b.jpg src:kbp-assets/img/
"$SCRIPT" assets > /tmp/assets1.log 2>&1
check "assets sukses" test $? -eq 0
check "file aset tersalin" test -f $DRIVE/assets/current/kbp-assets/img/a.jpg -a -f $DRIVE/assets/current/kbp-assets/img/b.jpg
rclone deletefile src:kbp-assets/img/b.jpg; sleep 1
"$SCRIPT" assets > /tmp/assets2.log 2>&1
check "file terhapus di MinIO hilang dari current/" test ! -e $DRIVE/assets/current/kbp-assets/img/b.jpg
check "file terhapus disimpan di deleted/" test -n "$(find $DRIVE/assets/deleted -name b.jpg)"
TERBARU="$(ls $DRIVE/assets/deleted | tail -1)"
mkdir -p $DRIVE/assets/deleted/20200101-000000/kbp-assets $DRIVE/assets/deleted/catatan-user
echo lama > $DRIVE/assets/deleted/20200101-000000/kbp-assets/lama.jpg
echo simpan > $DRIVE/assets/deleted/catatan-user/x.txt
"$SCRIPT" assets > /tmp/assets3.log 2>&1
check "deleted/ lebih tua dari 30 hari dihapus" test ! -e $DRIVE/assets/deleted/20200101-000000
check "deleted/ terbaru tetap ada" test -n "$TERBARU" -a -e "$DRIVE/assets/deleted/$TERBARU"
check "folder lain di deleted/ tidak disentuh" test -e $DRIVE/assets/deleted/catatan-user/x.txt
VIH_NOW="+40 days" "$SCRIPT" assets > /tmp/assets4.log 2>&1
check "deleted/ dihapus setelah lewat 30 hari" test ! -e "$DRIVE/assets/deleted/$TERBARU"
write_conf "KEEP_DELETED_DAYS=0"; mkdir -p $DRIVE/assets/deleted/20200101-000000
VIH_NOW="+40 days" "$SCRIPT" assets > /tmp/assets5.log 2>&1
check "KEEP_DELETED_DAYS=0 menyimpan selamanya" test -e $DRIVE/assets/deleted/20200101-000000
write_conf ""
check "secret MinIO tidak tertulis di rclone.conf" bash -c "! grep -qF '$TEST_MINIO_SECRET' /root/.config/rclone/rclone.conf"

echo "== 7. Wizard setup (input dari stdin)"
rm -f "$CONF"
mkdir -p /etc/cron.d /etc/logrotate.d
# remote baru? n | nama | folder | passphrase lama dipakai | PG y | port | extra | aset n | telegram n | healthcheck | notif sukses n | jam | uji coba y
printf 'n\nfake\n/srv/drive/wiz\ny\n\n\nn\nn\n\nn\n03:15\ny\n' | "$SCRIPT" setup > /tmp/setup.log 2>&1
check "setup sukses" test $? -eq 0
check "config dibuat chmod 600" test "$(stat -c %a $CONF)" = 600
check "cron harian 03:15" grep -q '^15 3 \* \* \* root /root/vps-init-helper/scripts/gdrive-backup.sh run' /etc/cron.d/vps-init-helper-gdrive-backup
check "tidak ada cron aset saat aset nonaktif" bash -c '! grep -q " assets " /etc/cron.d/vps-init-helper-gdrive-backup'
check "uji coba wizard meng-upload archive" test -n "$(ls /srv/drive/wiz/daily/ 2>/dev/null)"
check "config bisa dibaca ulang oleh run" "$SCRIPT" status

echo "== 8. PostgreSQL di port lain & sinkron aset harian"
PG_CONF="$(ls /etc/postgresql/*/main/postgresql.conf)"
sed -i 's/^port = .*/port = 5433/' "$PG_CONF" && service postgresql restart >/dev/null
write_conf ""
"$SCRIPT" run > /tmp/port1.log 2>&1; code=$?
check "gagal jelas kalau port salah" test "$code" -ne 0
write_conf "PG_PORT=5433"; sleep 1
"$SCRIPT" run > /tmp/port2.log 2>&1
check "run sukses dengan PG_PORT=5433" test $? -eq 0
mkdir -p /tmp/x8 && decrypt "$(ls -t $DRIVE/daily/vps-backup-*.tar.gz.gpg | head -n1)" /tmp/x8
check "dump dari port 5433 berisi data" grep -q "baris-uji-123" /tmp/x8/postgres-all-databases.sql
runuser -u postgres -- psql -p 5433 -qc "DROP DATABASE appdb;"
printf '%s\n' "$TEST_PASSPHRASE" | /root/restore.sh "$(ls -t $DRIVE/daily/vps-backup-*.tar.gz.gpg | head -n1)" > /tmp/restore8.log 2>&1
check "restore.sh memakai PG_PORT dari config" bash -c "grep -q 'port 5433' /tmp/restore8.log && test \"\$(runuser -u postgres -- psql -p 5433 -Atd appdb -c 'select v from t')\" = baris-uji-123"
rm -f "$CONF"
# remote baru? n | nama | folder | PG y | port | extra | aset y | endpoint | key | secret | bucket | jadwal | enkripsi y | simpan 14 hari | telegram n | healthcheck | notif n | jam | uji coba n
printf 'n\nfake\n/srv/drive/wiz8\ny\n5433\n\ny\n%s\n%s\n%s\nkbp-assets\ndaily\ny\n14\nn\n\nn\n02:30\nn\n' \
  "http://$MINIO_HOST:9000" "$TEST_MINIO_USER" "$TEST_MINIO_SECRET" | "$SCRIPT" setup > /tmp/setup8.log 2>&1
check "wizard menyimpan PG_PORT=5433" grep -q '^PG_PORT=5433$' "$CONF"
check "wizard menyimpan ASSETS_ENCRYPT=yes" grep -q '^ASSETS_ENCRYPT=yes$' "$CONF"
check "wizard menyimpan KEEP_DELETED_DAYS=14" grep -q '^KEEP_DELETED_DAYS=14$' "$CONF"
check "wizard menampilkan zona waktu server" grep -q 'Zona waktu server' /tmp/setup8.log
check "cron aset harian 03:30" grep -q '^30 3 \* \* \* root .* assets ' /etc/cron.d/vps-init-helper-gdrive-backup

echo "== 9. Aset MinIO terenkripsi"
write_conf "ASSETS_ENCRYPT=yes"
"$SCRIPT" assets > /tmp/enc1.log 2>&1
check "assets terenkripsi sukses" test $? -eq 0
ENC=$DRIVE/assets-enc
check "aset terenkripsi masuk ke assets-enc/" test -n "$(find $ENC -type f 2>/dev/null)"
check "nama file asli tidak terlihat" test -z "$(find $ENC \( -name a.jpg -o -name kbp-assets -o -name img \) 2>/dev/null)"
check "isi file asli tidak terlihat" bash -c "! grep -rq gambar1 $ENC"
dekripsi() { # $1 = passphrase
  RCLONE_CONFIG_DEC_TYPE=crypt RCLONE_CONFIG_DEC_REMOTE="fake:$ENC" \
  RCLONE_CONFIG_DEC_PASSWORD="$(printf '%s' "$1" | rclone obscure -)" rclone cat dec:current/kbp-assets/img/a.jpg 2>/dev/null
}
check "passphrase benar membuka aset" test "$(dekripsi "$TEST_PASSPHRASE")" = "gambar1"
check "passphrase salah tidak bisa membuka" test "$(dekripsi "salah-$TEST_PASSPHRASE")" != "gambar1"
check "passphrase tidak tertulis di rclone.conf" bash -c "! grep -qF '$TEST_PASSPHRASE' /root/.config/rclone/rclone.conf"
VIH_NOW="+40 days" "$SCRIPT" assets > /tmp/enc3.log 2>&1
check "pembersihan deleted/ berjalan di aset terenkripsi" bash -c "grep -q 'deleted/ yang lebih tua' /tmp/enc3.log && ! grep -q GAGAL /tmp/enc3.log"
check "status membaca aset terenkripsi" bash -c "'$SCRIPT' status | grep -q terenkripsi"
chmod 644 /root/vps-init-helper/backup-passphrase
"$SCRIPT" assets > /tmp/enc2.log 2>&1; code=$?
chmod 600 /root/vps-init-helper/backup-passphrase
check "menolak passphrase yang bisa dibaca user lain" test "$code" -ne 0

echo "== 10. Hentikan & nyalakan lagi jadwal backup"
CRON=/etc/cron.d/vps-init-helper-gdrive-backup
write_conf "PG_PORT=5433"  # PostgreSQL tes dipindah ke 5433 di section 8
"$SCRIPT" disable > /tmp/disable1.log 2>&1
check "disable sukses" test $? -eq 0
check "disable menghapus jadwal cron" test ! -e "$CRON"
check "config tetap ada setelah disable" test -f "$CONF"
check "status menampilkan jadwal NONAKTIF" bash -c "'$SCRIPT' status | grep -q 'Jadwal otomatis: NONAKTIF'"
"$SCRIPT" disable > /tmp/disable2.log 2>&1
check "disable dua kali tetap aman" test $? -eq 0
"$SCRIPT" run > /tmp/disable-run.log 2>&1
check "backup manual tetap bisa saat nonaktif" test $? -eq 0
"$SCRIPT" enable > /tmp/enable1.log 2>&1
check "enable sukses" test $? -eq 0
check "enable memasang lagi cron harian" grep -q ' root /root/vps-init-helper/scripts/gdrive-backup.sh run ' "$CRON"
check "enable memasang lagi cron aset" grep -q ' root .* assets ' "$CRON"
check "status menampilkan jadwal aktif" bash -c "'$SCRIPT' status | grep -q 'Jadwal otomatis: aktif'"
mv "$CONF" "$CONF.bak"; rm -f "$CRON"
"$SCRIPT" enable > /tmp/enable2.log 2>&1; code=$?
mv "$CONF.bak" "$CONF"
check "enable tanpa config gagal dengan jelas" bash -c "test $code -ne 0 && grep -q 'belum ada' /tmp/enable2.log"

echo
echo "Hasil: $PASS lulus, $FAILED gagal"
if [ "$FAILED" -ne 0 ]; then
  for f in /tmp/*.log; do echo "--- $f"; tail -n 15 "$f"; done
  exit 1
fi
