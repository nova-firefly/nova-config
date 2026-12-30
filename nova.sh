#!/bin/bash
# nova.sh - Manage all docker compose stacks
# Usage: ./nova.sh [command] [stack] [extra args...]
#
# Commands:
#   init      Create required networks and external volumes (run once before first up)
#   up        Start stack(s)
#   down      Stop stack(s)
#   pull      Pull latest images
#   update    Pull + restart stack(s)
#   recreate  Full down, rebuild images, then up — targets whole stack or single service
#   logs      View logs (-f to follow)
#   ps        List running containers
#   health    Show containers not in a healthy state
#   config    Validate compose files
#   restart   Restart stack or single service (picks up config changes, no pull/rebuild)
#   orphans   Find all containers (running + stopped) not defined in any stack and offer to remove them
#   reconcile Recreate containers that are missing (not just stopped). Acts only on the
#             missing services; a missing Sablier app is created but left stopped.
#             Also flags (never starts) containers that have stopped unexpectedly.
#   heal      Like `up --no-recreate` but skips sleeping apps (sablier.enable=true, which
#             Sablier idle-stops) and one-shots (restart: "no", exit 0 when done) so it
#             never fights Sablier or re-runs finished jobs. Used by nova-heal timer.
#             A failing stack does not stop the run — the rest are still healed and
#             the command exits 1 at the end, naming the failures.
#
# Stack names: infra, dns, tailscale, authelia, media, immich, home, backup, gaming, dev, tools, movienight, movienight-test, strava-hevy, mcp, location (last two opt-in)
# Omit stack name to apply to all stacks.
#
# Examples:
#   ./nova.sh init                  # Bootstrap: create networks + volumes before first up
#   ./nova.sh up                    # Start all stacks
#   ./nova.sh up media              # Start media stack
#   ./nova.sh logs media -f         # Follow media stack logs
#   ./nova.sh down                  # Stop all stacks
#   ./nova.sh restart media         # Restart media stack (picks up config changes)
#   ./nova.sh restart media kometa  # Restart only kometa service in media stack
#   ./nova.sh update infra          # Pull + restart infra stack
#   ./nova.sh recreate dev          # Full rebuild and restart dev stack
#   ./nova.sh recreate infra beszel    # Recreate only the beszel service in infra
#   ./nova.sh health                # Show unhealthy/starting containers + host-script DRIFT
#   ./nova.sh orphans               # Find and optionally remove containers no longer in config
#   ./nova.sh reconcile             # Detect + recreate any missing containers across all stacks
#   ./nova.sh heal                  # Start missing/stopped containers, but leave Sablier idle-stops alone

set -euo pipefail
cd "$(dirname "$0")"

# Load .env so NOVA_DOMAIN and NTFY_TOPIC are available to the shell
if [[ -f .env ]]; then
  # shellcheck disable=SC1091
  set -o allexport; source .env; set +o allexport
fi

# WUD bind-mounts ${NOVA_CONFIG_PATH}:/compose to recreate containers via docker-compose triggers.
# If it points elsewhere, WUD's recreated containers will have bind-mount sources from a
# different directory than this script uses — silent and very confusing to debug.
if [[ -n "${NOVA_CONFIG_PATH:-}" && "$(realpath "${NOVA_CONFIG_PATH}")" != "$(pwd)" ]]; then
  echo "WARNING: NOVA_CONFIG_PATH=${NOVA_CONFIG_PATH} does not match nova.sh location $(pwd)" >&2
  echo "         WUD and nova.sh will reference different compose paths. Fix .env." >&2
fi

ALL_STACKS=(infra dns tailscale authelia media immich home backup gaming dev tools movienight movienight-test strava-hevy mcp location)

# Stacks excluded from reconcile — intentionally transient or CI-only stacks
RECONCILE_SKIP_STACKS=(movienight-test)

# --- ntfy notification helper ---
# Publishes a push notification to ntfy when a mutating compose command runs.
# Requires NTFY_TOPIC (and NOVA_DOMAIN) to be set in .env; silently no-ops otherwise.

ntfy_notify() {
  local title="$1" body="$2" tags="$3" priority="${4:-default}"
  [[ -z "${NTFY_TOPIC:-}" || -z "${NOVA_DOMAIN:-}" ]] && return 0
  curl -sf \
    -H "Title: ${title}" \
    -H "Tags: ${tags}" \
    -H "Priority: ${priority}" \
    -d "${body}" \
    "https://ntfy.${NOVA_DOMAIN}/${NTFY_TOPIC}" \
    >/dev/null 2>&1 || true  # never let a failed notification break the script
}

