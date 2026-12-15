#!/usr/bin/env bash
# Test pemilihan mode full/partial di setup.sh dan setup-rocky8.sh.
# Semua fungsi instalasi diganti stub, jadi tidak ada yang benar-benar diinstall.
# Usage (dari root repo): bash tests/setup-modes.test.sh
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
docker run --rm -v "$REPO:/repo:ro" debian:12 bash -c '
set -u
PASS=0; FAILED=0
STUBS="ask_client_info configure_hostname_timezone system_update setup_swap create_new_user
setup_telegram_alerts setup_firewall setup_fail2ban install_nginx select_and_install_databases
install_docker install_node_pm2 install_misc_tools install_monit install_logwatch install_aide
write_helper_scripts setup_gdrive_backup install_lynis generate_report generate_security_md
generate_migration_md generate_client_report print_summary print_partial_summary refresh_package_index
print_banner"

# usage: run_case <file> <stdin> [args...]  -> mencetak urutan fungsi yang dipanggil
run_case() {
  local file="$1" input="$2"; shift 2
  local tmp; tmp="$(mktemp)"
  sed "\$d" "/repo/$file" > "$tmp"
  for f in $STUBS; do echo "$f() { echo CALL:$f; }" >> "$tmp"; done
  echo "dispatch_to_rocky_if_needed() { :; }; guard_os_family() { :; }" >> "$tmp"
  echo "OUTPUT_DIR=\$(mktemp -d); STATE_DIR=\$OUTPUT_DIR/state; SCRIPTS_DIR=\$OUTPUT_DIR/scripts" >> "$tmp"
  echo "main \"\$@\"" >> "$tmp"
  printf "%b" "$input" | bash "$tmp" "$@" 2>&1 | grep "^CALL:" | sed "s/^CALL://" | tr "\n" " "
}
expect() {
  local name="$1" got="$2" want="$3"
  if [ "$got" = "$want" ]; then echo "  PASS: $name"; PASS=$((PASS+1)); else echo "  FAIL: $name"; echo "    want: $want"; echo "    got:  $got"; FAILED=$((FAILED+1)); fi
}

FULL="print_banner ask_client_info configure_hostname_timezone system_update setup_swap create_new_user setup_telegram_alerts setup_firewall setup_fail2ban install_nginx select_and_install_databases install_docker install_node_pm2 install_misc_tools install_monit install_logwatch install_aide write_helper_scripts setup_gdrive_backup install_lynis generate_report generate_security_md generate_migration_md generate_client_report print_summary "
for file in setup.sh scripts/setup-rocky8.sh; do
  echo "== $file"
  expect "menu 1 = full, urutan sama seperti sebelumnya" "$(run_case "$file" "1\n")" "$FULL"
  expect "Enter = full (default)" "$(run_case "$file" "\n")" "$FULL"
  expect "--full melewati menu" "$(run_case "$file" "" --full)" "$FULL"
  expect "partial: hanya database" "$(run_case "$file" "2\n7\n")" "print_banner refresh_package_index select_and_install_databases write_helper_scripts print_partial_summary "
  expect "partial: database + gdrive (koma)" "$(run_case "$file" "2\n7,12\n")" "print_banner refresh_package_index select_and_install_databases write_helper_scripts setup_gdrive_backup print_partial_summary "
  expect "partial: nomor salah diminta ulang" "$(run_case "$file" "2\n99\n12\n")" "print_banner refresh_package_index write_helper_scripts setup_gdrive_backup print_partial_summary "
  expect "partial dengan modul sistem tidak refresh ganda" "$(run_case "$file" "2\n1 14\n")" "print_banner ask_client_info configure_hostname_timezone system_update setup_swap write_helper_scripts generate_report generate_security_md generate_migration_md generate_client_report print_partial_summary "
  expect "--only=gdrive" "$(run_case "$file" "" --only=gdrive)" "print_banner refresh_package_index write_helper_scripts setup_gdrive_backup print_partial_summary "
  expect "--only modul tidak dikenal ditolak" "$(run_case "$file" "" --only=minio)" ""
done
echo; echo "Hasil: $PASS lulus, $FAILED gagal"; [ "$FAILED" -eq 0 ]
'
