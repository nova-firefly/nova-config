# MCP stack: Claude connectors behind one sign-in

The `mcp` stack holds the MCP servers that Claude connects to. One gateway, Pomerium, makes
Claude sign in through Authelia (password and 2FA) before any request reaches a server.

| Connector | URL | Runbook, including first-time setup |
|---|---|---|
| Oura Ring | `https://oura-mcp.${NOVA_DOMAIN}/mcp` | `context/oura-mcp.md` |
| Location history (Dawarich) | `https://location-mcp.${NOVA_DOMAIN}/mcp` | `context/location.md` "Asking Claude" |

`actual-mcp` is still in the `tools` stack with its own static token (`context/actual-mcp.md`).

## How a request travels

```
Claude -> Traefik -> pomerium -> mcp-token-proxy -> oura-mcp -> Oura
          TLS,       checks the   adds the static    read-only
          rate       sign-in      token
          limit      and tool          |
                                       +-> location-gateway -> Dawarich   (location stack)
```

- **Sign-in:** you add the connector with just its URL. Claude finds Pomerium's OAuth endpoints,
  your browser goes to Authelia, and Claude gets an access token that lasts an hour and renews
  itself. You sign in again only if Claude hasn't used the connector for 30 days, or after the
  kill switch.
- **Who gets in:** Authelia only signs in members of the `admins` group with 2FA, and Pomerium
  checks the group again on every request.
- **Which apps can ask:** only clients that identify themselves with a `claude.ai` address. Open
  client registration is off.
- **Which tools:** each route lists the allowed tools by name. A tool added by an image update
  stays blocked until it is listed.

### Why mcp-token-proxy exists

`oura-mcp` refuses to run without a static token, and Pomerium can't send one: on MCP routes it
always strips the `Authorization` header, even one set in its own config (v0.34.4). A small Caddy
container (`mcp/Caddyfile`) adds the token, one port per server: 8001 Oura, 8002 Dawarich. **It
doesn't check who is calling**, so nothing but Pomerium may ever join the `gateway` network.

The proxy also shares a network with each MCP server. Its ports therefore listen on its `gateway`
address only (`bind mcp-token-proxy-gateway` in the Caddyfile). Otherwise `oura-mcp`, which has
internet access, could read the location history through port 8002 without a sign-in. Both verify
scripts check this.

### Networks

| Network | Members | Notes |
|---|---|---|
| `traefik_mcp` | traefik, pomerium | Created by `nova.sh`. The name sorts after `traefik_default` so that Traefik's default gateway doesn't move |
| `mcp_gateway` | pomerium, mcp-token-proxy | `internal: true`, no internet |
| `location_mcp` | mcp-token-proxy, location-gateway | `internal: true`. Created by `nova.sh` and external to both stacks, so each one starts without the other |
| `mcp_oura` | mcp-token-proxy, oura-mcp | Has internet, because `oura-mcp` calls Oura. Docker alone can't limit that to Oura's hosts, so it could also reach the LAN |

Traefik answers to `auth.${NOVA_DOMAIN}` on `traefik_mcp`. Pomerium therefore reaches Authelia
inside Docker with the real certificate, without depending on LAN DNS.

## Opt-in: why merging is safe

- **Every service has a profile.** Without `COMPOSE_PROFILES=mcp` in `.env` the stack has no
  services, and `nova.sh` skips it. (Plain `docker compose up` calls an empty stack an error, so
  `run_compose` checks first.)
- **Variables use `${VAR:-}`, not `${VAR:?}`.** Compose checks `:?` even for inactive profiles.
- **Authelia's OIDC block is conditional.** `authelia/configuration.yml` leaves it out unless the
  HMAC secret, the signing key and at least one client's hash are set. Pomerium's client is left
  out while `AUTHELIA_OIDC_POMERIUM_SECRET_HASH` is empty.
- **A merge alone changes nothing on the host.** The live tree changes on `git pull`. After that,
  `nova-reconcile` (15 min) and `nova-heal` (3 h) only start services that are *missing*.

`COMPOSE_PROFILES` is read by every stack. The `location` stack uses one too: `COMPOSE_PROFILES=mcp,location`.

## Secrets

All in the root `.env`; `.env.example` has the command that generates each one.

| Variable | Used for |
|---|---|
| `POMERIUM_SHARED_SECRET` | Seals every token Claude holds. Changing it is the kill switch |
| `POMERIUM_COOKIE_SECRET` | Encrypts Pomerium's browser cookies |
| `POMERIUM_IDP_CLIENT_SECRET` | Pomerium's password at Authelia |
| `AUTHELIA_OIDC_POMERIUM_SECRET_HASH` | Hash of the line above. Contains `$`, so keep the **single quotes** in `.env` |
| `AUTHELIA_OIDC_HMAC_SECRET`, `AUTHELIA_OIDC_JWKS_KEY_B64` | Authelia's token signing |
| `OURA_*` | `context/oura-mcp.md` |
| `LOCATION_MCP_KEY` | `mcp-token-proxy` to `location-gateway`. Optional: without it the location connector is off |

Pomerium's secrets and `LOCATION_MCP_KEY` go in through inline compose configs, so they don't show
in `docker inspect`.
The other containers' secrets do show in `docker inspect`, as everywhere else in this repo.

## Operations

After changing `mcp/compose.yaml`, `mcp/Caddyfile` or `.env`, always use `./nova.sh recreate`, not
`up`: Compose may not notice changes to inline configs or bind-mounted files.

