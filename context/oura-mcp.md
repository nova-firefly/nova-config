# Oura Ring MCP connector

Read-only Oura data (sleep, readiness, activity, workouts, HRV) for Claude, as a
**remote MCP connector**. Lives in the **tools** stack as `oura-mcp`. Follows the
`actual-mcp` pattern (`context/actual-mcp.md`) with a tighter lockdown.

- **Server:** [`HalmSascha/oura-mcp`](https://github.com/HalmSascha/oura-mcp) (MIT), reviewed at commit `000321b`, image pinned by digest.
- **Transport:** streamable HTTP.
- **URL:** `https://oura-mcp.${NOVA_DOMAIN}/mcp`. Only that exact path is routed.
- **Read-only:** all 16 tools only send GET requests to Oura. The only POST is the OAuth token call.

## Opt-in: why merging can't break the tools stack

`oura-mcp` has the compose profile `oura-mcp`. Until `.env` contains
`COMPOSE_PROFILES=oura-mcp` the service does not exist for `nova.sh`.

- **A merge alone changes nothing on the host.** The live tree changes only when someone
  runs `git pull` there. After that, `nova-reconcile` (15 min) and `nova-heal` (3 h) start any
  service that is *missing*, without asking. The profile keeps `oura-mcp` out of that.
- **The variables use `${VAR:-}`, not the `${VAR:?}` guard `actual-mcp` uses.** Compose checks
  `:?` for every service, inactive profiles included. One missing value would make every
  `docker compose` command on the tools stack fail, and heal/reconcile would then skip the
  whole stack *silently* (they discard that error).
- With the profile on but `OURA_MCP_TOKEN` empty, the server refuses to start. Nothing is
  exposed and nothing else is affected.

`COMPOSE_PROFILES` is read by every stack. No other stack uses profiles today.

## Setup

Do these in order. Run them on nova over a normal SSH session, **not** the
`shell.${NOVA_DOMAIN}` browser terminal: step 4 restarts Traefik, which would cut that
terminal off halfway.

1. **Create the Oura app** at <https://developer.ouraring.com/applications> (not the older
   cloud portal) with redirect URI `http://localhost:8765/callback`, exactly.

2. **Fill in `.env`:** `OURA_CLIENT_ID`, `OURA_CLIENT_SECRET`, and `OURA_MCP_TOKEN` from
   `openssl rand -hex 32`. It must not be the same as `MCP_BEARER_TOKEN`. Leave
   `COMPOSE_PROFILES` empty for now, or reconcile starts the server before you sign in.

3. **Sign in to Oura once.** The sign-in listens on nova's own `localhost:8765`, so forward
   that port from the computer whose browser you will use:
   ```bash
   ssh -L 8765:localhost:8765 <you>@<nova>
   ```
   In that session, from the nova-config directory:
   ```bash
   docker compose -f tools/compose.yaml run --rm oura-mcp-auth
   ```
   Open the printed URL in your browser and approve. It must end with `Tokens saved to
   /data/tokens.json (mode 0600)`. The tokens go straight into the volume, so no copy is left
   in a home directory or in a backup.

4. **Deploy.** Set `COMPOSE_PROFILES=oura-mcp` in `.env`, then:
   ```bash
   ./nova.sh recreate infra traefik    # joins the new network, loads the new rate limit
   ./nova.sh up tools
   ```
   The first command takes every `*.${NOVA_DOMAIN}` site down for a few seconds.
   Traefik must be recreated: compose only attaches networks at creation, and `dynamic.yaml` is a
   single-file bind mount that still shows the old file after a `git pull`.

5. **Verify** (see *Manual checks* below).

6. **Add the connector in Claude** → Settings → Connectors → **Add custom connector**:
   - **URL:** `https://oura-mcp.${NOVA_DOMAIN}/mcp`
   - **Request headers:** name `Authorization`, value `Bearer <OURA_MCP_TOKEN>`, including the
     word `Bearer` and the space. If the dialog offers **API key** as the sign-in method, that
     works too: choose `Authorization` as the header.
   - Leave the OAuth fields empty. **Never put the token in the URL**: URLs end up in logs.

   Then ask Claude to run the Oura `get_status` tool. `authorized: true` means it all works.

## Manual checks

```bash
H=https://oura-mcp.<your domain>
curl -s -o /dev/null -w '%{http_code}\n' $H/mcp                                    # 401
curl -s -o /dev/null -w '%{http_code}\n' -H 'Authorization: Bearer wrong' $H/mcp   # 401
curl -s -o /dev/null -w '%{http_code}\n' $H/healthz                                # 404
docker exec oura-mcp stat -c %a /data/tokens.json                                  # 600
docker ps --filter volume=tools_oura_mcp_data                                      # one container
```

