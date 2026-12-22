#!/usr/bin/env bash
# Claude connector half of smoke.sh, with made-up data. CI only, like smoke.sh.
#   mcp.sh start          start the mcp stack while the location stack is off
#   BAR=<name> mcp.sh check   the full path: sign-in, tools, keys, isolation, logs
# Pomerium, mcp-token-proxy, location-gateway and Dawarich are the real ones. Only Authelia
# is replaced (mock-idp.mjs), because nobody can type a 2FA code here.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == "true" && "${RUNNER_ENVIRONMENT:-}" == "github-hosted" ]] || { echo "CI only"; exit 1; }
cd "$(dirname "$0")/../.."
T=/tmp/mcp-test; mkdir -p "$T"

ok()   { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; exit 1; }
expect() { [[ "$2" == "$3" ]] && ok "$1 ($2)" || fail "$1: got '$2', wanted '$3'"; }
on_exit() { rc=$?; [[ $rc -eq 0 ]] || for c in pomerium mcp-token-proxy mock-idp; do echo "── $c"; docker logs --tail 25 "$c" 2>&1 | cut -c1-600 || true; done; exit $rc; }
trap on_exit EXIT
compose() { COMPOSE_PROFILES=mcp docker compose -f mcp/compose.yaml -f "$T/override.yaml" "$@"; }

