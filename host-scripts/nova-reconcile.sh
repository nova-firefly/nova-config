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

# Runs that stop before nova.sh reach only the journal, which claude-dev cannot
# read. Append them to nova.sh's run log (/mnt/nova-logs there) in the same
# bracketed format. Best-effort: never fail the run over logging.
# Usage: nova_log <rc> <message>
nova_log() {
  local rc="$1" msg="$2"
  local name="nova-$(date +%F).log"
  local f="${NOVA_CONFIG_DIR}/logs/${name}"
  mkdir -p "${NOVA_CONFIG_DIR}/logs" 2>/dev/null || true
  touch "$f" 2>/dev/null && chmod 0666 "$f" 2>/dev/null || true
  ln -sfn "$name" "${NOVA_CONFIG_DIR}/logs/current.log" 2>/dev/null || true
  {
    echo "===== $(date '+%F %T') nova-reconcile.sh (pid $$, user $(id -un)) ====="
    echo "$msg"
    echo "===== exit rc=${rc} ($(date '+%F %T')) ====="
  } >>"$f" 2>/dev/null || true
}

# Only reconcile from main. The timer runs whatever nova.sh and compose files are
# checked out, so a feature branch on the host gets deployed every 15 minutes.
# On Dec 20 2026 the live tree was on a branch 28 commits behind main: its older
# nova.sh saw the retired dockge as "missing", ran a whole-stack `up`, and rolled
# infra back to Dec 14 config (beszel-agent lost its GPU image, wud its restart
# policy). Same guard as nova-heal.sh, including safe.directory: the timer runs as
# root but the repo is owned by the host user.
if ! CURRENT_BRANCH=$(git -c safe.directory="${NOVA_CONFIG_DIR}" -C "${NOVA_CONFIG_DIR}" \
    rev-parse --abbrev-ref HEAD 2>&1); then
  echo "nova-reconcile: FAILED — cannot read nova-config branch: ${CURRENT_BRANCH}" >&2
  nova_log 1 "nova-reconcile: FAILED — cannot read nova-config branch: ${CURRENT_BRANCH}"
  exit 1
fi
if [[ "${CURRENT_BRANCH}" != "main" && "${CURRENT_BRANCH}" != "master" ]]; then
  echo "nova-reconcile: skipped — nova-config is on branch '${CURRENT_BRANCH}', not main/master"
  nova_log 0 "nova-reconcile: skipped — nova-config is on branch '${CURRENT_BRANCH}', not main/master"
  exit 0
fi

exec "${NOVA_CONFIG_DIR}/nova.sh" reconcile