An invalid certificate makes `curl` print `000`. Never add `-k`.

## Security posture

- **Public, no Authelia.** Claude calls from Anthropic's cloud, so a browser login can't sit
  in front. The bearer token is the only lock. See *Stronger option: OAuth*.
- **Container:** UID 1000, read-only root, 16 MB `/tmp`, all capabilities dropped,
  `no-new-privileges`, 256 MB memory, 64 processes, no host ports. Only `/data` is writable.
- **Rate limit:** `oura-mcp-ratelimit@file`, 60 requests/min per IP with a burst of 30.
  `actual-mcp-sse` allows 100 per *second*.
- **Host check:** `OURA_MCP_ALLOWED_HOSTS` is the public hostname only. Anything else gets 421.

### Network

`traefik_oura` holds only Traefik and `oura-mcp`, so no other container can reach the server
and it can't reach other containers except Traefik. `nova.sh` creates it.

- It is **not** `internal: true`: the server needs the internet to reach Oura. Docker alone
  can't limit it to Oura's hosts, so it could also reach the LAN.
- The label `traefik.docker.network: traefik_oura` is required. Traefik's provider default is
  `traefik_default`, which this container isn't on.
- The name sorts after `traefik_default` on purpose. Docker picks a container's default gateway
  from its networks by name, so a name like `oura_mcp` would have moved Traefik's.

### Known limits

- **Secrets are in environment variables**, the only way upstream reads them. Anything that can
  `docker inspect` can read the MCP token and client secret, including services on the shared
  read-only socket proxy. The same is true of every other stack here.
- **`claude-dev` can read `tokens.json`** through its read-only `/mnt/volumes` mount.
- **A non-ASCII token gets a 500** instead of a 401 (an upstream bug). Access is still refused.

### The token store

`tokens.json` (volume `tools_oura_mcp_data`) holds the Oura login in plain text, mode `0600`.
Each Oura refresh token works **once**: every refresh replaces it. So:

- **Never run two copies**, and never copy the file elsewhere. The first copy to refresh locks
  the other out.
- **Never back it up or restore it.** An old copy is already dead. The recovery step is always
  *Sign in again*.
- **Backup exclusion.** Backrest mounts every Docker volume at `/volumes`. Any plan that
  includes `/volumes` must exclude **`/volumes/tools_oura_mcp_data`**. As of Dec 2026 the live
  Backrest has no plans, and PR #192 (backups as code) backs up all of `/volumes`, so the
  exclude has to be added there. A full-disk restore must skip this volume too.

## Operations

### Sign in again

Needed when `get_status` reports `authorized: false`, or after losing the volume. Stop the
server first so that only one process uses the token store. Use the SSH tunnel from setup step 3.

```bash
docker stop oura-mcp
docker compose -f tools/compose.yaml run --rm oura-mcp-auth auth --force
./nova.sh up tools
```

The connector in Claude keeps working. Its token is separate from the Oura login.

### Kill switch: rotate the token

```bash
# put a new `openssl rand -hex 32` value in OURA_MCP_TOKEN in .env, then:
./nova.sh recreate tools oura-mcp
```

The old token stops working when the container restarts. Claude can't edit a connector's
headers, so **remove the connector and add it again** with the new token.

Faster still: `docker stop oura-mcp`. `nova-heal` starts it again within 3 hours, so rotate the
token or roll back before then.

If the Oura login itself may have leaked, also regenerate the client secret in the Oura
developer portal and revoke the app's access in your Oura account.

### Rollback

```bash
# remove oura-mcp from COMPOSE_PROFILES in .env FIRST, or reconcile recreates it, then:
docker rm -f oura-mcp
```

That removes the route and the monitor too. Nothing else depends on it, and the `traefik_oura`
network can stay. To erase the Oura login as well: `docker volume rm tools_oura_mcp_data`, and
revoke the app in your Oura account. If reverting the PR, recreate Traefik afterwards.

### Monitoring

- **Docker healthcheck** on `/healthz`, inside the container. Beszel alerts if it is unhealthy.
- **Uptime Kuma edge check** (AutoKuma labels) requests `/mcp` without a token and expects
  **exactly 401**. It alerts if the route, TLS or server is down, and also if the token check
  ever stops rejecting requests.
- Neither notices an expired Oura login. `get_status` does.

### Known failures

