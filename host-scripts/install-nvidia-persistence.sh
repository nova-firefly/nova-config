#!/usr/bin/env bash
# install-nvidia-persistence.sh — Enable NVIDIA persistence mode on the host.
#
# Run once as root from anywhere in the nova-config repo:
#   sudo ./host-scripts/install-nvidia-persistence.sh
#
# Why: with persistence mode off, the NVIDIA driver can tear down/reinitialize
# GPU state during idle periods (the GTX 970 drops to P8 power state when no
# process holds it open). A long-running container's CUDA context can then
# race that reinit and get CUDA_ERROR_NOT_PERMITTED / CUDA_ERROR_NO_DEVICE —
# this is exactly what broke Plex hardware transcoding on 2026-12-01, and the
# only fix at the time was restarting the plex container. No Xid errors are
# logged for this failure mode since it's not a hardware fault.
#
# What it does:
#   - Enables and starts the nvidia-persistenced systemd unit (ships with the
#     NVIDIA driver package) so the GPU stays initialized across idle periods
#   - Falls back to `nvidia-smi -pm 1` immediately if the unit isn't installed,
#     but that alone won't survive a driver reload — the systemd unit is the
#     durable fix
#
# To uninstall:
#   sudo systemctl disable --now nvidia-persistenced

set -euo pipefail

log() { echo "[nvidia-persistence] $*"; }

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: run as root (sudo $0)" >&2
  exit 1
fi

if ! command -v nvidia-smi &>/dev/null; then
  echo "ERROR: nvidia-smi not found — no NVIDIA driver installed on this host" >&2
  exit 1
fi

if systemctl list-unit-files nvidia-persistenced.service &>/dev/null \
  && systemctl list-unit-files nvidia-persistenced.service | grep -q nvidia-persistenced; then
  log "Enabling nvidia-persistenced.service"
  systemctl enable --now nvidia-persistenced.service
else
  log "WARNING: nvidia-persistenced.service not found — setting persistence mode directly"
  log "This will NOT survive a driver reload. Install nvidia-persistenced (ships with"
  log "nvidia-driver-* / nvidia-utils-* packages) for a durable fix."
  nvidia-smi -pm 1
fi

log ""
log "Current state:"
nvidia-smi --query-gpu=persistence_mode --format=csv
