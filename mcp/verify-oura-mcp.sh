#!/usr/bin/env bash
# Non-destructive security check for the Oura MCP connector (context/oura-mcp.md).
# Only reads. Prints status codes and settings, never tokens or health data.
#
# Run on the nova host (the dev containers can't use `docker exec`):
#   ./mcp/verify-oura-mcp.sh
#
# Exits 1 if anything fails, including: a missing or wrong token is accepted, /healthz
# is public, or TLS is invalid. It can't test Claude's own sign-in; that needs you.
set -uo pipefail
set +x   # never trace: tokens pass through here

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
OURA_MCP_TOKEN="$(env_value OURA_MCP_TOKEN)"
[[ -n "$NOVA_DOMAIN" ]]    || { echo "NOVA_DOMAIN is not set in .env" >&2; exit 1; }
[[ -n "$OURA_MCP_TOKEN" ]] || { echo "OURA_MCP_TOKEN is not set in .env" >&2; exit 1; }
BASE="https://oura-mcp.${NOVA_DOMAIN}"
AUTH_BASE="https://mcp-auth.${NOVA_DOMAIN}"

pass=0; fail=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
info() { printf '\n\033[1m%s\033[0m\n' "$1"; }
finish() {
  printf '\n\033[1mSummary:\033[0m %d passed, %d failed\n' "$pass" "$fail"
  [[ "$fail" -eq 0 ]]; exit
}

# Status code of a request. Bodies are always thrown away. "000" = no HTTP answer.
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 15 --path-as-is "$@" 2>/dev/null; }

# A real MCP call, so a broken check would show up as a 200.
LIST_TOOLS='{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
mcp_code() {
  code -X POST -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' --data "$LIST_TOOLS" "$@" "$BASE/mcp"
}
# Same, with a bearer token. It goes through a file descriptor so it never shows up in
# the process list.
mcp_code_with() { mcp_code -H @<(printf 'Authorization: Bearer %s\n' "$1"); }

expect_401() {  # <description> <code>
  if [[ "$2" == "401" ]]; then ok "$1 -> 401"
  else bad "SECURITY: $1 -> $2, expected 401"; fi
}

# --- 1. TLS ------------------------------------------------------------------
info "1. TLS certificates"
for url in "$BASE" "$AUTH_BASE"; do
  curl -s -o /dev/null --max-time 15 "$url/mcp" 2>/dev/null; rc=$?
  if [[ $rc -eq 0 ]]; then ok "${url%%.*} has a valid certificate"
  else bad "${url%%.*}: TLS, DNS or connection failed (curl exit $rc)"; fi
done
if [[ $fail -gt 0 ]]; then
  echo "  Stopping: no token is sent over a connection that can't be trusted."
  finish
fi

# --- 2. The endpoint refuses everyone who isn't signed in --------------------
info "2. /mcp without a valid sign-in (expect 401)"
expect_401 "GET without a token"     "$(code "$BASE/mcp")"
expect_401 "POST without a token"    "$(mcp_code)"
expect_401 "wrong token"             "$(mcp_code_with 'definitely-not-the-token')"
expect_401 "empty token"             "$(mcp_code_with '')"
expect_401 "internal OURA_MCP_TOKEN" "$(mcp_code_with "$OURA_MCP_TOKEN")"

# --- 3. Nothing else is public -----------------------------------------------
info "3. Private paths (expect 404)"
for path in /healthz //healthz /mcp/../healthz /mcp/healthz /ping / /.pomerium/ \
            /.pomerium/mcp/register; do
  c="$(code "$BASE$path")"
  if [[ "$c" == "404" ]]; then ok "oura-mcp $path -> 404"
  else bad "SECURITY: oura-mcp $path -> $c, expected 404"; fi
done
for path in /healthz / /.pomerium/; do
  c="$(code "$AUTH_BASE$path")"
  if [[ "$c" == "404" ]]; then ok "mcp-auth $path -> 404"
  else bad "SECURITY: mcp-auth $path -> $c, expected 404"; fi
done

# --- 4. OAuth discovery ------------------------------------------------------
info "4. OAuth discovery for Claude"
meta="$(curl -s --max-time 15 "$BASE/.well-known/oauth-authorization-server" 2>/dev/null | tr -d ' \n')"
if [[ "$meta" == *"\"issuer\":\"$BASE\""* || "$meta" == *"\"issuer\":\"$BASE/\""* ]]; then
  ok "metadata names this host as the issuer"
else bad "OAuth metadata is missing or names another issuer"; fi
if [[ "$meta" == *'"client_id_metadata_document_supported":true'* ]]; then
  ok "Claude can identify itself by its claude.ai address"
else bad "metadata doesn't offer client ID metadata documents; Claude can't connect"; fi
if [[ -n "$meta" && "$meta" != *registration_endpoint* ]]; then
  ok "open client registration is off"
else bad "SECURITY: open client registration is offered (or metadata is missing)"; fi

