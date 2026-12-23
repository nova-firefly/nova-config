# Oura Ring MCP connector

Read-only Oura data (sleep, readiness, activity, workouts, HRV) for Claude, as a
**remote MCP connector**. Runs in the opt-in **mcp** stack behind an Authelia sign-in.
`context/mcp.md` covers the parts every connector shares: sign-in, networks, kill switch.

- **Server:** [`HalmSascha/oura-mcp`](https://github.com/HalmSascha/oura-mcp) (MIT), reviewed at commit `000321b`, image pinned by digest.
- **Transport:** streamable HTTP.
- **URL:** `https://oura-mcp.${NOVA_DOMAIN}/mcp`
- **Read-only:** all 16 tools only send GET requests to Oura. The only POST is the OAuth token call.

## Setup

Do these in order, over SSH on nova, from the nova-config directory.

1. **Create the Oura app** at <https://developer.ouraring.com/applications> (not the older
   cloud portal) with redirect URI `http://localhost:8765/callback`, exactly.

2. **Fill in `.env`** with the values from `.env.example`: `OURA_*`, `POMERIUM_*` and
   `AUTHELIA_OIDC_*`. The command for each is next to it. Leave `COMPOSE_PROFILES` empty for
   now, or reconcile starts the server before you sign in to Oura.

3. **Turn on sign-in in Authelia.** Check the config first; a mistake here would lock you out of
   every protected site:
   ```bash
   docker compose -f authelia/compose.yaml run --rm --no-deps -l traefik.enable=false authelia authelia config validate
   ./nova.sh recreate authelia authelia     # only if the line above reported no errors
   ```
   Your Authelia user must be in the group `admins`.

4. **Sign in to Oura once.** The sign-in listens on nova's own `localhost:8765`, so forward
   that port from the computer whose browser you will use:
   ```bash
   ssh -L 8765:localhost:8765 <you>@<nova>
   ```
   In that session:
   ```bash
   docker compose -f mcp/compose.yaml run --rm oura-mcp-auth
   ```
   Open the printed URL in your browser and approve. It must end with `Tokens saved to
   /data/tokens.json (mode 0600)`. The tokens go straight into the volume, so no copy is left
   in a home directory.

5. **Deploy.** Set `COMPOSE_PROFILES=mcp` in `.env`, then:
   ```bash
   ./nova.sh recreate infra traefik    # joins the new network, loads the new rate limit
   ./nova.sh up mcp
   ```
   The first command takes every `*.${NOVA_DOMAIN}` site down for a few seconds. It is needed
   because compose only attaches networks when it creates a container, and `dynamic.yaml` is a
   single-file bind mount that still shows the old file after a `git pull`.

6. **Verify:** `./mcp/verify-oura-mcp.sh`. Give Pomerium a minute to start first.

7. **Add the connector in Claude** → Settings → Connectors → **Add custom connector**. Enter only
   the URL `https://oura-mcp.${NOVA_DOMAIN}/mcp`. No headers, no OAuth fields, and never a token
   in the URL. Claude opens Authelia; sign in with 2FA and approve.

   Then ask Claude to run the Oura `get_status` tool. `authorized: true` means it all works.

## Security posture

- **Public, no `authelia@file`.** Claude calls from Anthropic's cloud and can't follow a browser
  redirect on every request. Pomerium enforces the Authelia sign-in through OAuth instead.
- **`OURA_MCP_TOKEN` never leaves nova.** `mcp-token-proxy` adds it. Sent from the internet it gets
  a 401 like any other wrong token.
- **Exposed paths:** `/mcp` and the OAuth endpoints Claude needs, each matched exactly.
  `/healthz` is not public.
- **`oura-mcp` can't call `mcp-token-proxy`**, which would hand it the other servers' data
  (`context/mcp.md` "Why mcp-token-proxy exists").
- **Container:** UID 1000, read-only root, 16 MB `/tmp`, all capabilities dropped,
  `no-new-privileges`, 256 MB memory, 64 processes, no host ports. Only `/data` is writable.
- **Rate limit:** `mcp-ratelimit@file`, 60 requests/min per IP with a burst of 30.
  `actual-mcp-sse` allows 100 per *second*.
