#!/usr/bin/env bash
# Integration test gdrive-backup.sh di Docker (Debian 12 + PostgreSQL + MinIO).
# "Google Drive" diganti remote rclone lokal, jadi tidak butuh akun Google.
#
# Usage (dari root repo): bash tests/gdrive-backup.test.sh
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
NET="vih-test-net-$$"
MINIO="vih-test-minio-$$"

cleanup() { docker rm -f "$MINIO" >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "== Salinan gdrive-backup.sh di setup.sh & setup-rocky8.sh harus identik"
for f in setup.sh scripts/setup-rocky8.sh; do
  awk '/<<.GDRIVE_BACKUP_SCRIPT_EOF.$/{f=1;next}/^GDRIVE_BACKUP_SCRIPT_EOF$/{f=0}f' "$REPO/$f" \
    | diff -q - "$REPO/scripts/gdrive-backup.sh" >/dev/null \
    || { echo "  FAIL: salinan di $f berbeda dari scripts/gdrive-backup.sh"; exit 1; }
done
echo "  PASS: identik"

docker network create "$NET" >/dev/null
docker run -d --name "$MINIO" --network "$NET" -e MINIO_ROOT_USER=testkey -e MINIO_ROOT_PASSWORD=testsecret123 \
  minio/minio server /data >/dev/null

docker run --rm --network "$NET" -e MINIO_HOST="$MINIO" -v "$REPO:/repo:ro" debian:12 bash /repo/tests/gdrive-backup.inner.sh