# --- 5. Secrets --------------------------------------------------------------
info "5. Tokens"
if [[ ${#OURA_MCP_TOKEN} -ge 43 ]]; then ok "OURA_MCP_TOKEN is long enough"
else bad "OURA_MCP_TOKEN is too short; use: openssl rand -hex 32"; fi
if [[ "$OURA_MCP_TOKEN" != "$(env_value MCP_BEARER_TOKEN)" ]]; then
  ok "OURA_MCP_TOKEN is not shared with actual-mcp"
else bad "OURA_MCP_TOKEN is the same as MCP_BEARER_TOKEN"; fi

# --- 6. Inside the stack -----------------------------------------------------
info "6. Internal path"
# Runs in the container with Python's own HTTP client and prints only a status code.
# `initialize` returns the server's name and version, not health data.
inside() {  # <url> <none|wrong>
  docker exec -i oura-mcp python - "$1" "$2" 2>/dev/null <<'PY'
import json, sys, urllib.error, urllib.request
url, auth = sys.argv[1:3]
body = {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
    "protocolVersion": "2025-06-18", "capabilities": {},
    "clientInfo": {"name": "verify", "version": "1"}}}
headers = {"Host": "oura-mcp", "Content-Type": "application/json",
           "Accept": "application/json, text/event-stream"}
if auth == "wrong":
    headers["Authorization"] = "Bearer definitely-not-the-token"
try:
    with urllib.request.urlopen(
            urllib.request.Request(url, json.dumps(body).encode(), headers), timeout=10) as r:
        print(r.status)
except urllib.error.HTTPError as e:
    print(e.code)
except Exception:
    print("000")
PY
}
# Through the address Pomerium uses. mcp-token-proxy listens nowhere else.
c="$(docker exec mcp-token-proxy wget -S -O /dev/null -T 15 \
      --post-data '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"verify","version":"1"}}}' \
      --header 'Content-Type: application/json' --header 'Accept: application/json, text/event-stream' \
      http://mcp-token-proxy-gateway:8001/mcp 2>&1 | grep -oE 'HTTP/1\.[01] [0-9]{3}' | tail -n 1 | cut -d ' ' -f 2)"
if [[ "$c" == "200" ]]; then ok "mcp-token-proxy -> oura-mcp works with the right token"
else bad "mcp-token-proxy -> oura-mcp returned '${c:-nothing}', expected 200"; fi
# 000 = connection refused. An open port would hand the other servers' data to oura-mcp.
for port in 8001 8002; do
  c="$(inside "http://mcp-token-proxy:$port/mcp" none)"
  if [[ "$c" == "000" ]]; then ok "oura-mcp can't use mcp-token-proxy:$port"
  else bad "SECURITY: oura-mcp reached mcp-token-proxy:$port ('${c:-nothing}')"; fi
done
expect_401 "oura-mcp directly, no token"    "$(inside http://127.0.0.1:8000/mcp none)"
expect_401 "oura-mcp directly, wrong token" "$(inside http://127.0.0.1:8000/mcp wrong)"

# --- 7. Containers -----------------------------------------------------------
info "7. Container lockdown"
for ctr in pomerium mcp-token-proxy oura-mcp; do
  # running | user | read-only | cap_drop | security_opt | host port bindings | network mode
  got="$(docker inspect -f '{{.State.Running}}|{{.Config.User}}|{{.HostConfig.ReadonlyRootfs}}|{{.HostConfig.CapDrop}}|{{.HostConfig.SecurityOpt}}|{{len .HostConfig.PortBindings}}|{{.HostConfig.NetworkMode}}' "$ctr" 2>/dev/null)"
  IFS='|' read -r running user ro caps sec ports mode <<<"$got"
  problems=""
  [[ "$running" == "true" ]]               || problems+=" not-running"
  [[ -n "$user" && "$user" != 0* && "$user" != root* ]] || problems+=" runs-as-root"
  [[ "$ro" == "true" || "$ctr" == "pomerium" || "$ctr" == "mcp-token-proxy" ]] || problems+=" writable-root"
  [[ "$caps" == "[ALL]" ]]                 || problems+=" capabilities"
  [[ "$sec" == *no-new-privileges* && "$sec" != *no-new-privileges:false* ]] || problems+=" new-privileges"
  [[ "$ports" == "0" ]]                    || problems+=" published-ports"
  [[ -n "$mode" && "$mode" != "host" ]]    || problems+=" host-network"
  if [[ -z "$problems" ]]; then ok "$ctr is locked down"
  else bad "$ctr:$problems"; fi
done

# Who shares each network. The gateway one matters most: mcp-token-proxy hands out
# health data to anything that can reach it.
members() {
  docker network inspect -f '{{range .Containers}}{{.Name}}{{"\n"}}{{end}}' "$1" 2>/dev/null \
    | sed '/^$/d' | sort | paste -sd ' ' -
}
check_members() {  # <network> <expected, sorted>
  local got; got="$(members "$1")"
  if [[ "$got" == "$2" ]]; then ok "network $1: only $2"
  else bad "SECURITY: network $1 has '${got:-nothing}', expected '$2'"; fi
}
check_members mcp_gateway "mcp-token-proxy pomerium"
check_members mcp_oura    "mcp-token-proxy oura-mcp"
check_members traefik_mcp "pomerium traefik"

# --- 8. Token store ----------------------------------------------------------
info "8. Oura token store"
mode="$(docker exec oura-mcp stat -c '%a %u' /data/tokens.json 2>/dev/null)"
if [[ "$mode" == "600 1000" ]]; then ok "tokens.json is readable by its owner only (0600)"
elif [[ -z "$mode" ]]; then bad "tokens.json not found: sign in to Oura first"
else bad "tokens.json has mode/owner '$mode', expected '600 1000'"; fi
users="$(docker ps -a --filter volume=mcp_oura_mcp_data --format '{{.Names}}' 2>/dev/null | sort | paste -sd ' ' -)"
if [[ "$users" == "oura-mcp" ]]; then ok "only one container uses the token store"
else bad "token store is used by '${users:-nothing}', expected only oura-mcp"; fi

finish
