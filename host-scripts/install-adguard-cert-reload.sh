#!/usr/bin/env bash
# install-adguard-cert-reload.sh — install the AdGuard cert-reload systemd timer.
#
# Run once as root from anywhere in the nova-config repo:
#   sudo ./host-scripts/install-adguard-cert-reload.sh
#
# Daily at 04:17, restarts the adguard container only if the DNS-over-TLS cert
# (copied from Traefik by the dns stack's certs-dumper) is newer than the
# running container. See context/stacks.md, dns stack, "Encrypted DNS".
#
# To uninstall:
#   sudo systemctl disable --now adguard-cert-reload.timer
#   sudo rm /etc/systemd/system/adguard-cert-reload.{service,timer} /usr/local/bin/adguard-cert-reload.sh
#   sudo systemctl daemon-reload

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: run as root (sudo $0)" >&2
  exit 1
fi

install -m 0755 "${SCRIPT_DIR}/adguard-cert-reload.sh"      /usr/local/bin/adguard-cert-reload.sh
install -m 0644 "${SCRIPT_DIR}/adguard-cert-reload.service" /etc/systemd/system/adguard-cert-reload.service
install -m 0644 "${SCRIPT_DIR}/adguard-cert-reload.timer"   /etc/systemd/system/adguard-cert-reload.timer

systemctl daemon-reload
systemctl enable --now adguard-cert-reload.timer

echo ""
echo "Done. Timer status:"
systemctl status adguard-cert-reload.timer --no-pager
