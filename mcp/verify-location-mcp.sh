#!/usr/bin/env bash
# Non-destructive security check for the Dawarich MCP connector (context/location.md
# "Asking Claude"). Never searches, opens or prints location data: the only call that
# reaches Dawarich is `initialize`, which returns its name and version. Prints status
# codes and settings, never keys.
#
# Run on the nova host (the dev containers can't use `docker exec`):
#   ./mcp/verify-location-mcp.sh
#
# Exits 1 if anything fails, including: a missing or wrong key is accepted, another
# Dawarich path is reachable, or Pomerium allows any tool besides search_visits. It can't
# test Claude's own sign-in; that needs you.
set -uo pipefail
set +x   # never trace: keys pass through here

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/.." || exit 1

# Read single values instead of sourcing .env, so nothing in it runs or is exported.
env_value() {
  local v
  v="$(grep -E "^$1=" .env 2>/dev/null | tail -n 1)"
  v="${v#*=}"; v="${v%$'\r'}"
  case "$v" in
    \"*\") v="${v#\"}"; v="${v%\"}" ;;
    \'*\') v="${v#\'}"; v="${v%\'}" ;;
  esac
  printf '%s' "$v"
}

NOVA_DOMAIN="$(env_value NOVA_DOMAIN)"
LOCATION_MCP_KEY="$(env_value LOCATION_MCP_KEY)"
[[ -n "$NOVA_DOMAIN" ]]      || { echo "NOVA_DOMAIN is not set in .env" >&2; exit 1; }
[[ -n "$LOCATION_MCP_KEY" ]] || { echo "LOCATION_MCP_KEY is not set in .env" >&2; exit 1; }
BASE="https://location-mcp.${NOVA_DOMAIN}"

pass=0; fail=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
info() { printf '\n\033[1m%s\033[0m\n' "$1"; }
finish() {
  printf '\n\033[1mSummary:\033[0m %d passed, %d failed\n' "$pass" "$fail"
  [[ "$fail" -eq 0 ]]; exit
}
expect() {  # <description> <code> <wanted>
  if [[ "$2" == "$3" ]]; then ok "$1 -> $3"
  else bad "SECURITY: $1 -> ${2:-nothing}, expected $3"; fi
}

INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"verify","version":"1"}}}'

# Status code of a request. Bodies are always thrown away. "000" = no HTTP answer.
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 15 --path-as-is "$@" 2>/dev/null; }
mcp_code() {
  code -X POST -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' --data "$INIT" "$@" "$BASE/mcp"
}
# Same, with a bearer token. It goes through a file descriptor so it never shows up in
# the process list.
mcp_code_with() { mcp_code -H @<(printf 'Authorization: Bearer %s\n' "$1"); }

# --- 1. TLS ------------------------------------------------------------------
info "1. TLS certificate"
curl -s -o /dev/null --max-time 15 "$BASE/mcp" 2>/dev/null; rc=$?
if [[ $rc -eq 0 ]]; then ok "location-mcp has a valid certificate"
else
  bad "location-mcp: TLS, DNS or connection failed (curl exit $rc)"
  echo "  Stopping: no key is sent over a connection that can't be trusted."
  finish
fi

# --- 2. The endpoint refuses everyone who isn't signed in --------------------
info "2. /mcp without a valid sign-in"
expect "GET without a token"       "$(code "$BASE/mcp")" 401
expect "POST without a token"      "$(mcp_code)" 401
expect "wrong token"               "$(mcp_code_with 'definitely-not-the-token')" 401
expect "internal LOCATION_MCP_KEY" "$(mcp_code_with "$LOCATION_MCP_KEY")" 401

# --- 3. Nothing else is public -----------------------------------------------
info "3. Private paths"
for path in / /healthz /api/v1/mcp /api/v1/visits /mcp/../api/v1/visits /.pomerium/ \
            /.pomerium/mcp/register; do
  expect "location-mcp $path" "$(code "$BASE$path")" 404
done

