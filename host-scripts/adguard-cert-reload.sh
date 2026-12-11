#!/usr/bin/env bash
# adguard-cert-reload.sh — restart AdGuard Home after its TLS cert is renewed.
# Deployed to /usr/local/bin/ by host-scripts/install-adguard-cert-reload.sh.
#
# AdGuard reads its DNS-over-TLS cert only at startup. The dns stack's
# certs-dumper sidecar rewrites the cert (in the adguard_certs volume) whenever
# Traefik renews it, so this checks daily and restarts adguard only if the cert
# on disk is newer than the running container. No-op (no DNS blip) otherwise.

set -euo pipefail

CONTAINER="adguard"
VOLUME="adguard_certs"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [adguard-cert-reload] $*"; }

if ! docker inspect -f '{{.State.Running}}' "${CONTAINER}" 2>/dev/null | grep -qx true; then
  log "${CONTAINER} not running — nothing to reload"
  exit 0
fi

mountpoint=$(docker volume inspect -f '{{.Mountpoint}}' "${VOLUME}")
cert=$(find "${mountpoint}" -name certificate.crt -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -1 | cut -d' ' -f2-)
if [[ -z "${cert}" ]]; then
  log "no certificate.crt in ${VOLUME} yet — skipping"
  exit 0
fi

cert_ts=$(stat -c %Y "${cert}")
started_ts=$(date -d "$(docker inspect -f '{{.State.StartedAt}}' "${CONTAINER}")" +%s)

if (( cert_ts > started_ts )); then
  log "cert ${cert} ($(date -d "@${cert_ts}")) is newer than ${CONTAINER} start — restarting"
  docker restart "${CONTAINER}" >/dev/null
  log "restarted ${CONTAINER}"
else
  log "cert unchanged since ${CONTAINER} started — nothing to do"
fi
