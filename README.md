# vps-init-helper

Satu file `setup.sh` untuk membawa VPS Debian 12 / Ubuntu LTS / Rocky Linux 8
yang kosong menjadi production ready, plus toolkit migrasi supaya gampang
pindah server di kemudian hari.

`setup.sh` mendeteksi OS secara otomatis. Untuk Debian/Ubuntu, semuanya
berjalan langsung di `setup.sh` (pakai apt/ufw). Untuk **Rocky Linux 8**,
stack-nya cukup berbeda (dnf, firewalld, SELinux) sehingga logikanya ditulis
terpisah di [`scripts/setup-rocky8.sh`](scripts/setup-rocky8.sh) — `setup.sh`
otomatis delegasi ke situ. **Kalau target VPS-mu Rocky Linux 8, copy KEDUA
file ini (satu folder yang sama)**, bukan cuma `setup.sh` sendirian:

```
scp setup.sh scripts/setup-rocky8.sh root@ip:/root/
sudo bash setup.sh
```

Untuk Debian/Ubuntu, `setup.sh` sendirian tetap cukup seperti biasa.

## Apa yang di-install

**Stack inti:**
- Update sistem + paket dasar (curl, wget, git, unzip, dll)
- Swapfile otomatis kalau RAM kecil
- User sudo baru + SSH key (pengganti akses root)
- UFW (firewall) — default deny, hanya buka port SSH/80/443, opsi membatasi 80/443 hanya dari IP Cloudflare (kalau diaktifkan, daftar IP Cloudflare di-refresh otomatis tiap minggu lewat `scripts/refresh-cloudflare-ips.sh`, supaya tidak basi kalau Cloudflare menambah/mengubah IP mereka)
- fail2ban (jail sshd)
- nginx
- Database/storage — **interaktif, pilih satu atau lebih**: MySQL/MariaDB, PostgreSQL, MongoDB, Redis, MinIO (S3-compatible object storage, AGPLv3 — systemd service, API port 9000 + Console port 9001; kalau binary resmi gagal diunduh karena `dl.min.io` sudah tidak mendistribusikannya, otomatis fallback ke fork komunitas pgsty/minio via Docker, hanya 127.0.0.1)
- Docker + Docker Compose plugin
- nvm + Node.js LTS + PM2 (jalan sebagai user baru, bukan root)
- htop, tmux, ncdu, net-tools, unattended-upgrades