# --- 4. OAuth discovery ------------------------------------------------------
info "4. OAuth discovery for Claude"
meta="$(curl -s --max-time 15 "$BASE/.well-known/oauth-authorization-server" 2>/dev/null | tr -d ' \n')"
if [[ "$meta" == *"\"issuer\":\"$BASE\""* || "$meta" == *"\"issuer\":\"$BASE/\""* ]]; then
  ok "metadata names this host as the issuer"
else bad "OAuth metadata is missing or names another issuer"; fi
if [[ -n "$meta" && "$meta" != *registration_endpoint* ]]; then
  ok "open client registration is off"
else bad "SECURITY: open client registration is offered (or metadata is missing)"; fi

# --- 5. Tools ----------------------------------------------------------------
info "5. Tools Pomerium lets through"
# Reads the running container's config, which also holds secrets: only the tool names of the
# location route are taken out of it.
tools="$(docker cp pomerium:/pomerium/config.yaml - 2>/dev/null | tar -xO 2>/dev/null | awk '
  /- name: /   { route = ($0 ~ /"location"/); list = 0; next }
  route && /not_in:/ { list = 1; next }
  route && list && /^ *- "/ { gsub(/[" -]/, ""); print; next }
  { list = 0 }' | paste -sd ' ' -)"
if [[ "$tools" == "search_visits" ]]; then ok "search_visits is the only allowed tool"
else bad "SECURITY: allowed tools are '${tools:-unknown}', expected only search_visits"; fi

# --- 6. The key --------------------------------------------------------------
info "6. LOCATION_MCP_KEY"
if [[ "$LOCATION_MCP_KEY" =~ ^[0-9a-f]{64}$ ]]; then ok "key is 64 hex characters"
else bad "key should come from: openssl rand -hex 32"; fi
reused=""
for other in LOCATION_INGEST_KEY LOCATION_DAWARICH_API_KEY OURA_MCP_TOKEN MCP_BEARER_TOKEN; do
  [[ "$LOCATION_MCP_KEY" == "$(env_value "$other")" ]] && reused+=" $other"
done
if [[ -z "$reused" ]]; then ok "key is not used for anything else"
else bad "key is the same as:$reused"; fi
for ctr in mcp-token-proxy location-gateway; do
  if ! settings="$(docker inspect "$ctr" 2>/dev/null)"; then bad "$ctr is not running"
  elif [[ "$settings" == *"$LOCATION_MCP_KEY"* ]]; then bad "SECURITY: docker inspect $ctr shows the key"
  else ok "docker inspect $ctr doesn't show the key"; fi
done

# --- 7. Inside -----------------------------------------------------------------
info "7. Internal path"
# Sends one request from mcp-token-proxy and prints only the status code. The key is read
# inside the container and written by a shell builtin, so no process list shows it.
inside() {  # <none|wrong|right> <method> <path>
  docker exec -i mcp-token-proxy sh -s -- "$@" 2>/dev/null <<'SH'
case "$1" in
  right) auth="$(cat /run/location_mcp_key)" ;;
  wrong) auth="Bearer definitely-not-the-key" ;;
  *)     auth="" ;;
esac
{
  printf '%s %s HTTP/1.1\r\nHost: location-gateway\r\nConnection: close\r\nContent-Length: 0\r\n' "$2" "$3"
  [ -z "$auth" ] || printf 'Authorization: %s\r\n' "$auth"
  printf '\r\n'
  sleep 1
} | nc -w 10 location-gateway 8082 | head -n 1 | cut -d ' ' -f 2
SH
}
expect "location-gateway:8082, no key"    "$(inside none POST /mcp)" 401
expect "location-gateway:8082, wrong key" "$(inside wrong POST /mcp)" 401
expect "other path, no key"               "$(inside none GET /api/v1/visits)" 401
for path in / /healthz /users/sign_in /api/v1/mcp /api/v1/visits /api/v1/points \
            /mcp/../api/v1/visits /mcp%2f..%2fapi/v1/visits; do
  expect "right key, $path" "$(inside right GET "$path")" 404
