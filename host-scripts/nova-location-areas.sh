#!/usr/bin/env bash
# nova-location-areas.sh — Nightly: add map data for newly visited US counties.
# Deployed to /usr/local/bin/ by host-scripts/install-nova-location-areas.sh, which
# substitutes the real nova-config path below.
#
# The run log and the push message get counts only. Names of visited places must not reach
# either: the log is readable in claude-dev, and ntfy messages leave this script.

set -euo pipefail

NOVA_CONFIG_DIR="@NOVA_CONFIG_DIR@"   # substituted at install time

# Same format and reason as nova_log in nova-reconcile.sh.
nova_log() {
  local rc="$1" msg="$2" name f
  name="nova-$(date +%F).log"; f="${NOVA_CONFIG_DIR}/logs/${name}"
  mkdir -p "${NOVA_CONFIG_DIR}/logs" 2>/dev/null || true
  touch "$f" 2>/dev/null && chmod 0666 "$f" 2>/dev/null || true
  ln -sfn "$name" "${NOVA_CONFIG_DIR}/logs/current.log" 2>/dev/null || true
  {
    echo "===== $(date '+%F %T') nova-location-areas.sh (pid $$, user $(id -un)) ====="
    echo "$msg"
    echo "===== exit rc=${rc} ($(date '+%F %T')) ====="
  } >>"$f" 2>/dev/null || true
}

notify() { # title body tag
  local topic domain
  topic=$(sed -n 's/^NTFY_TOPIC=//p' "${NOVA_CONFIG_DIR}/.env" | tail -1 | tr -d "\"'")
  domain=$(sed -n 's/^NOVA_DOMAIN=//p' "${NOVA_CONFIG_DIR}/.env" | tail -1 | tr -d "\"'")
  [[ -z "$topic" || -z "$domain" ]] && return 0
  curl -sf -m 20 -H "Title: $1" -H "Tags: $3" -d "$2" "https://ntfy.${domain}/${topic}" >/dev/null 2>&1 || true
}

# Only from main, as in nova-reconcile.sh. Root needs safe.directory for a user's repo.
branch=$(git -c safe.directory="${NOVA_CONFIG_DIR}" -C "${NOVA_CONFIG_DIR}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)
if [[ "$branch" != "main" && "$branch" != "master" ]]; then
  nova_log 0 "nova-location-areas: skipped — nova-config is on branch '${branch}', not main/master"
  exit 0
fi

out=$(mktemp); trap 'rm -f "$out"' EXIT
rc=0
"${NOVA_CONFIG_DIR}/location/setup.sh" auto >"$out" 2>&1 || rc=$?
cat "$out"   # journal, readable by root only
result=$(grep '^AUTO: ' "$out" | tail -1 || true)
result="${result#AUTO: }"
nova_log "$rc" "nova-location-areas: ${result:-stopped before finishing, see journalctl -u nova-location-areas}"

if [[ $rc -ne 0 ]]; then
  notify "Location map update FAILED" "${result:-See journalctl -u nova-location-areas}. The old map data is still in use." warning
elif [[ "$result" == added* ]]; then
  notify "Location map updated" "${result^}" world_map
fi
exit "$rc"
