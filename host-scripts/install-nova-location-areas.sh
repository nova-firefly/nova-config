#!/usr/bin/env bash
# install-nova-location-areas.sh — Install the nightly location map timer on the host.
#
# Run as root (rerun after changing any host-scripts/nova-location-areas.* file;
# `nova health` prints DRIFT when needed):
#   sudo ./host-scripts/install-nova-location-areas.sh
#
# To uninstall:
#   sudo systemctl disable --now nova-location-areas.timer
#   sudo rm /etc/systemd/system/nova-location-areas.{service,timer} /usr/local/bin/nova-location-areas.sh
#   sudo systemctl daemon-reload

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NOVA_CONFIG_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: run as root (sudo $0)" >&2
  exit 1
fi

sed "s|@NOVA_CONFIG_DIR@|${NOVA_CONFIG_DIR}|g" "${SCRIPT_DIR}/nova-location-areas.sh" \
  > /usr/local/bin/nova-location-areas.sh
chmod +x /usr/local/bin/nova-location-areas.sh
cp "${SCRIPT_DIR}/nova-location-areas.service" "${SCRIPT_DIR}/nova-location-areas.timer" /etc/systemd/system/

systemctl daemon-reload
systemctl enable --now nova-location-areas.timer

echo "Done. Next run:"
systemctl list-timers nova-location-areas.timer --no-pager
