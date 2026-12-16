#!/usr/bin/env bash
# install-nova-reconcile.sh — Install the nova reconcile systemd timer on the host.
#
# Run as root from anywhere in the nova-config repo (rerun after changing any
# host-scripts/nova-reconcile.* file; `nova health` prints DRIFT when needed):
#   sudo ./host-scripts/install-nova-reconcile.sh
#
# What it does:
#   - Deploys nova-reconcile.sh to /usr/local/bin/ with this checkout's path baked in
#   - Installs nova-reconcile.service + nova-reconcile.timer to /etc/systemd/system/
#   - Enables and starts the timer (fires 5 min after boot, then every 15 minutes)
#
# To uninstall:
#   sudo systemctl disable --now nova-reconcile.timer
#   sudo rm /etc/systemd/system/nova-reconcile.{service,timer} /usr/local/bin/nova-reconcile.sh
#   sudo systemctl daemon-reload

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NOVA_CONFIG_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
NOVA_SH="${NOVA_CONFIG_DIR}/nova.sh"

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: run as root (sudo $0)" >&2
  exit 1
fi

if [[ ! -x "${NOVA_SH}" ]]; then
  echo "ERROR: nova.sh not found or not executable at ${NOVA_SH}" >&2
  exit 1
fi

echo "Installing nova-reconcile using nova-config at: ${NOVA_CONFIG_DIR}"

sed "s|@NOVA_CONFIG_DIR@|${NOVA_CONFIG_DIR}|g" \
  "${SCRIPT_DIR}/nova-reconcile.sh" \
  > /usr/local/bin/nova-reconcile.sh
chmod +x /usr/local/bin/nova-reconcile.sh

cp "${SCRIPT_DIR}/nova-reconcile.service" /etc/systemd/system/nova-reconcile.service
cp "${SCRIPT_DIR}/nova-reconcile.timer"   /etc/systemd/system/nova-reconcile.timer

systemctl daemon-reload
systemctl enable --now nova-reconcile.timer

echo ""
echo "Done. Timer status:"
systemctl status nova-reconcile.timer --no-pager
