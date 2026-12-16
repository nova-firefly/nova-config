#!/usr/bin/env bash
# nova-reconcile.sh — Self-healing: detect and recreate missing Docker containers.
# Deployed to /usr/local/bin/ by host-scripts/install-nova-reconcile.sh, which
# substitutes the real nova-config path below. nova.sh sources its own .env.
#
# The path used to come from NOVA_ENV_FILE=/home/%u/... in the unit, but in a
# system unit %u is root, so it resolved to /home/root/nova-config and the
# timer never reached nova.sh.

set -euo pipefail

NOVA_CONFIG_DIR="@NOVA_CONFIG_DIR@"   # substituted at install time

exec "${NOVA_CONFIG_DIR}/nova.sh" reconcile