done
# The whole way to Dawarich, through the port Pomerium uses.
c="$(docker exec mcp-token-proxy wget -S -O /dev/null -T 15 --post-data "$INIT" \
      --header 'Content-Type: application/json' --header 'Accept: application/json, text/event-stream' \
      http://mcp-token-proxy-gateway:8002/mcp 2>&1 | grep -oE 'HTTP/1\.[01] [0-9]{3}' | tail -n 1 | cut -d ' ' -f 2)"
if [[ "$c" == "200" ]]; then ok "mcp-token-proxy -> location-gateway -> Dawarich works"
else bad "the path to Dawarich returned '${c:-nothing}', expected 200"; fi

# --- 8. Containers and networks ----------------------------------------------
info "8. Container lockdown"
for ctr in pomerium mcp-token-proxy location-gateway; do
  # running | user | cap_drop | security_opt | host port bindings | network mode
  got="$(docker inspect -f '{{.State.Running}}|{{.Config.User}}|{{.HostConfig.CapDrop}}|{{.HostConfig.SecurityOpt}}|{{len .HostConfig.PortBindings}}|{{.HostConfig.NetworkMode}}' "$ctr" 2>/dev/null)"
  IFS='|' read -r running user caps sec ports mode <<<"$got"
  problems=""
  [[ "$running" == "true" ]]               || problems+=" not-running"
  [[ -n "$user" && "$user" != 0* && "$user" != root* ]] || problems+=" runs-as-root"
  [[ "$caps" == "[ALL]" ]]                 || problems+=" capabilities"
  [[ "$sec" == *no-new-privileges* && "$sec" != *no-new-privileges:false* ]] || problems+=" new-privileges"
  [[ "$ports" == "0" ]]                    || problems+=" published-ports"
  [[ -n "$mode" && "$mode" != "host" ]]    || problems+=" host-network"
  if [[ -z "$problems" ]]; then ok "$ctr is locked down"
  else bad "$ctr:$problems"; fi
done

info "9. Networks"
members() {
  docker network inspect -f '{{range .Containers}}{{.Name}}{{"\n"}}{{end}}' "$1" 2>/dev/null \
    | sed '/^$/d' | sort | paste -sd ' ' -
}
check_members() {  # <network> <expected, sorted>
  local got; got="$(members "$1")"
  if [[ "$got" == "$2" ]]; then ok "network $1: only $2"
  else bad "SECURITY: network $1 has '${got:-nothing}', expected '$2'"; fi
}
check_members mcp_gateway  "mcp-token-proxy pomerium"
check_members location_mcp "location-gateway mcp-token-proxy"
check_members traefik_mcp  "pomerium traefik"
# mcp-token-proxy adds the key for whoever asks, so its ports must be closed to the MCP
# servers and to location-gateway.
for port in 8001 8002; do
  got="$(docker exec location-gateway sh -c "nc -z -w 3 mcp-token-proxy $port && echo open || echo closed" 2>/dev/null)"
  expect "location-gateway to mcp-token-proxy:$port" "$got" closed
done
if docker inspect oura-mcp >/dev/null 2>&1; then
  got="$(docker exec -i oura-mcp python - 2>/dev/null <<'PY'
import socket
s = socket.socket(); s.settimeout(3)
print("closed" if s.connect_ex(("mcp-token-proxy", 8002)) else "open")
PY
)"
  expect "oura-mcp to mcp-token-proxy:8002" "$got" closed
fi
# Every network of these containers must be internal: no route to the internet.
for ctr in location-app location-db location-redis location-geocoder; do
  problems=""; nets="$(docker inspect -f '{{range $n, $_ := .NetworkSettings.Networks}}{{$n}} {{end}}' "$ctr" 2>/dev/null)"
  [[ -n "$nets" ]] || problems=" not-running"
  for net in $nets; do
    [[ "$(docker network inspect -f '{{.Internal}}' "$net" 2>/dev/null)" == "true" ]] || problems+=" $net"
  done
  if [[ -z "$problems" ]]; then ok "$ctr has no internet access"
  else bad "SECURITY: $ctr:$problems"; fi
done

finish