**Keamanan & monitoring (opsional, interaktif):**
- Notifikasi Telegram — dipakai oleh semua modul di bawah ini untuk mengirim alert
- fail2ban → Telegram — notifikasi tiap kali ada IP yang diblokir
- Monit — watchdog yang auto-restart nginx/DB/docker kalau mati, alert via Telegram
- logwatch — ringkasan aktivitas log dikirim harian
- AIDE — file integrity monitoring, alert kalau ada file sistem berubah tanpa sepengetahuanmu
- Lynis — audit keamanan otomatis (skor hardening index 0-100, standar CIS Benchmark)
- Auto backup harian ke Google Drive — lihat [bagian di bawah](#auto-backup-ke-google-drive)

## Cara pakai

Di VPS baru, sebagai root:

```
sudo bash setup.sh
```

Di awal, script menanyakan mode setup:

- **Full**: semua langkah step-by-step, untuk VPS baru.
- **Partial**: pilih modul tertentu saja dari daftar bernomor, untuk server yang
  sudah berjalan. Contoh: hanya database/MinIO, hanya auto backup Google Drive,
  atau hanya monitoring. User dan notifikasi Telegram dari setup sebelumnya tetap
  dipakai, dan laporan lama tidak ditimpa kecuali modul `reports` dipilih.

Menu bisa dilewati dengan argumen:

```
sudo bash setup.sh --full
sudo bash setup.sh --only=databases,gdrive
```

Nama modul: `system` `user` `telegram` `firewall` `fail2ban` `nginx`
`databases` `docker` `node` `tools` `monitoring` `gdrive` `lynis` `reports`.
Modul `databases` tetap menanyakan satu per satu (MySQL/MariaDB, PostgreSQL,
MongoDB, Redis, MinIO), jadi untuk "hanya MinIO" pilih `databases` lalu jawab
`y` hanya untuk MinIO.

**Port lain di Rocky Linux 8.** Kalau port standar sudah atau akan dipakai (misalnya
tunnel ke server DB lain), tentukan port lewat environment:

```
sudo PG_PORT=5433 REDIS_PORT=6380 MINIO_PORT=9100 MINIO_CONSOLE_PORT=9101 \
  bash setup.sh --only=databases
```

Port yang sedang dipakai proses lain ditolak sebelum ada yang di-install. `gdrive-backup.sh`
menanyakan port PostgreSQL saat setup (`PG_PORT`); `backup.sh` masih menganggap port 5432.

Di mode Full, script akan bertanya beberapa hal secara interaktif: nama client/project (untuk
laporan), hostname/timezone, username baru + SSH public key, database mana saja
yang mau di-install, notifikasi Telegram, pembatasan IP Cloudflare, dan modul
monitoring mana yang mau diaktifkan (Monit/logwatch/AIDE). Semua yang lain
berjalan otomatis.

Script ini **aman dijalankan berkali-kali** (idempotent) — langkah yang sudah
pernah selesai akan dilewati. Ini sengaja, supaya `setup.sh` yang sama bisa
dipakai lagi di VPS baru saat migrasi.

## Setelah setup selesai

Semua output tersimpan di `/root/vps-init-helper/` pada VPS yang baru saja
di-setup:

| File | Isi |
|---|---|
| `install-report.md` | Catatan lengkap apa saja yang ter-install, versi, port, user yang dibuat, skor Lynis, status modul monitoring |
| `security.md` | **Wajib dibaca** — checklist hardening manual: verifikasi SSH key, disable password login, disable root login, ganti port SSH, batasi akses DB, panduan Cloudflare, cara re-run Lynis |
| `migration.md` | Panduan pindah ke server baru pakai `backup.sh` / `restore.sh` |
| `client-report.md` / `.html` | **Laporan siap kirim ke client** — Bahasa Indonesia, skor keamanan, ringkasan non-teknis (`.html` bisa dibuka di browser lalu Print > Save as PDF) |
| `lynis-report.txt` | Detail teknis lengkap hasil audit Lynis |
| `telegram.conf` | Token bot + chat ID (chmod 600) |
| `scripts/backup.sh` | Dump semua DB terinstall + config nginx + telegram.conf + docker-compose files, dienkripsi AES-256 (GPG) jadi satu archive |
| `scripts/restore.sh` | Decrypt + restore dari archive `backup.sh` / `gdrive-backup.sh` di server baru |
| `scripts/gdrive-backup.sh` | Auto backup terjadwal ke Google Drive (kalau diaktifkan) |
| `scripts/notify-telegram.sh` | Helper pengirim pesan Telegram, dipakai fail2ban/Monit/logwatch/AIDE |

Kenapa hardening (disable password SSH, disable root login) tidak otomatis?
Karena itu berisiko mengunci akses kamu sendiri kalau ada kesalahan (SSH key
salah paste, dll). `security.md` menuntun kamu memverifikasi akses lebih dulu
di sesi terpisah sebelum mengunci akses lama.

## Kenapa 1 file saja cukup

`setup.sh` tidak butuh file lain untuk jalan — cukup di-copy sendirian ke VPS
(`scp setup.sh root@ip:/root/` atau `curl` dari repo ini) dan dijalankan. Di
akhir proses, ia menuliskan sendiri `scripts/backup.sh` dan `scripts/restore.sh`
ke `/root/vps-init-helper/scripts/` di server itu, jadi toolkit migrasi tetap
lengkap tersedia di server meskipun kamu tidak meng-clone seluruh repo ini.

Repo ini sendiri menyimpan salinan `scripts/backup.sh`, `scripts/restore.sh`,
dan `migration.md` secara terpisah supaya bisa direview/di-version-control —
isinya identik dengan yang ditulis `setup.sh` ke server.

## Struktur repo

```
setup.sh              # entry point — Debian/Ubuntu langsung, Rocky 8 delegasi
scripts/
  setup-rocky8.sh      # WAJIB dibawa bareng setup.sh kalau target VPS Rocky Linux 8
  backup.sh            # referensi — identik dengan yang di-embed setup.sh
  restore.sh           # referensi — identik dengan yang di-embed setup.sh
  gdrive-backup.sh     # auto backup Google Drive — identik dengan yang di-embed setup.sh
tests/
  gdrive-backup.test.sh  # integration test di Docker (PostgreSQL + MinIO, tanpa akun Google)
  setup-modes.test.sh    # test pemilihan mode full/partial (semua instalasi di-stub)
migration.md            # referensi — identik dengan yang di-generate setup.sh
README.md              # dokumen ini
```

## Auto backup ke Google Drive

`backup.sh` dijalankan manual dan hasilnya disimpan di server itu sendiri, jadi
ikut hilang kalau server rusak. `gdrive-backup.sh` menjalankan backup yang sama
secara otomatis setiap hari dan mengirimnya ke Google Drive lewat
[rclone](https://rclone.org/drive/).

| Data | Jadwal | Disimpan di Google Drive |
|---|---|---|
| Dump database (PostgreSQL/MySQL/MongoDB) + config nginx + file tambahan (mis. `.env`) | Harian, jam bisa diatur | `daily/` 7 hari, `weekly/` (Minggu) 35 hari, `monthly/` (tanggal 1) 180 hari |
| Bucket MinIO (opsional) | Harian, mingguan, atau bulanan | Terenkripsi (disarankan): `assets-enc/`. Tanpa enkripsi: `assets/`. File terbaru di `current/`; yang dihapus/diganti dipindah ke `deleted/<tanggal>/` dan disimpan 30 hari (`KEEP_DELETED_DAYS`, 0 = selamanya) |

**Mengaktifkan.** Di VPS baru, `setup.sh` menawarkan langkah ini di akhir. Di
server yang sudah berjalan tidak perlu mengulang `setup.sh`:

```
scp scripts/gdrive-backup.sh root@ip:/root/
sudo bash /root/gdrive-backup.sh setup
```

Wizard memandu: menghubungkan Google Drive (butuh rclone juga di laptop untuk
login Google, karena server tidak punya browser), passphrase enkripsi,
database yang di-backup, file tambahan, MinIO, notifikasi, dan jam backup.
Di akhir ada uji coba backup pertama.

**Perintah sehari-hari:**

```
sudo /root/vps-init-helper/scripts/gdrive-backup.sh status   # backup terbaru di Drive
sudo /root/vps-init-helper/scripts/gdrive-backup.sh run      # backup sekarang
sudo /root/vps-init-helper/scripts/gdrive-backup.sh disable  # hentikan jadwal otomatis
sudo /root/vps-init-helper/scripts/gdrive-backup.sh enable   # nyalakan lagi jadwal otomatis
tail -f /root/vps-init-helper/logs/gdrive-backup.log
```

`disable` hanya menghapus jadwal cron. Config, passphrase, remote rclone, dan
backup yang sudah ada di Drive tetap ada, jadi `enable` tidak perlu wizard ulang.
Selama nonaktif, backup lama di Drive tidak dibersihkan otomatis. Menjalankan
`setup` lagi juga menyalakan jadwalnya kembali.

Kalau server ini akan jadi cadangan dan backup pindah ke server lain, pasang
dan uji dulu backup di server baru minimal 1–2 malam, baru jalankan `disable`
di server lama, supaya tidak ada malam tanpa backup.

**Restore dari Google Drive** (di server baru, setelah `setup.sh` dan
`gdrive-backup.sh setup` atau minimal `rclone config`):

```
rclone copy gdrive:vps-backups/<host>/daily/<nama-archive>.tar.gz.gpg /root/
sudo /root/vps-init-helper/scripts/restore.sh /root/<nama-archive>.tar.gz.gpg
```

File tambahan (`.env` dan sejenisnya) ada di folder `extra-files/` di dalam
archive dan tidak dipulihkan otomatis oleh `restore.sh`.

**Restore aset MinIO terenkripsi.** Isi dan nama file di `assets-enc/` hanya bisa
dibaca dengan passphrase backup. Remote pembuka dibuat lewat environment, jadi
passphrase tidak tersimpan di disk:

```
read -rsp "Passphrase backup: " P; echo
export RCLONE_CONFIG_DEC_TYPE=crypt
export RCLONE_CONFIG_DEC_REMOTE=gdrive:vps-backups/<host>/assets-enc
export RCLONE_CONFIG_DEC_PASSWORD="$(printf '%s' "$P" | rclone obscure -)"; unset P
rclone ls dec:current                                # daftar file asli
rclone copy dec:current/<bucket> <remote-minio>:<bucket>
```

Aset yang tidak dienkripsi dipulihkan langsung dengan
`rclone copy gdrive:.../assets/current/<bucket> <remote-minio>:<bucket>`.

**Penting:**

- Satu passphrase membuka archive database **dan** aset MinIO terenkripsi. Passphrase
  tersimpan di `/root/vps-init-helper/backup-passphrase` agar cron bisa berjalan tanpa
  ditanya. **Simpan juga di password manager, sebaiknya oleh lebih dari satu orang.**
  Kalau server rusak, file itu ikut hilang dan backup di Drive tidak bisa dibuka.
- Jadwal cron memakai **zona waktu server** (wizard menampilkannya). Cek dengan
  `timedatectl`; ubah dengan `sudo timedatectl set-timezone Asia/Jakarta` lalu
  `sudo systemctl restart crond` (Debian/Ubuntu: `cron`).
- Aset tercadang sampai sinkron terakhir yang berhasil. Berkas yang dibuat lalu dihapus
  di antara dua sinkron tidak pernah masuk backup.
- Mengaktifkan enkripsi pada server yang sudah sinkron tanpa enkripsi membuat salinan
  baru di `assets-enc/`. Folder `assets/` lama tidak dihapus otomatis, hapus manual
  setelah salinan terenkripsi lengkap.
- Kalau backup gagal, notifikasi dikirim ke Telegram. Isi juga URL
  [healthchecks.io](https://healthchecks.io) di wizard: kalau cron berhenti
  total (misalnya lupa dipasang setelah pindah server), healthchecks.io yang
  memberi tahu.
- Pilih scope `drive.file` saat membuat remote rclone, supaya rclone hanya bisa
  melihat file yang ia buat sendiri, bukan seluruh isi Google Drive.
- Uji restore secara berkala. Backup yang tidak pernah diuji belum tentu bisa dipakai.
- PostgreSQL dari repo PGDG (`/usr/pgsql-XX/bin`) terdeteksi otomatis; versi
  `pg_dumpall` harus sama atau lebih baru dari versi server PostgreSQL.

## Catatan keamanan

- Password database (MySQL root, PostgreSQL `postgres`, MongoDB admin) dan
  passphrase enkripsi backup yang kamu buat saat setup **tidak disimpan**
  oleh script ini di mana pun. Catat sendiri di password manager kamu —
  tanpa passphrase, backup terenkripsi TIDAK BISA di-restore.
- MySQL/PostgreSQL/MongoDB secara default hanya listen di `127.0.0.1` —
  tidak bisa diakses dari luar server kecuali kamu ubah manual (lihat
  `security.md`).
- Bot token Telegram tersimpan di `telegram.conf` (chmod 600, root-only).
  Modul yang membutuhkannya (fail2ban, Monit, logwatch, AIDE) membaca lewat
  `scripts/notify-telegram.sh`, tidak pernah menaruh token langsung di
  file config yang world-readable (mis. jail fail2ban).
- Kalau kamu selalu pakai Cloudflare di depan domain: aktifkan pembatasan
  IP Cloudflare di UFW saat setup, dan set mode SSL/TLS Cloudflare ke
  **Full (Strict)** (langkahnya ada di `security.md`) — mode "Flexible"
  membuat koneksi Cloudflare↔origin server tidak terenkripsi.
