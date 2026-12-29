#!/usr/bin/env bash
# disk-space-guard.sh — Monitor disk usage and alert via ntfy. Alert-only: it never touches downloads.
#
# Deploy:
#   sudo ./host-scripts/install-disk-space-guard.sh
#
# Reads NOVA_DOMAIN and NTFY_TOPIC from NOVA_ENV_FILE (defaults to ~/nova-config/.env).
# Override at runtime: NOVA_ENV_FILE=/path/to/.env disk-space-guard.sh
#
# State files in /run/disk-space-guard/ (ephemeral; reset on reboot):
#   crit-notified — exists while a mount is critical and the urgent alert was sent
#   warn-notified — timestamp file; suppresses repeat alerts for 4h

set -euo pipefail

# ── Configuration ────────────────────────────────────────────────────────────

WARN_PCT=85          # % used → send ntfy warning (debounced to 4h)
CRIT_PCT=92          # % used → send ntfy urgent (reminder every 4h)

# Space-separated list of mount points to monitor.
# Each is checked independently; any one hitting CRIT triggers the urgent alert.
#
# "/" and "/srv/downloads" matter as much as the media disks:
#   /               — the root LV holds every Docker volume (Sonarr/Radarr SQLite, Immich,
#                     the Postgres instances). On 2026-09-04 it hit 0 bytes free and Sonarr
#                     started returning "disk I/O error (code = IoErr (10))" on every query.
#   /srv/downloads  — the dedicated LV that now holds qBittorrent's /downloads. Filling it
#                     only breaks downloads, which is the point of splitting it out, but we
#                     still want to be told.
MONITOR_MOUNTS="/ /srv/downloads /data1 /data2 /data3"

# Source .env to get NOVA_DOMAIN, NTFY_TOPIC
NOVA_ENV_FILE="${NOVA_ENV_FILE:-${HOME}/nova-config/.env}"

STATE_DIR="/run/disk-space-guard"
CRIT_NOTIFIED_FLAG="${STATE_DIR}/crit-notified"
WARN_NOTIFIED_FLAG="${STATE_DIR}/warn-notified"
WARN_DEBOUNCE_SECONDS=$((4 * 3600))

# ── Load environment ──────────────────────────────────────────────────────────

if [[ -f "${NOVA_ENV_FILE}" ]]; then
  # shellcheck disable=SC1090
  set -o allexport; source "${NOVA_ENV_FILE}"; set +o allexport
fi

NOVA_DOMAIN="${NOVA_DOMAIN:-}"
NTFY_TOPIC="${NTFY_TOPIC:-nova-compose}"

mkdir -p "${STATE_DIR}"

# ── Helpers ───────────────────────────────────────────────────────────────────

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

ntfy() {
  local title="$1" body="$2" tags="$3" priority="${4:-default}"
  [[ -z "${NOVA_DOMAIN}" || -z "${NTFY_TOPIC}" ]] && return 0
  curl -sf \
    -H "Title: ${title}" \
    -H "Tags: ${tags}" \
    -H "Priority: ${priority}" \
    -d "${body}" \
    "https://ntfy.${NOVA_DOMAIN}/${NTFY_TOPIC}" \
    >/dev/null 2>&1 || true
}

disk_used_pct() {
  df "$1" 2>/dev/null | awk 'NR==2 {gsub(/%/,"",$5); print $5}'
}

disk_avail_human() {
  df -h "$1" 2>/dev/null | awk 'NR==2 {print $4}'
}

warn_debounced() {
  # Returns 0 (send) if no notification sent in the last WARN_DEBOUNCE_SECONDS
  if [[ -f "${WARN_NOTIFIED_FLAG}" ]]; then
    local last_notified
    last_notified=$(cat "${WARN_NOTIFIED_FLAG}")
    local now
    now=$(date +%s)
    if (( now - last_notified < WARN_DEBOUNCE_SECONDS )); then
      return 1
    fi
  fi
  return 0
}

# ── Main ──────────────────────────────────────────────────────────────────────

highest_pct=0
critical_mounts=()
warn_mounts=()

for mount in ${MONITOR_MOUNTS}; do
  # Skip mounts that don't exist on this host
  [[ -d "${mount}" ]] || continue

  pct=$(disk_used_pct "${mount}")
  [[ -z "${pct}" ]] && continue

  if (( pct >= CRIT_PCT )); then
    critical_mounts+=("${mount}(${pct}%)")
  elif (( pct >= WARN_PCT )); then
    avail=$(disk_avail_human "${mount}")
    warn_mounts+=("${mount}(${pct}%, ${avail} free)")
  fi

  (( pct > highest_pct )) && highest_pct=${pct}
done

# ── Critical path: urgent alert, then a reminder every WARN_DEBOUNCE_SECONDS ───

if (( ${#critical_mounts[@]} > 0 )); then
  mounts_str="${critical_mounts[*]}"
  log "CRITICAL: ${mounts_str}"

  if [[ ! -f "${CRIT_NOTIFIED_FLAG}" ]]; then
    touch "${CRIT_NOTIFIED_FLAG}"
    ntfy \
      "Disk Critical" \
      "Disks at: ${mounts_str}. Free up space; downloads are still running." \
      "rotating_light" \
      "urgent"
    date +%s > "${WARN_NOTIFIED_FLAG}"
  elif warn_debounced; then
    ntfy \
      "Disk Still Critical" \
      "Disks at: ${mounts_str}. Free up space; downloads are still running." \
      "rotating_light" \
      "high"
    date +%s > "${WARN_NOTIFIED_FLAG}"
  fi

# ── Recovery path: back below critical ────────────────────────────────────────

elif [[ -f "${CRIT_NOTIFIED_FLAG}" ]]; then
  log "Disk usage back below ${CRIT_PCT}%"
  rm -f "${CRIT_NOTIFIED_FLAG}" "${WARN_NOTIFIED_FLAG}"

  ntfy \
    "Disk Space Recovered" \
    "Disk usage back below ${CRIT_PCT}%." \
    "white_check_mark" \
    "default"

# ── Warning path: notify only ─────────────────────────────────────────────────

elif (( ${#warn_mounts[@]} > 0 )); then
  if warn_debounced; then
    mounts_str="${warn_mounts[*]}"
    log "WARNING: ${mounts_str}"
    ntfy \
      "Disk Space Warning" \
      "Getting full: ${mounts_str}" \
      "warning" \
      "default"
    date +%s > "${WARN_NOTIFIED_FLAG}"
  fi

# ── All clear ────────────────────────────────────────────────────────────────

else
  # Clear warn debounce flag when everything is healthy again
  rm -f "${WARN_NOTIFIED_FLAG}"
  log "OK: all mounts below ${WARN_PCT}% (highest: ${highest_pct}%)"
fi