- **Host check:** `OURA_MCP_ALLOWED_HOSTS` is only the name `mcp-token-proxy` sends. Anything else
  gets 421.

### Known limits

- **Secrets are in environment variables**, the only way upstream reads them. Anything that can
  `docker inspect` can read the MCP token and client secret, including services on the shared
  read-only socket proxy. They can't use the token from the internet or from other networks.
- **`claude-dev` can read `tokens.json`** through its read-only `/mnt/volumes` mount.
- **A non-ASCII token gets a 500** instead of a 401 (an upstream bug). Access is still refused.

### The token store

`tokens.json` (volume `mcp_oura_mcp_data`) holds the Oura login in plain text, mode `0600`.
Each Oura refresh token works **once**: every refresh replaces it. So:

- **Never run two copies**, and never copy the file elsewhere. The first copy to refresh locks
  the other out.
- **Never back it up or restore it.** An old copy is already dead. The recovery step is always
  *Sign in to Oura again*. The Backrest exclude is in `context/mcp.md` "Backups". A full-disk
  restore must skip this volume too.

## Operations

### Sign in to Oura again

Needed when `get_status` reports `authorized: false`, or after losing the volume. Stop the
server first so that only one process uses the token store. Use the SSH tunnel from setup step 4.

```bash
docker stop oura-mcp
docker compose -f mcp/compose.yaml run --rm oura-mcp-auth auth --force
./nova.sh up mcp
```

The connector in Claude keeps working. Its sign-in is separate from the Oura login.

### Kill switch

To cut Claude off, change `POMERIUM_SHARED_SECRET` (`context/mcp.md` "Kill switch"). Rotating
`OURA_MCP_TOKEN` does **not** cut Claude off, because Claude never sees it. If it leaked, set a new
`openssl rand -hex 32` value in `.env` and recreate both sides:

```bash
./nova.sh recreate mcp oura-mcp
./nova.sh recreate mcp mcp-token-proxy
```

If the Oura login itself may have leaked, also regenerate the client secret in the Oura
developer portal and revoke the app's access in your Oura account.

### Rollback

Take the stack down as in `context/mcp.md` "Rollback". To erase the Oura login as well:
`docker volume rm mcp_oura_mcp_data`, and revoke the app in your Oura account.

### Monitoring

- **Docker healthchecks** on all three containers. Beszel alerts if one is unhealthy.
- **Uptime Kuma edge check** ("Oura MCP" in the "MCP connectors" group) requests `/mcp` without a sign-in and expects
  **exactly 401**. It alerts if the route, TLS or Pomerium is down, and also if the sign-in ever
  stops being enforced. Pomerium sends the 401, so this check does not notice a dead `oura-mcp`
  or `mcp-token-proxy`; the healthchecks above do.
- Neither notices an expired Oura login. `get_status` does.

### Known failures

Sign-in, routing and network problems are in `context/mcp.md` "Known failures".

| Symptom | Likely cause |
|---|---|
| `oura-mcp` restart-loops, log says `OURA_MCP_TOKEN must be set` | Empty token in `.env` |
| Claude is signed in but every tool fails; verify step 6 gets 401 | `oura-mcp` and `mcp-token-proxy` have different tokens: recreate both |
| 421 in the `oura-mcp` log | The `Host` in `mcp/Caddyfile` and `OURA_MCP_ALLOWED_HOSTS` differ |
| `authorized: false`, "No token endpoint accepted the request" | Refresh token already used or revoked, or client secret changed: *Sign in to Oura again* |
| Oura sign-in: 404 on Oura's site | Redirect URI not registered exactly, or the app was made in the wrong portal |
| Oura sign-in: `Authorization failed: unknown` | The browser opened a spare connection first and used up the one request the callback accepts. Run it again |
| Oura sign-in: browser can't reach `localhost:8765` | SSH tunnel not open on the computer running the browser |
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
`mcp/compose.yaml`:

```bash
SHA=<full commit sha>; IMG=ghcr.io/halmsascha/oura-mcp
docker buildx imagetools inspect $IMG:sha-$SHA | grep -m1 Digest
gh attestation verify oci://$IMG@sha256:<digest> --repo HalmSascha/oura-mcp --source-digest $SHA
```