# Set this variable in mutating case blocks to enable ntfy on exit.
# The trap fires on both clean exit and error, so both success and failure are covered.
_NTFY_TITLE=""

# Optional extra context appended to the FAILED notification body — set it before
# exiting non-zero so the push says *which* stacks broke, not just "exit 1".
_NTFY_DETAIL=""

_ntfy_on_exit() {
  local rc=$?
  # Run footer for the log file (see "Run logging" below). Emitted before the
  # _NTFY_TITLE early-out so every command gets a footer, not just mutating ones.
  # if, not `[[ ]] &&`: the && form returns 1 when logging is off, which under
  # set -e would abort this trap before the ntfy notification below ever fires.
  if [[ -n "${NOVA_LOG_FILE:-}" ]]; then
    echo "===== exit rc=${rc} ($(date '+%F %T')) ====="
  fi
  [[ -z "${_NTFY_TITLE:-}" ]] && return
  if [[ $rc -eq 0 ]]; then
    ntfy_notify "${_NTFY_TITLE}" "Completed $(date '+%Y-%m-%d %H:%M:%S')" "white_check_mark" "default"
  else
    ntfy_notify "${_NTFY_TITLE} FAILED" "Failed (exit ${rc}) at $(date '+%Y-%m-%d %H:%M:%S')${_NTFY_DETAIL:+ — ${_NTFY_DETAIL}}" "warning" "high"
  fi
}
trap _ntfy_on_exit EXIT

# --- Ensure shared networks exist ---

ensure_traefik_network() {
  docker network create traefik_default 2>/dev/null || true
}

ensure_socket_proxy_network() {
  docker network create socket_proxy 2>/dev/null || true
}

ensure_internal_webhook_network() {
  # internal: true — containers on this network have no internet egress.
  # Shared between internal-webhook (media stack) and authorised caller containers.
  docker network create --internal internal_webhook 2>/dev/null || true
}

ensure_traefik_mcp_network() {
  # Only traefik (infra) and pomerium (mcp) join this. Not --internal: pomerium must
  # fetch Claude's client metadata. Name sorts after traefik_default on purpose, see
  # context/mcp.md "Networks".
  docker network create traefik_mcp 2>/dev/null || true
}

ensure_location_mcp_network() {
  # Only mcp-token-proxy (mcp) and location-gateway (location) join this. External, so
  # either stack starts without the other. See context/mcp.md "Networks".
  docker network create --internal location_mcp 2>/dev/null || true
}

# --- Extract external volume names from a compose file ---
# Scans for volumes blocks and prints keys that have external: true beneath them.

get_external_volumes() {
  local file="$1"
  awk '
    /^volumes:/ { in_volumes=1; next }
    in_volumes && /^[a-zA-Z]/ { in_volumes=0 }
    in_volumes && /^  [a-zA-Z_-]/ { gsub(/:/, "", $1); current=$1 }
    in_volumes && /external: true/ { print current }
  ' "$file"
}

# --- Return service names labelled sablier.enable=true in a compose file ---
# Used by `heal` to skip services that Sablier intentionally idle-stops.
# Relies on this project's convention: services are declared with 2-space
# indent under `services:`, labels are `sablier.enable: "true"`.

get_sablier_services() {
  local file="$1"
  awk '
    /^  [a-zA-Z0-9_-]+:$/ { name=$1; sub(":$","",name); current=name }
    /sablier\.enable: *"?true"?/ { print current }
  ' "$file" | sort -u
}

# --- Return one-shot services (restart: "no") in a compose file ---
# These run a job and exit 0 (e.g. gaming/minecraft-extensions). `heal` must not
# start them: an exited one-shot is finished, not crashed, and re-running it every
# timer tick showed up as a phantom "recovered" container.

get_oneshot_services() {
  local file="$1"
  awk '
    /^  [a-zA-Z0-9_-]+:$/ { name=$1; sub(":$","",name); current=name }
    /^    restart: *"?no"?[[:space:]]*$/ { print current }
  ' "$file" | sort -u
}

# --- Print the container name if a service has stopped unexpectedly ---
# Used by `reconcile`, for services that are meant to be running (not Sablier apps
# or one-shots). Prints nothing if any container of the service is up, or if it
# stopped under 5 minutes ago: a restart or update in progress looks the same.
# "restarting" is left to Docker's restart policy.

