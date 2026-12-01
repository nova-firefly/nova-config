#!/usr/bin/env bash
# fix-nvidia-cgroup-revocation.sh — Stop systemd-udevd from silently revoking
# GPU access from long-running containers.
#
# Run once as root from anywhere in the nova-config repo:
#   sudo ./host-scripts/fix-nvidia-cgroup-revocation.sh
#
# Background: on cgroup v2 + the systemd cgroup driver (this host's setup —
# confirm with `docker info --format '{{.CgroupDriver}}/{{.CgroupVersion}}'`),
# nvidia-container-cli grants a container GPU access by adding a device rule
# to its cgroup at creation time. That rule lives outside systemd's own
# device-cgroup bookkeeping, so any unrelated udev event can make
# systemd-udevd reapply its device-cgroup eBPF program for every cgroup on
# the host — silently wiping the dynamically-added GPU rule for containers
# that are still running. No Xid is logged because the GPU itself is fine;
# only the container's access to it is revoked. The container has to be
# recreated (not just restarted — the grant is set at creation) to get
# access back.
#
# This broke Plex hardware transcoding repeatedly in Nov/Dec 2026: it ran
# fine for days, then failed mid-session with CUDA_ERROR_NOT_PERMITTED /
# CUDA_ERROR_NO_DEVICE, fixable only by `nova.sh recreate media plex`.
# (An earlier fix attempt — enabling nvidia-persistenced — did nothing:
# the daemon was already running continuously the whole time.)
#
# What it does:
#   Sets no-cgroups = true under [nvidia-container-cli] in
#   /etc/nvidia-container-runtime/config.toml, so nvidia-container-cli grants
#   GPU access via a static device bind-mount at container creation instead
#   of a dynamic cgroup rule — immune to the udev-triggered wipe.
#
# After running this, GPU-using containers must be RECREATED (not just
# restarted) to pick up the new grant method:
#   ./nova.sh recreate media plex

set -euo pipefail

log() { echo "[nvidia-cgroup-fix] $*"; }

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: run as root (sudo $0)" >&2
  exit 1
fi

CONFIG="/etc/nvidia-container-runtime/config.toml"

if [[ ! -f "${CONFIG}" ]]; then
  echo "ERROR: ${CONFIG} not found — is nvidia-container-toolkit installed?" >&2
  exit 1
fi

if grep -qE '^\s*no-cgroups\s*=\s*true' "${CONFIG}"; then
  log "no-cgroups already set to true, nothing to do"
  exit 0
fi

BACKUP="${CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
cp "${CONFIG}" "${BACKUP}"
log "Backed up config to ${BACKUP}"

if grep -qE '^\s*#?\s*no-cgroups\s*=\s*false' "${CONFIG}"; then
  sed -i -E 's/^\s*#?\s*no-cgroups\s*=\s*false/no-cgroups = true/' "${CONFIG}"
  log "Set no-cgroups = true"
elif grep -q '^\[nvidia-container-cli\]' "${CONFIG}"; then
  sed -i '/^\[nvidia-container-cli\]/a no-cgroups = true' "${CONFIG}"
  log "Added no-cgroups = true under [nvidia-container-cli]"
else
  echo "ERROR: couldn't find [nvidia-container-cli] section in ${CONFIG} — edit manually" >&2
  exit 1
fi

log ""
log "Current setting:"
grep -n cgroups "${CONFIG}"
log ""
log "Now recreate GPU-using containers so they pick this up, e.g.:"
log "  ./nova.sh recreate media plex"