if [[ "$1" == start ]]; then
  echo "── MCP 1. The mcp stack starts while the location stack is off"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=nova.test -addext "subjectAltName=DNS:nova.test,DNS:*.nova.test" \
    -keyout "$T/key.pem" -out "$T/cert.pem" 2>/dev/null
  cat /etc/ssl/certs/ca-certificates.crt "$T/cert.pem" > "$T/ca.pem"; chmod 644 "$T"/*.pem
  cat > "$T/override.yaml" <<YAML
services:
  pomerium:
    environment: ["SSL_CERT_FILE=/test-ca.pem"]
    volumes: ["$T/ca.pem:/test-ca.pem:ro"]
YAML
  sed -i '/^LOCATION_MCP_KEY=/d' .env   # as on a host that has not been set up for this
  { echo "OURA_MCP_TOKEN=$(openssl rand -hex 32)"; echo "OURA_CLIENT_ID=x"; echo "OURA_CLIENT_SECRET=x"
    echo "POMERIUM_IDP_CLIENT_SECRET=x"
    echo "POMERIUM_SHARED_SECRET=$(openssl rand -base64 32)"; echo "POMERIUM_COOKIE_SECRET=$(openssl rand -base64 32)"; } >> .env
  compose up -d --wait mcp-token-proxy oura-mcp && ok "started without LOCATION_MCP_KEY and without the location stack"
  exit 0
fi

: "${BAR:?}" "${PROXY_IP:?}"
# A shell on traefik_default, where any other container could be.
docker run -d --name outsider --network traefik_default alpine:3 sleep 3600 >/dev/null
from_outside() { # key method path [body] -> status
  local args=(--header 'Content-Type: application/json' --header 'Accept: application/json, text/event-stream')
  [[ -z "$1" ]] || args+=(--header "Authorization: Bearer $1")
  [[ "$2" != POST ]] || args+=(--post-data "$4")
  docker exec outsider wget -S -O /dev/null -T 15 "${args[@]}" "http://location-gateway:8082$3" 2>&1 |
    grep -oE 'HTTP/1\.[01] [0-9]{3}' | tail -1 | cut -d' ' -f2
}
INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}'

echo "── MCP 2. The location stack runs without LOCATION_MCP_KEY, and the port refuses everyone"
expect "no key set, no key sent" "$(from_outside '' POST /mcp "$INIT")" 401
expect "no key set, some key sent" "$(from_outside 0000 POST /mcp "$INIT")" 401

echo "── MCP 3. Turn it on"
key=$(openssl rand -hex 32); echo "::add-mask::$key"; echo "LOCATION_MCP_KEY=$key" >> .env
docker run -d --name mock-idp --network traefik_default -e ISSUER=https://auth.nova.test -e PORT=9091 \
  -v "$PWD/location/test/mock-idp.mjs:/idp.mjs:ro" node:22-alpine node /idp.mjs >/dev/null
cp "$T"/{cert,key}.pem /tmp/traefik/
# The real rate limit, so this also proves that it works.
{ awk '/^    mcp-ratelimit:/{p=1;print;next} p&&/^      /{print;next} {p=0}' traefik/dynamic.yaml > "$T/limit"; [[ $(wc -l < "$T/limit") -eq 5 ]] || fail "mcp-ratelimit not found"; }
cat > /tmp/traefik/mcp.yaml <<YAML
tls:
  stores:
    default:
      defaultCertificate: { certFile: /dyn/cert.pem, keyFile: /dyn/key.pem }
http:
  routers:
    mock-idp: { rule: "Host(\`auth.nova.test\`)", entryPoints: [websecure], tls: {}, service: mock-idp }
  services:
    mock-idp: { loadBalancer: { servers: [{ url: "http://mock-idp:9091" }] } }
  middlewares:
$(cat "$T/limit")
YAML
docker network connect --alias auth.nova.test traefik_mcp traefik
./nova.sh recreate location location-gateway >/dev/null
compose up -d --force-recreate --wait && ok "both stacks up"
for _ in $(seq 60); do [[ $(docker inspect -f '{{.State.Health.Status}}' location-gateway) == healthy ]] && break; sleep 2; done

echo "── MCP 4. Port 8082: key and paths"
expect "no key"                     "$(from_outside '' POST /mcp "$INIT")" 401
expect "wrong key"                  "$(from_outside nope POST /mcp "$INIT")" 401
expect "upload key"                 "$(from_outside "$(sed -n 's/^LOCATION_INGEST_KEY=//p' .env | tail -1)" POST /mcp "$INIT")" 401
expect "Dawarich API key"           "$(from_outside "$(sed -n 's/^LOCATION_DAWARICH_API_KEY=//p' .env | tail -1)" POST /mcp "$INIT")" 401
expect "no key on another path"     "$(from_outside '' GET /api/v1/visits)" 401
expect "right key"                  "$(from_outside "$key" POST /mcp "$INIT")" 200
expect "right key, GET"             "$(from_outside "$key" GET /mcp)" 405
for path in / /healthz /users/sign_in /api/v1/mcp /api/v1/visits /api/v1/points /mcp/ /mcp/../api/v1/visits /mcp%2f..%2fapi/v1/visits; do
  expect "right key, $path"         "$(from_outside "$key" GET "$path")" 404
done

echo "── MCP 5. The verify scripts, against this deployment"
echo "$PROXY_IP location-mcp.nova.test oura-mcp.nova.test mcp-auth.nova.test" | sudo tee -a /etc/hosts >/dev/null
export CURL_CA_BUNDLE="$T/cert.pem"
mcp/verify-location-mcp.sh || fail "verify-location-mcp.sh"
sleep 30   # let the rate limit refill
mcp/verify-oura-mcp.sh | tee "$T/oura" || true   # nobody signed in to Oura here, so exactly that must fail
grep FAIL "$T/oura" | grep -v 'tokens.json not found' && fail "verify-oura-mcp.sh" || ok "verify-oura-mcp.sh complains only about the missing Oura sign-in"
sleep 30
docker network connect location_mcp outsider
if mcp/verify-location-mcp.sh > "$T/bad"; then fail "verify script misses an extra container"; fi
expect "verify script reports only the extra container" "$(grep -c FAIL "$T/bad") $(grep -c 'FAIL.*location_mcp has' "$T/bad")" "1 1"
docker network disconnect location_mcp outsider
unset CURL_CA_BUNDLE

echo "── MCP 6. As Claude: sign in and use the tools"
GATE="https://$PROXY_IP:443" ISSUER=https://auth.nova.test node location/test/mcp-client.mjs

echo "── MCP 7. No search terms, results or coordinates in the logs"
word=zqxjmadeup   # appears nowhere else
send() { docker exec outsider wget -q -O - -T 15 --header "Authorization: Bearer $key" --header 'Content-Type: application/json' \
  --header 'Accept: application/json, text/event-stream' --post-data "$1" http://location-gateway:8082/mcp 2>&1 | head -c 300 || true; echo; }
search() { printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_visits","arguments":{"query":"%s"}}}' "$1"; }
send "$(search "$word")"
send "$(search "$word\\u0000")"           # makes the database call fail inside Dawarich
send "$(search "$word" | head -c 120)"    # cut off, so it is not valid JSON
sleep 2
docker logs location-app 2>&1 | grep 'MCP request failed' | tail -2 | tee "$T/failed"
grep -qE 'MCP request failed: [A-Za-z:]+$' "$T/failed" && ok "a failed search logs only the kind of error" || fail "the failure test did not trigger"
docker stop location-gateway >/dev/null
docker exec mcp-token-proxy wget -q -O - -T 15 --post-data "$(search "$word")" http://mcp-token-proxy-gateway:8002/mcp >/dev/null 2>&1 && fail "gateway is off, yet it answered" || true
docker start location-gateway >/dev/null
: > "$T/leak"
for c in pomerium mcp-token-proxy location-gateway location-app location-db location-geocoder traefik; do
  docker logs "$c" > "$T/log" 2>&1
  grep -qF -e "$word" -e "(Bar)" -e "$BAR" "$T/log" && echo "$c: search text or result" >> "$T/leak"
  grep -qE '43\.7[0-9]{2}' "$T/log" && echo "$c: coordinates" >> "$T/leak"
  grep -qF "$key" "$T/log" && echo "$c: key" >> "$T/leak"
done
[[ ! -s "$T/leak" ]] && ok "logs are clean" || { cat "$T/leak"; fail "private text in logs"; }
# To a file first: grep -q stops at the match, and pipefail would report docker's broken pipe.
docker logs pomerium > "$T/log" 2>&1
grep -q '"mcp-tool":"get_timeline".*"deny":true' "$T/log" && ok "Pomerium logged the refused tool" ||
  { grep '"mcp-tool"' "$T/log" | tail -3; fail "no refusal in Pomerium's log"; }

echo "── MCP 8. Same rate limit as oura-mcp"
for _ in $(seq 45); do curl -sk -o /dev/null -w '%{http_code}\n' --resolve "location-mcp.nova.test:443:$PROXY_IP" https://location-mcp.nova.test/mcp; done | sort | uniq -c | tee "$T/rate"
grep -q 429 "$T/rate" && ok "rate limit applies" || fail "no rate limit"

docker rm -f outsider mock-idp >/dev/null
echo "ALL MCP TESTS PASSED"