| Symptom | Likely cause |
|---|---|
| Service never appears | `COMPOSE_PROFILES=oura-mcp` missing from `.env` |
| Container restart-loops, log says `OURA_MCP_TOKEN must be set` | Empty token in `.env` |
| 404 on `/mcp` | Container down, or Traefik not recreated since the merge (middleware `oura-mcp-ratelimit@file` unknown) |
| 502 / 504 on `/mcp` | Traefik isn't on `traefik_oura`: `./nova.sh recreate infra traefik` |
| `network traefik_oura ... could not be found` | Compose was run directly before `nova.sh` made the network: `./nova.sh up tools` |
| 421 | Host header isn't in `OURA_MCP_ALLOWED_HOSTS` |
| 401 in Claude with the right token | Header value entered without `Bearer ` |
| 429 | Rate limit; wait a minute |
| `authorized: false`, "No token endpoint accepted the request" | Refresh token already used or revoked, or client secret changed: *Sign in again* |
| Sign-in: 404 on Oura's site | Redirect URI not registered exactly, or the app was made in the wrong portal |
| Sign-in: `Authorization failed: unknown` | The browser opened a spare connection first and used up the one request the callback accepts. Run it again |
| Sign-in: browser can't reach `localhost:8765` | SSH tunnel not open on the computer running the browser |
| Some tools return `available: false` | Needs an Oura membership or a newer ring. Not an error |

## Image review (2026-12-22)

- **Provenance:** the digest `sha256:7deb8254…` has a valid GitHub build attestation: built from
  commit `000321b7f23ebcc735494be4f29e5f0f3ccd460d` by the repo's `docker-publish.yml` on a
  GitHub-hosted runner. The Python package inside the amd64 image is byte-identical to that commit.
- **Outbound hosts in the code:** `api.ouraring.com`, `moi.ouraring.com` (tokens) and
  `cloud.ouraring.com` (sign-in page, opened by your browser). No telemetry.
- **Token handling:** compares tokens in constant time, writes `tokens.json` atomically at
  `0600`, serialises refreshes behind a lock, and never logs response bodies. Request logs
  contain the dates asked for, not the data.
- **Dependencies:** upstream doesn't pin them, so the digest is what fixes the versions
  (`mcp 2.2.0`, `starlette 1.7.0`, `uvicorn 0.53.0`, `httpx 0.28.1`). OSV lists advisories for two:
  - `opentelemetry-api 1.44.0`: denial of service from crafted trace headers. The token check
    runs first, and the memory limit contains it.
  - `certifi 2026.7.22`: still trusts a CA with compromised intermediates. Abusing it needs
    someone to intercept nova's connection to Oura.
- Debian packages in the base image were not scanned.

### Updating the image

The digest never moves, so security fixes don't arrive by themselves. Check upstream every few
months. For a new commit: read the diff, then get its digest and check it before editing
`tools/compose.yaml`:

```bash
SHA=<full commit sha>; IMG=ghcr.io/halmsascha/oura-mcp
docker buildx imagetools inspect $IMG:sha-$SHA | grep -m1 Digest
gh attestation verify oci://$IMG@sha256:<digest> --repo HalmSascha/oura-mcp --source-digest $SHA
```

## Stronger option: OAuth (not built)

**Recommendation: worth doing next, with
[`babs/mcp-auth-proxy`](https://github.com/babs/mcp-auth-proxy) in front and Authelia as the
login.** The shared token is acceptable until then.

Authelia can't do it alone. `oura-mcp` doesn't understand OAuth tokens, and dynamic client
registration, one of the ways Claude registers itself, is still on Authelia's roadmap
(checked against 4.39). A small proxy fills the gap: Claude signs in through the proxy, the
proxy sends you to Authelia with 2FA, then forwards to `oura-mcp` with the static token, which
never leaves nova.

| | Shared token (now) | OAuth proxy + Authelia |
|---|---|---|
| If leaked | Works until you rotate it | Access tokens last about an hour |
| Who can connect | Anyone with the token | Only your Authelia login, with 2FA |
| Moving parts | None | Proxy, Redis, Authelia OIDC config, new secrets |
| Exposed surface | One path | Login, registration and token endpoints too |
| If Authelia is down | Unaffected | New sign-ins fail |

- **`babs/mcp-auth-proxy`** (Apache-2.0): requires PKCE, has a consent page, replay protection
  and a published threat model. Needs Redis. Small project (18 stars), releases often.
- **`sigbit/mcp-auth-proxy`** (MIT): more widely used (204 stars), lists Claude as tested, fewer
  parts. The simpler fallback.
- Neither names Authelia as tested, so try it on a throwaway hostname first. Put `actual-mcp`
  behind the same setup: its token allows *writes*, so it gains more than this one does.