### Kill switch: cut off every connector

```bash
# put a new `openssl rand -base64 32` value in POMERIUM_SHARED_SECRET in .env, then:
./nova.sh recreate mcp pomerium
```

Every token Claude holds stops working at once. Then reconnect each connector in Claude. To erase
the stored sessions too:

```bash
docker rm -f pomerium && docker volume rm mcp_pomerium_data && ./nova.sh up mcp
```

Fastest of all is `docker stop pomerium`, but `nova-heal` starts it again within 3 hours. If your
Authelia account may be compromised, change its password first, or it can just sign in again.

### Rollback

```bash
# remove mcp from COMPOSE_PROFILES in .env FIRST, or reconcile recreates it, then:
docker rm -f pomerium mcp-token-proxy oura-mcp
```

Nothing else depends on these. The Authelia block and `traefik_mcp` can stay. To remove
Pomerium from Authelia, empty `AUTHELIA_OIDC_POMERIUM_SECRET_HASH` (only that one: Immich's login
uses the other two, see `context/oidc.md`) and run `./nova.sh recreate authelia authelia`.

### Who called what

```bash
docker logs pomerium 2>&1 | grep mcp-tool
```

Pomerium logs the user, path and tool name for each request, never arguments or results.

### Backups

Never back up `mcp_oura_mcp_data` or `mcp_pomerium_data`. Both hold single-use refresh tokens, so
an old copy is useless and can break the live one. Backrest mounts every volume at `/volumes`, so
any plan covering `/volumes` must exclude **`/volumes/mcp_oura_mcp_data`** and
**`/volumes/mcp_pomerium_data`**. As of Dec 2026 the live Backrest has no plans, and PR #192
(backups as code) still needs those excludes. Recovery is always signing in again.

### Updating images

- **Pomerium and Caddy:** WUD announces new versions on Discord. Read the release notes, then
  change tag and digest together. Get the digest with
  `docker buildx imagetools inspect <image>:<tag> | grep -m1 Digest`.
- CI (`location/test/mcp.sh`) signs in through the new Pomerium and checks that only the listed tools
  get through. After updating it on nova, run the verify scripts and test a real sign-in. The MCP feature is young
  and its behaviour has changed between versions.
- **Oura:** by hand after a source review, see `context/oura-mcp.md`.

## Adding another MCP server

1. Add the service with the `mcp` profile, its own network and the same lockdown as `oura-mcp`.
2. If it needs a static token, add a port block to `mcp/Caddyfile`, **with the same `bind` line**,
   and join `mcp-token-proxy` to the new network. If it doesn't, still use the proxy, so Pomerium
   stays off the server's network. For a server in another stack, use an external network made by
   `nova.sh`, like `location_mcp`.
3. Add a Pomerium route in `mcp/compose.yaml` with the group rule and an explicit tool list.
4. Add a Traefik router with the same exact path list as `oura-mcp`, and a Kuma gate check
   in the `mcp-connectors` group.
5. **Add connectors in Claude more than an hour apart** (reason below).

## Known limits

- **Two connectors added within the same hour share one Authelia refresh token.** It works only
  once, so the second to renew is refused and that connector needs a new sign-in. An hour is
  Pomerium's `cookie_expire`; after that, signing in gets a fresh one.
- **`cookie_expire` (1h) must stay below Authelia's token lifespans (2h).** Otherwise Pomerium renews
  in the background and uses up the refresh token that Claude's renewal needs.
- **If Authelia is down**, Claude can't renew, so connectors stop within the hour.
- **Pomerium and `mcp-token-proxy` don't have a read-only root filesystem.** Compose refuses inline
  configs together with `read_only`. They run as non-root users with no capabilities instead.
- **Claude sees the names of blocked tools.** Pomerium filters calls, not the tool list.
- **Licence:** the official Pomerium image is under the Pomerium Community Edition License, not
  Apache-2.0. Free for individuals and small companies. It sends usage statistics by default;
  that is turned off here (`product_analytics: false`).

## Known failures

| Symptom | Likely cause |
|---|---|
| `[skip] mcp: no active services` | `COMPOSE_PROFILES=mcp` missing from `.env` |
| 404 on `/mcp` | Pomerium down or unhealthy, or Traefik not recreated since the pull (`mcp-ratelimit@file` unknown) |
| 502 / 504 | Traefik isn't on `traefik_mcp` (`./nova.sh recreate infra traefik`), or `mcp-token-proxy` is down |
| `network traefik_mcp ... could not be found` | Compose was run directly before `nova.sh` made the network: `./nova.sh up mcp` |
| Pomerium logs an OIDC discovery error | Authelia has no OIDC block: a value is missing, or Authelia wasn't recreated |
| Authelia: `invalid_client` | `POMERIUM_IDP_CLIENT_SECRET` and the hash don't belong together, or the hash lost its single quotes |
| Authelia signs in, then access is denied | Your account isn't in the Authelia group `admins` |
| Claude: "access denied" or "unauthorized" for one tool | The tool isn't in the route's list |
| Claude asks to sign in again within hours | Two connectors share a refresh token (above): reconnect one of them |
| Pomerium can't write to `/home/nonroot` | The volume isn't owned by 65532. Remove `mcp_pomerium_data` and recreate |
| 429 | Rate limit (60/min per IP); wait a minute |
| 413 | Request over 64 KB |