STOPPED_GRACE_SECONDS=300

get_stopped_container() {
  local project="$1" svc="$2" rows name state created finished ts newest=0
  rows=$(docker ps -a \
    --filter "label=com.docker.compose.project=${project}" \
    --filter "label=com.docker.compose.service=${svc}" \
    --filter "label=com.docker.compose.oneoff=False" \
    --format '{{.Names}} {{.State}}' 2>/dev/null) || return 0
  [[ -z "$rows" ]] && return 0
  while read -r name state; do
    case "$state" in exited|created|dead) ;; *) return 0 ;; esac
  done <<<"$rows"

  name="${rows%% *}"
  # A never-started container has a zero FinishedAt, so take the later of the two.
  read -r created finished < <(docker inspect \
    --format '{{.Created}} {{.State.FinishedAt}}' "$name" 2>/dev/null) || return 0
  for ts in "$created" "$finished"; do
    ts=$(date -d "$ts" +%s 2>/dev/null) || continue
    if (( ts > newest )); then newest=$ts; fi
  done
  if (( $(date +%s) - newest >= STOPPED_GRACE_SECONDS )); then echo "$name"; fi
}

# --- Warn when the installed host-scripts copies differ from this checkout ---
# The timers run /usr/local/bin copies that the install-*.sh scripts render once.
# A stale nova-heal.sh kept running plain `nova.sh up` for weeks after `heal`
# existed, waking every Sablier app each tick. Prints nothing when all match or
# the units aren't installed.

check_host_script_drift() {
  local repo_dir
  repo_dir="$(pwd)"
  local pair src dst
  for pair in \
    "host-scripts/nova-heal.sh:/usr/local/bin/nova-heal.sh" \
    "host-scripts/nova-heal.service:/etc/systemd/system/nova-heal.service" \
    "host-scripts/nova-heal.timer:/etc/systemd/system/nova-heal.timer" \
    "host-scripts/nova-reconcile.sh:/usr/local/bin/nova-reconcile.sh" \
    "host-scripts/nova-reconcile.service:/etc/systemd/system/nova-reconcile.service" \
    "host-scripts/nova-reconcile.timer:/etc/systemd/system/nova-reconcile.timer" \
    "host-scripts/nova-location-areas.sh:/usr/local/bin/nova-location-areas.sh" \
    "host-scripts/nova-location-areas.service:/etc/systemd/system/nova-location-areas.service" \
    "host-scripts/nova-location-areas.timer:/etc/systemd/system/nova-location-areas.timer"; do
    src="${pair%%:*}"; dst="${pair#*:}"
    [[ -f "$src" && -f "$dst" ]] || continue
    if ! cmp -s <(sed "s|@NOVA_CONFIG_DIR@|${repo_dir}|g" "$src") "$dst"; then
      echo "DRIFT: ${dst} differs from ${src} — rerun its host-scripts/install-*.sh"
    fi
  done
}

# --- Collect all container_name values defined across every stack file ---
# Returns one name per line. Relies on explicit container_name: labels (project convention).

get_defined_containers() {
  for s in "${ALL_STACKS[@]}"; do
    local file="${s}/compose.yaml"
    [[ -f "$file" ]] || continue
    grep 'container_name:' "$file" \
      | sed 's/.*container_name: *"\?\([^"]*\)"\?.*/\1/'
  done
}

# --- Remove containers that would block a stack bring-up ---
# Force-removes containers whose names are declared in the compose file but are
# NOT owned by this compose project (stale, renamed, or manually created).
# Containers already tracked under the correct project are left for compose to
# handle naturally (no-op or recreate). Prevents "name already in use" errors.

remove_conflicting_containers() {
  local stack="$1"
  local file="${stack}/compose.yaml"
  [[ -f "$file" ]] || return 0

  # Derive project name from the 'name:' field in the compose file
  local project_name
  project_name=$(grep '^name:' "$file" | awk '{print $2}' | tr -d '"' | head -1)
  [[ -z "$project_name" ]] && project_name="$stack"

  while IFS= read -r cname; do
    [[ -z "$cname" ]] && continue
    if docker inspect "$cname" &>/dev/null 2>&1; then
      local owner
      owner=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$cname" 2>/dev/null || true)
      if [[ "$owner" != "$project_name" ]]; then
        echo "    [pre-clean] removing stale container '$cname' (owner: ${owner:-unmanaged})"
        docker rm -f "$cname" &>/dev/null
      fi
    fi
  done < <(grep 'container_name:' "$file" | sed 's/.*container_name: *"\?\([^"]*\)"\?.*/\1/')
}

# --- Compose file builder ---

get_compose_args() {
  local stack="$1"
  local base_file="${stack}/compose.yaml"

  if [[ ! -f "$base_file" ]]; then
    echo "Error: Stack '$stack' not found ($base_file)" >&2
    return 1
  fi

  echo "-f $base_file"
}

# --- Run compose command ---

run_compose() {
  local cmd="$1"
  local stack="$2"
  shift 2

  local compose_args
  compose_args=$(get_compose_args "$stack") || return 1

  # A stack whose services all sit behind an inactive compose profile (mcp) has nothing
  # to start, and compose calls that an error ("no service selected"). Only skip when
  # `config` succeeds: a broken file must still fail loudly below.
  if [[ "$cmd" == "up" || "$cmd" == "restart" ]]; then
    local active
    # shellcheck disable=SC2086
    if active=$(docker compose $compose_args config --services 2>/dev/null) && [[ -z "$active" ]]; then
      echo "    [skip] ${stack}: no active services (see COMPOSE_PROFILES in .env)"
      return 0
    fi
  fi

  # shellcheck disable=SC2086
  docker compose $compose_args "$cmd" "$@"
}

# --- Show usage if no args ---

if [[ $# -lt 1 ]]; then
  head -30 "$0" | grep '^#' | sed 's/^# \?//'
  exit 0
fi

CMD="$1"
shift 1
# If next arg is present and doesn't start with '-', treat it as the stack name.
# Flags like --no-recreate are extra args passed through to docker compose, not stack names.
STACK=""
if [[ -n "${1:-}" && ! "${1:-}" =~ ^- ]]; then
  STACK="$1"
  shift
fi

# --- Run logging ---
# Tee this run to ${NOVA_LOG_DIR}/nova-YYYY-MM-DD.log so claude-dev — which binds this
# directory read-only at /mnt/nova-logs — can debug failed heal/reconcile/up runs.
# Skipped for `logs` (follows forever) and `config` (prints resolved secrets).
# Every step is best-effort: an unwritable log dir must never break stack management.
NOVA_LOG_DIR="${NOVA_LOG_DIR:-$(pwd)/logs}"
NOVA_LOG_FILE=""
if [[ "${NOVA_LOG:-1}" == "1" && "$CMD" != "logs" && "$CMD" != "config" ]]; then
  mkdir -p "$NOVA_LOG_DIR" 2>/dev/null || true
  if [[ -w "$NOVA_LOG_DIR" ]]; then
    _log_name="nova-$(date +%F).log"
    NOVA_LOG_FILE="${NOVA_LOG_DIR}/${_log_name}"
    # 0666 because the nova-heal/nova-reconcile timers run as root while interactive
    # runs are the host user — whoever creates the file first must not lock the other out.
    touch "$NOVA_LOG_FILE" 2>/dev/null && chmod 0666 "$NOVA_LOG_FILE" 2>/dev/null || true
    # Relative symlink so it also resolves inside the container's /mnt/nova-logs bind.
    ln -sfn "$_log_name" "${NOVA_LOG_DIR}/current.log" 2>/dev/null || true
    find "$NOVA_LOG_DIR" -maxdepth 1 -name 'nova-*.log' -mtime +14 -delete 2>/dev/null || true
    if [[ -w "$NOVA_LOG_FILE" ]]; then
      # tee, not redirect: stdout still reaches the terminal, and nova-heal.sh's
      # `nova.sh heal | tee` + PIPESTATUS logic keeps working unchanged.
      exec > >(tee -a "$NOVA_LOG_FILE") 2>&1
      # ${*:+ $*} appends the remaining args (service name, --no-recreate, ...) only
      # when there are any, so `restart media` and `restart media kometa` are told
      # apart in the log instead of producing identical headers.
      echo "===== $(date '+%F %T') nova.sh ${CMD} ${STACK:-all}${*:+ $*} (pid $$, user $(id -un)) ====="
    else
      NOVA_LOG_FILE=""
    fi
  fi
fi

# --- Handle commands ---

case "$CMD" in
  down)
    _NTFY_TITLE="nova down ${STACK:-all}"
    if [[ -z "$STACK" ]]; then
      for s in "${ALL_STACKS[@]}"; do
        echo "==> $s"
        run_compose down "$s" "$@"
      done
    else
      echo "==> $STACK"
      run_compose down "$STACK" "$@"
    fi
    ;;

  up)
    # Allow callers (e.g. nova-heal) to suppress the exit notification and handle it themselves
    [[ -z "${NOVA_SUPPRESS_NOTIFY:-}" ]] && _NTFY_TITLE="nova up ${STACK:-all}"
    ensure_traefik_network
    ensure_socket_proxy_network
    ensure_internal_webhook_network
    ensure_traefik_mcp_network
    ensure_location_mcp_network
    if [[ -z "$STACK" ]]; then
      for s in "${ALL_STACKS[@]}"; do
        echo "==> $s"
        remove_conflicting_containers "$s"
        run_compose "$CMD" "$s" "$@" -d
      done
    else
      echo "==> $STACK"
      remove_conflicting_containers "$STACK"
      run_compose "$CMD" "$STACK" "$@" -d
    fi
    ;;

  pull|ps|config)
    if [[ -z "$STACK" ]]; then
      for s in "${ALL_STACKS[@]}"; do
        echo "==> $s"
        run_compose "$CMD" "$s" "$@"
      done
    else
      echo "==> $STACK"
      run_compose "$CMD" "$STACK" "$@"
    fi
    ;;

  update)
    _NTFY_TITLE="nova update ${STACK:-all}"
    ensure_traefik_network
    ensure_socket_proxy_network
    ensure_internal_webhook_network
    ensure_traefik_mcp_network
    ensure_location_mcp_network
    if [[ -z "$STACK" ]]; then
      for s in "${ALL_STACKS[@]}"; do
        echo "==> $s"
        run_compose pull "$s" "$@"
        remove_conflicting_containers "$s"
        run_compose up "$s" -d "$@"
      done
    else
      echo "==> $STACK"
      run_compose pull "$STACK" "$@"
      remove_conflicting_containers "$STACK"
      run_compose up "$STACK" -d "$@"
    fi
    ;;

  recreate)
    _NTFY_TITLE="nova recreate ${STACK:-all}"
    ensure_traefik_network
    ensure_socket_proxy_network
    ensure_internal_webhook_network
    ensure_traefik_mcp_network
    ensure_location_mcp_network
    # Optional third argument: single service name within the stack
    SERVICE=""
    if [[ -n "${1:-}" && ! "${1:-}" =~ ^- ]]; then
      SERVICE="$1"
      shift
      _NTFY_TITLE="nova recreate ${STACK:-all}/${SERVICE}"
    fi
    if [[ -z "$STACK" ]]; then
      for s in "${ALL_STACKS[@]}"; do
        echo "==> $s: down"
        run_compose down "$s"
        echo "==> $s: build"
        run_compose build "$s" --pull --no-cache "$@"
        echo "==> $s: up"
        run_compose up "$s" -d "$@"
      done
    elif [[ -n "$SERVICE" ]]; then
      echo "==> $STACK/$SERVICE: stop"
      run_compose stop "$STACK" "$SERVICE"
      echo "==> $STACK/$SERVICE: rm"
      run_compose rm "$STACK" -f "$SERVICE"
      echo "==> $STACK/$SERVICE: build"
      run_compose build "$STACK" "$SERVICE" --pull --no-cache "$@"
      echo "==> $STACK/$SERVICE: up"
      run_compose up "$STACK" -d "$SERVICE" "$@"
    else
      echo "==> $STACK: down"
      run_compose down "$STACK"
      echo "==> $STACK: build"
      run_compose build "$STACK" --pull --no-cache "$@"
      echo "==> $STACK: up"
      run_compose up "$STACK" -d "$@"
    fi
    ;;

  restart)
    _NTFY_TITLE="nova restart ${STACK:-all}"
    if [[ -z "$STACK" ]]; then
      for s in "${ALL_STACKS[@]}"; do
        echo "==> $s"
        run_compose restart "$s" "$@"
      done
    else
      # Optional third argument: single service name within the stack
      SERVICE=""
      if [[ -n "${1:-}" && ! "${1:-}" =~ ^- ]]; then
        SERVICE="$1"
        shift
        _NTFY_TITLE="nova restart ${STACK}/${SERVICE}"
      fi
      echo "==> $STACK${SERVICE:+/$SERVICE}"
      run_compose restart "$STACK" ${SERVICE:+"$SERVICE"} "$@"
    fi
    ;;

  logs)
    if [[ -z "$STACK" ]]; then
      echo "Error: specify a stack for logs (e.g. ./nova.sh logs media -f)" >&2
      exit 1
    fi
    run_compose logs "$STACK" "$@"
    ;;

  init)
    # Create the log dir first: if the dev stack starts before it exists, Docker
    # creates the bind source as root:root and nova.sh can no longer write into it.
    mkdir -p "$NOVA_LOG_DIR" 2>/dev/null || true
    echo "==> Creating shared networks..."
    ensure_traefik_network
    ensure_socket_proxy_network
    ensure_internal_webhook_network
    ensure_traefik_mcp_network
    ensure_location_mcp_network
    echo "==> Creating external volumes for all stacks..."
    for s in "${ALL_STACKS[@]}"; do
      file="${s}/compose.yaml"
      [[ ! -f "$file" ]] && continue
      while IFS= read -r vol; do
        [[ -z "$vol" ]] && continue
        if docker volume inspect "$vol" &>/dev/null; then
          echo "    [exists]  $vol"
        else
          docker volume create "$vol"
          echo "    [created] $vol"
        fi
      done < <(get_external_volumes "$file")
    done
    echo "==> Init complete. Run ./nova.sh up to start all stacks."
    ;;

  health)
    echo "==> Container health overview ($(date '+%Y-%m-%d %H:%M:%S')):"
    echo ""
    # Show all containers with health status; flag non-healthy ones
    docker ps --format "{{.Names}}\t{{.Status}}" | sort | while IFS=$'\t' read -r name status; do
      if [[ "$status" == *"(healthy)"* ]]; then
        printf "  %-40s %s\n" "$name" "$status"
      else
        printf "  %-40s %s  <--\n" "$name" "$status"
      fi
    done
    echo ""
    # Summary of non-healthy containers
    unhealthy=$(docker ps --filter "health=unhealthy" --format "{{.Names}}" | sort)
    starting=$(docker ps --filter "health=starting" --format "{{.Names}}" | sort)
    [[ -n "$unhealthy" ]] && echo "UNHEALTHY: $unhealthy"
    [[ -n "$starting"  ]] && echo "STARTING:  $starting"
    [[ -z "$unhealthy" && -z "$starting" ]] && echo "All containers with healthchecks are healthy."
    check_host_script_drift
    ;;

  orphans)
    echo "==> Scanning for all containers (running + stopped) not defined in any stack..."
    # Build lookup of defined container names
    defined=$(get_defined_containers | sort)
    all_containers=$(docker ps -a --format "{{.Names}}" | sort)

    orphan_list=()
    while IFS= read -r name; do
      if ! grep -qxF "$name" <(echo "$defined"); then
        orphan_list+=("$name")
      fi
    done <<< "$all_containers"

    if [[ ${#orphan_list[@]} -eq 0 ]]; then
      echo "No orphaned containers found."
      exit 0
    fi

    echo ""
    echo "Found ${#orphan_list[@]} container(s) not in any stack:"
    for name in "${orphan_list[@]}"; do
      image=$(docker inspect --format '{{.Config.Image}}' "$name" 2>/dev/null || echo "unknown")
      status=$(docker inspect --format '{{.State.Status}}' "$name" 2>/dev/null || echo "unknown")
      printf "  %-35s  %-12s  %s\n" "$name" "$status" "$image"
    done
    echo ""

    read -rp "Stop and remove all of the above? [y/N] " confirm
    if [[ "$confirm" =~ ^[Yy]$ ]]; then
      for name in "${orphan_list[@]}"; do
        echo "  Stopping $name..."
        docker stop "$name" 2>/dev/null || true
        echo "  Removing $name..."
        docker rm "$name"
      done
      echo "Done."
    else
      echo "Aborted — no containers removed."
    fi
    ;;

  heal)
    # Like `up --no-recreate` but excludes services labelled sablier.enable=true
    # per stack. Sablier stops those for idle; heal must not restart them or it
    # fights Sablier every timer tick (see context/patterns.md, Sablier section).
    [[ -z "${NOVA_SUPPRESS_NOTIFY:-}" ]] && _NTFY_TITLE="nova heal"
    ensure_traefik_network
    ensure_socket_proxy_network
    ensure_internal_webhook_network
    ensure_traefik_mcp_network
    ensure_location_mcp_network

    heal_failed=()

    for s in "${ALL_STACKS[@]}"; do
      file="${s}/compose.yaml"
      [[ -f "$file" ]] || continue

      # Skip sleeping apps (Sablier idle-stops them) and one-shots (exit 0 when done).
      mapfile -t skip_svcs < <({ get_sablier_services "$file"; get_oneshot_services "$file"; } | sort -u)
      mapfile -t all_svcs < <(docker compose -f "$file" config --services 2>/dev/null || true)
      [[ ${#all_svcs[@]} -eq 0 ]] && continue

      keep=()
      skipped=()
      for svc in "${all_svcs[@]}"; do
        skip=0
        for ss in "${skip_svcs[@]:-}"; do
          [[ "$svc" == "$ss" ]] && { skip=1; break; }
        done
        if [[ $skip -eq 0 ]]; then keep+=("$svc"); else skipped+=("$svc"); fi
      done

      [[ ${#keep[@]} -eq 0 ]] && continue

      echo "==> $s"
      [[ ${#skipped[@]} -gt 0 ]] && echo "  [skip] sleeping/one-shot: ${skipped[*]}"
      # if, not a bare call: under `set -e` one broken stack aborts the loop and
      # silently skips every stack after it in ALL_STACKS — a single unpullable
      # image left five stacks unhealed for weeks. Record it and keep going, the
      # same way reconcile does, then fail at the end so the run still alerts.
      # --no-deps: every long-running dependency is already in keep[] and started
      # as itself. Without it, a skipped one-shot came back as a dependency —
      # `minecraft` depends_on minecraft-extensions (service_completed_successfully),
      # so the job re-ran and showed as "recovered" every tick. Reconcile still
      # pulls deps in when a service is genuinely missing.
      if ! { remove_conflicting_containers "$s" && run_compose up "$s" --no-recreate --no-deps -d "${keep[@]}"; }; then
        echo "  [ERROR]  ${s}: heal failed — continuing with remaining stacks"
        heal_failed+=("$s")
      fi
    done

    echo ""
    if [[ ${#heal_failed[@]} -gt 0 ]]; then
      echo "==> Heal finished with errors: ${heal_failed[*]}"
      _NTFY_DETAIL="failed stacks: ${heal_failed[*]}"
      exit 1
    fi
    echo "==> Heal complete — all stacks processed."
    ;;

  reconcile)
    echo "==> Reconcile: checking all stacks for missing or stopped containers ($(date '+%Y-%m-%d %H:%M:%S'))..."
    ensure_traefik_network
    ensure_socket_proxy_network
    ensure_internal_webhook_network
    ensure_traefik_mcp_network
    ensure_location_mcp_network

    recovered_stacks=()
    failed_stacks=()
    stopped_containers=()

    for s in "${ALL_STACKS[@]}"; do
      # Skip intentionally transient/CI stacks
      [[ " ${RECONCILE_SKIP_STACKS[*]} " == *" ${s} "* ]] && {
        printf "  [skip] %s\n" "$s"
        continue
      }

      file="${s}/compose.yaml"
      [[ -f "$file" ]] || continue

      # Derive the compose project name (matches com.docker.compose.project label)
      project_name=$(grep '^name:' "$file" | awk '{print $2}' | tr -d '"' | head -1)
      [[ -z "$project_name" ]] && project_name="$s"

      # Get services defined in this stack
      mapfile -t services < <(docker compose -f "$file" config --services 2>/dev/null || true)
      [[ ${#services[@]} -eq 0 ]] && continue

      # Expected to be stopped: sleeping Sablier apps and finished one-shots.
      mapfile -t idle_svcs < <({ get_sablier_services "$file"; get_oneshot_services "$file"; } | sort -u)

      missing_services=()
      stopped_here=()
      for svc in "${services[@]}"; do
        # Check whether ANY container exists (running or stopped) for this service
        existing=$(docker ps -a \
          --filter "label=com.docker.compose.project=${project_name}" \
          --filter "label=com.docker.compose.service=${svc}" \
          --format "{{.Names}}" 2>/dev/null | head -1)
        if [[ -z "$existing" ]]; then
          missing_services+=("$svc")
        elif ! printf '%s\n' "${idle_svcs[@]:-}" | grep -qxF "$svc"; then
          stopped_name=$(get_stopped_container "$project_name" "$svc")
          if [[ -n "$stopped_name" ]]; then stopped_here+=("$stopped_name"); fi
        fi
      done

      # Flag only. Starting it could undo a deliberate `docker stop` (see
      # context/restore.md); nova-heal starts stopped containers every 3h.
      if [[ ${#stopped_here[@]} -gt 0 ]]; then
        echo "  [STOPPED] ${s}: ${stopped_here[*]}"
        stopped_containers+=("${stopped_here[@]}")
      fi

      if [[ ${#missing_services[@]} -gt 0 ]]; then
        echo "  [MISSING] ${s}: ${missing_services[*]}"
        remove_conflicting_containers "$s"

        # Act only on the missing services. A whole-stack `up -d` here also
        # started every Sablier-stopped app in the stack. A missing sleeping app
        # is only created (stopped), so Sablier wakes it on the next visit.
        mapfile -t sablier_svcs < <(get_sablier_services "$file")
        to_start=()
        to_create=()
        for svc in "${missing_services[@]}"; do
          if printf '%s\n' "${sablier_svcs[@]:-}" | grep -qxF "$svc"; then
            to_create+=("$svc")
          else
            to_start+=("$svc")
          fi
        done

        reconcile_ok=1
        if [[ ${#to_start[@]} -gt 0 ]]; then
          run_compose up "$s" -d --no-recreate "${to_start[@]}" || reconcile_ok=0
        fi
        if [[ ${#to_create[@]} -gt 0 ]]; then
          echo "  [create] ${s}: ${to_create[*]} (sleeping — left stopped for Sablier)"
          run_compose create "$s" --no-recreate "${to_create[@]}" || reconcile_ok=0
        fi

        if [[ $reconcile_ok -eq 1 ]]; then
          recovered_stacks+=("${s}(${missing_services[*]})")
        else
          failed_stacks+=("$s")
          echo "  [ERROR]   ${s}: compose up -d failed — manual intervention may be needed"
          ntfy_notify \
            "nova reconcile: FAILED ${s}" \
            "compose up -d failed for ${s}. Missing: ${missing_services[*]}" \
            "warning" \
            "urgent"
        fi
      elif [[ ${#stopped_here[@]} -eq 0 ]]; then
        printf "  [ok]  %s\n" "$s"
      fi
    done

    echo ""
    if [[ ${#recovered_stacks[@]} -gt 0 ]]; then
      recovered_str=$(printf '%s, ' "${recovered_stacks[@]}")
      recovered_str="${recovered_str%, }"
      echo "==> Self-healed: ${recovered_str}"
      ntfy_notify \
        "nova self-heal: containers recovered" \
        "Recreated missing containers: ${recovered_str}" \
        "ambulance,white_check_mark" \
        "high"
    fi
    if [[ ${#failed_stacks[@]} -gt 0 ]]; then
      echo "==> Reconcile failed for: ${failed_stacks[*]}"
    fi

    # Notify only for containers that were not already stopped on the last run,
    # or one long outage would push every 15 minutes.
    stopped_state="${NOVA_LOG_DIR}/reconcile-stopped"
    new_stopped=()
    for c in "${stopped_containers[@]}"; do
      grep -qxF "$c" "$stopped_state" 2>/dev/null || new_stopped+=("$c")
    done
    # 0666 for the same reason as the run log: root timer and host user both write it.
    { printf '%s\n' "${stopped_containers[@]}" >"$stopped_state" \
      && chmod 0666 "$stopped_state"; } 2>/dev/null || true
    if [[ ${#stopped_containers[@]} -gt 0 ]]; then
      echo "==> Stopped unexpectedly (not restarted): ${stopped_containers[*]}"
    fi
    if [[ ${#new_stopped[@]} -gt 0 ]]; then
      ntfy_notify \
        "nova reconcile: container stopped" \
        "Stopped unexpectedly: ${new_stopped[*]}. Reconcile does not start these; nova-heal tries every 3h." \
        "warning" \
        "high"
    fi

    if [[ ${#recovered_stacks[@]} -eq 0 && ${#failed_stacks[@]} -eq 0 && ${#stopped_containers[@]} -eq 0 ]]; then
      echo "==> All stacks healthy — no recovery needed."
    fi
    ;;

  *)
    echo "Unknown command: $CMD" >&2
    echo "Run ./nova.sh with no args for usage." >&2
    exit 1
    ;;
esac
