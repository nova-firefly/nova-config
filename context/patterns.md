# Conventions & Patterns

Reference for consistent patterns when editing compose files or adding new services.

## Service Block Template

```yaml
  my-service:
    container_name: "my-service"
    image: "some/image:tag"
    environment:
      - "TZ=${TZ}"
      - "PUID=${PUID}"
      - "PGID=${PGID}"
    healthcheck:
      test: ["CMD-SHELL", "curl -fsS http://localhost:PORT/health >/dev/null || exit 1"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 30s
    labels:
      # Traefik
      traefik.enable: "true"
      traefik.http.routers.my-service.rule: "Host(`my-service.${NOVA_DOMAIN}`)"
      traefik.http.routers.my-service.entrypoints: "websecure"
      traefik.http.routers.my-service.tls: "true"
      traefik.http.services.my-service.loadbalancer.server.port: "PORT"
      # Homepage
      homepage.group: "Tools"           # Infrastructure | Media | Downloads | Tools | Development | Home Automation
      homepage.name: "My Service"
      homepage.icon: "my-service.svg"   # or .png; see gethomepage.dev/icons
      homepage.href: "https://my-service.${NOVA_DOMAIN}"
      homepage.description: "Short description"
      # WUD: auto-update by default for app containers; see "WUD Labels" below for notify-only cases
      wud.watch: "true"
      wud.watch.digest: "true"          # omit for versioned tags (e.g. postgres:15)
      wud.trigger.include: "docker.local,discord.notify"
    networks:
      - "traefik_default"
    ports:
      - "HOST_PORT:CONTAINER_PORT/tcp"
    restart: "unless-stopped"
    volumes:
      - "my_service_config:/config"
```

## Label Conventions

### Traefik Labels
- Router name matches service name (e.g. `traefik.http.routers.radarr.*`)
- Always set `entrypoints: websecure` and `tls: true`
- Only add `tls.certresolver: letsencrypt` when the service needs its own cert (usually not needed — wildcard cert handles subdomains)
- For services with multiple routes (e.g. movienight API vs frontend), use distinct router names

### Homepage Labels
- `homepage.group` must match a group defined in `homepage/settings.yaml`
- Icon format: `name.svg` or `name.png` (see https://gethomepage.dev/latest/configs/services/#icons)
- MDI icons: `mdi-iconname` (e.g. `mdi-popcorn`) — emoji icons (`emoji-🍿`) are NOT supported in homepage v1.10+
- `homepage.href` should use `https://` for externally-facing URLs
- **Only services with a web UI get homepage labels.** Sidecars, APIs and headless workers (AutoKuma, Actual MCP, DB containers) stay off the dashboard.
- Keep `homepage.description` to 1–3 words ("Subtitles", "Web terminal") so cards stay one line and more fit per screen. Status is an emoji (✅ up, ⏳ starting, 💤 asleep, ⚠️ unhealthy, ❌ down, ⏸️ paused, ❓ unknown), set in `homepage/custom.css`. Don't set `statusStyle: dot`: a bare colour only explains itself in a hover tooltip, which phones don't have.

### WUD Labels
- `wud.watch: "true"` — enable update watching
- `wud.watch.digest: "true"` — add for floating tags like `latest` (detects digest changes)
- `wud.watch: "false"` — explicitly disable (e.g. wud itself, volume-sharer)
- **Trigger policy** — pick based on blast radius:
  - **Auto-update** → `wud.trigger.include: "docker.local,discord.notify"`. Default for app
    containers on a floating tag (`:latest`, `:stable`, a major tag such as `:8`). WUD checks
    at 04:00, **and also when WUD starts and when a watched container is created**, so a
    `nova.sh up` can trigger updates right away. It pulls the new image and recreates the
    container via the Docker API, cloning the *running* container's config, so `.env`/bind-mount
    drift in the compose file can't affect it. That's why this is safe where the old
    `dockercompose` trigger wasn't (commit f5f901c). There's no rollback: healthchecks + Beszel
    surface a bad update.
    - `WUD_TRIGGER_DOCKER_LOCAL_THRESHOLD=minor` blocks semver **major** tag jumps globally.
      Without it, WUD moved recyclarr `:8` → `:9` and broke it.
    - Use `ghcr.io/linuxserver/*`, never `lscr.io/linuxserver/*`. WUD 8.4.0's lscr provider
      needs credentials and passes them to `docker pull`, which ghcr rejects.
    - **Compose can't see a tag change WUD made.** The docker trigger copies the old container's
      `com.docker.compose.config-hash` label, so after WUD moves `foo:8` → `foo:9`, `nova.sh up`
      thinks the container matches the compose file and leaves it on `:9`. Fix with
      `./nova.sh recreate <stack> <service>`. Prevent it by keeping auto-updated containers on
      floating tags (digest-only updates). If the tag is semver-like (`:8`, `:1`), add
      `wud.tag.include: "^8$"` so WUD never switches tags.
  - **Notify-only** → `wud.trigger.include: "discord.notify"`. For anything whose failure takes
    down the network, auth or the house, or risks data: traefik, authelia, adguard, sablier,
    gluetun, the `home` stack, databases, immich server/ML (version-locked trio), backrest,
    minecraft, and anything pinned to an exact version. Deploy manually via Arcane or
    `nova.sh update`.

## CI Deploy via Self-Hosted Runner

Canonical pattern for a repo whose CI needs to redeploy on nova directly (as opposed to
relying on WUD notify-only, or WUD `docker.local` auto-recreate). Live example:
`nova-firefly/movienight`. Runner infrastructure setup
is in `context/runners.md`; this section covers the workflow contract only.

Split the workflow across two runners:

- **Build** on `ubuntu-latest` — free minutes, publishes to GHCR.
- **Deploy** on `[self-hosted, nova, <repo>]` — runs inside the per-repo runner container,
  wired to `runners-socket-proxy` (write-allowlist) with a read-only `/nova-config` mount.

### GitHub side (once per repo)

- Add repo **variable** (not secret) `NOVA_CONFIG_PATH=/nova-config` under
  Settings → Secrets and variables → Actions → **Variables** tab. It is a container path,
  not sensitive — the `${{ vars.* }}` lookup will silently resolve to empty string if it
  is stored as a secret, breaking the deploy.
- Confirm no `NOVA_HOST` / `NOVA_USER` / `NOVA_SSH_KEY` / `NOVA_SSH_PORT` secrets exist at
  the repo **or** org level. Any leftover from the pre-runner era must be deleted — they
  are unused and one leaked private key away from full shell on nova.
- If the workflow triggers on `pull_request`, gate the deploy job on a fork guard:
  `if: github.event.pull_request.head.repo.full_name == github.repository`.

### Nova side (once per repo)

Add a runner service block in `infra/compose.yaml` following the sibling blocks (labels:
`nova,<repo>`; multi-env repos add extra comma-separated labels). Then `./nova.sh up infra`.
Full add-a-runner checklist: `context/runners.md § Add a runner`.

### Deploy job template

```yaml
deploy:
  needs: build-and-push
  runs-on: [self-hosted, nova, <repo>]
  timeout-minutes: 10
  permissions:
    contents: read
    packages: read
  steps:
    - name: Deploy
      env:
        NOVA_DIR: ${{ vars.NOVA_CONFIG_PATH }}
      run: |
        cd "$NOVA_DIR"
        ./nova.sh update <stack>
```

Use `./nova.sh update <stack>` for the common case (VKT does this). Use an explicit
`docker compose pull && up -d` + per-service verify loop when the workflow needs to gate
on specific containers reporting `running` before declaring success (movienight does this
for its 3-service stack).

### GHCR pull without `docker login`

Only needed if the workflow pulls **private** GHCR images. `runners-socket-proxy` has
`AUTH=0` — `docker login` POSTs to the daemon's `/auth` endpoint, which the proxy blocks
on purpose (narrower runner blast radius). Write `~/.docker/config.json` directly instead:

```bash
mkdir -p "$HOME/.docker" && umask 077
AUTH_B64=$(printf '%s:%s' "${{ github.actor }}" "${{ secrets.GITHUB_TOKEN }}" | base64 -w 0)
printf '{"auths":{"ghcr.io":{"auth":"%s"}}}\n' "$AUTH_B64" > "$HOME/.docker/config.json"
docker compose -f "$COMPOSE_FILE" pull
```

The file dies with the ephemeral runner at end-of-job. Public packages (and repo-linked
GHCR packages that inherit the repo's read visibility) pull anonymously — skip this step.

## Security Hardening (cap_drop)

Applied to most media/arr services. Standard list:

```yaml
    cap_drop:
      - "AUDIT_CONTROL"
      - "BLOCK_SUSPEND"
      - "DAC_READ_SEARCH"
      - "IPC_LOCK"
      - "IPC_OWNER"
      - "LEASE"
      - "LINUX_IMMUTABLE"
      - "MAC_ADMIN"
      - "MAC_OVERRIDE"
      - "NET_ADMIN"
      - "NET_BROADCAST"
      - "SYSLOG"
      - "SYS_ADMIN"
      - "SYS_BOOT"
      - "SYS_MODULE"
      - "SYS_NICE"
      - "SYS_PACCT"
      - "SYS_PTRACE"
      - "SYS_RAWIO"
      - "SYS_RESOURCE"
      - "SYS_TIME"
      - "SYS_TTY_CONFIG"
      - "WAKE_ALARM"
```

Note: `cap_drop` uses names without `CAP_` prefix (sonarr mistakenly uses the prefix — both work).
Do not apply to services that need privileges: traefik, gluetun (needs NET_ADMIN), glances (needs host pid/network), arcane.

## Volume Patterns

### External volumes (pre-created, persistent across recreates)
```yaml
    volumes:
      - "service_config:/config"

volumes:
  service_config:
    external: true
```
Create before first `up`: `docker volume create service_config`

### Bind mounts (host path directly)
```yaml
    volumes:
      - "/data1/some/path:/container/path"
      - "./relative/path:/container/path"   # relative to compose file location
```

### Read-only mounts
```yaml
      - "/var/run/docker.sock:/var/run/docker.sock:ro"
```

### Dedicated-filesystem bind mounts (for data that can grow without bound)

Named volumes all live on the root LV. Anything that can grow fast and without limit —
torrent downloads, scratch space, large caches — must NOT be a named volume, because filling
the root filesystem takes down every stateful container on the host at once (SQLite and
Postgres both fail hard on `ENOSPC`).

Give it its own LVM volume and bind-mount it instead:

```yaml
    volumes:
      - "/srv/downloads/qbittorrent:/downloads"   # own LV, not a named volume
```

Two conventions that matter:

- **Mount the LV one level above the bind source** (`/srv/downloads` is the mount point,
  `/srv/downloads/qbittorrent` is what gets bound). This keeps ext4's `lost+found` out of the
  container, where *arr import scanners would trip over it.
- **Keep the container-side path unchanged** when migrating an existing named volume. Because
  `/downloads` stayed `/downloads`, qBittorrent's stored resume-data paths remained valid and
  no force-recheck was needed.

Add the mount point to `MONITOR_MOUNTS` in `host-scripts/disk-space-guard.sh`, and if the dev
containers need to inspect it, add a `:ro` bind in `dev/compose.yaml` — such data does not
appear under `/mnt/volumes`.

Precedent: `/srv/downloads` for qBittorrent (see `context/stacks.md` storage topology).

### Private data: keep it out of named volumes

Every named volume is served over Samba by `volume-sharer` and mounted in the dev containers at
`/mnt/volumes`. Data that neither should see is bind-mounted from a folder under `/srv` instead,
with an encrypted copy in a named volume for Backrest. Precedent: `location`.

## Network Patterns

### Standard internet-facing service
```yaml
    networks:
      - "traefik_default"

networks:
  traefik_default:
    external: true
    name: "traefik_default"
```

### Dedicated Traefik network (public service with sensitive data)
On `traefik_default` every container can reach every other one directly, skipping Traefik. To
avoid that, give the service its own external network, attach only it and `traefik`, add an
`ensure_*_network` call in `nova.sh`, and set `traefik.docker.network: "<network>"` on the
service (Traefik defaults to `traefik_default`). Pick a name that sorts after `traefik_default`
so Traefik's default gateway doesn't move. Traefik must be recreated to join. Example:
`traefik_mcp` (`context/mcp.md`).

### Internal-only network (DB isolation)
```yaml
networks:
  mystack_internal:
    internal: true
```

### Host network mode
```yaml
    network_mode: "host"
```
Services in host mode cannot use Traefik Docker labels — add routes to `traefik/dynamic.yaml` instead.

### Sidecar network (transmission inside gluetun)
```yaml
    network_mode: "service:gluetun"
```
The sidecar inherits the gateway service's network namespace. Put Traefik labels on the gateway service, not the sidecar.

**Gotcha — recreating the gateway:** Docker resolves `service:gluetun` to a concrete container ID (`container:<id>`) at create-time. If gluetun is recreated standalone (e.g. via Arcane "recreate"), the sidecar's network namespace pointer becomes a dead reference and the sidecar fails with `joining network namespace of container: No such container: <id>` (exit 128). Always **force-recreate the sidecar together with the gateway**: `./nova.sh recreate media qbittorrent` after recreating gluetun, or recreate the whole stack at once.

## Relative Bind-Mount Paths

Stack compose files use `../<dir>` to reach sibling stack directories (e.g. `../decluttarr/config.yaml:/app/config/config.yaml:ro`). `nova.sh` runs `docker compose -f <stack>/compose.yaml`, and compose resolves relative paths against the compose file's own directory, so these hit the real host tree. Any tool that runs `docker compose` from a *different* path (a container with the repo mounted somewhere else) must mount it at the **same absolute path** as on the host, or Docker silently creates empty dirs at the bogus path and bind-mounts those (shows up as `IsADirectoryError`, `command not found`, or empty config dirs).

## Stack File Header

Each compose file begins with a comment block:
```yaml
# Stack Name Stack - Brief description
# Usage: ./nova.sh up STACK   (or: docker compose -f STACK/compose.yaml up -d)
# Requires .env file for: VAR1, VAR2
```

## Environment Variable Conventions

- All secrets in `.env` (never inline in compose files)
- Reference as `${VAR_NAME}` in compose YAML
- Document in `.env.example` with:
  - Section header comment with stack name
  - Inline comment explaining purpose and how to generate
- Shared vars (`TZ`, `PUID`, `PGID`, `NOVA_HOSTNAME`, `NOVA_DOMAIN`) available to all stacks
- **Always set `TZ=${TZ}`**, even on services that look timezone-agnostic. A container
  without it runs UTC, and anything with an internal scheduler will quietly run its jobs at
  the wrong wall-clock time. Plex is the cautionary tale: it was the only media service
  missing `TZ`, so its 02:00–05:00 "butler" maintenance window (chapter thumbnails, deep
  analysis) actually ran 20:00–23:00 Mountain and competed with prime-time transcodes.
  Audit with: `grep -L 'TZ=' */compose.yaml` and check per-service inside each file.

### Opt-in services (compose profiles)
A new service that needs secrets not yet in the host's `.env` gets
`profiles: ["<name>"]` and soft `${VAR:-}` defaults, and is switched on with
`COMPOSE_PROFILES=<name>` in `.env`. Don't use `${VAR:?}` for it: compose checks that guard
even for inactive profiles, so one missing value breaks every command on the stack, and
heal/reconcile skip the stack silently. A stack may be entirely opt-in: `nova.sh`
skips it while it has no active services. Examples: `mcp`, `location`. All
stacks share one comma-separated line: `COMPOSE_PROFILES=mcp,location`.

### Secrets that `docker inspect` must not show

Container environments are readable through `docker inspect` from the dev containers. For a key
that must stay out of there, use a compose secret fed from `.env` and read the file in the
container. Limits: it does not work with `read_only: true`, and a changed value needs
`./nova.sh recreate <stack> <service>`. Precedent: `location`.

If the key is optional, use an inline `configs:` entry with `${MY_KEY:-}` instead: compose refuses to
start a service whose secret variable is missing from `.env`. Keep some fixed text in `content`,
because compose drops an empty config. Precedent: `location_mcp_key`.

```yaml
secrets:
  my_key:
    environment: "MY_KEY"   # appears in the container as /run/secrets/my_key
```

## Healthcheck Patterns

### HTTP endpoint
```yaml
    healthcheck:
      test: ["CMD-SHELL", "curl -fsS http://localhost:PORT/path >/dev/null || exit 1"]
      interval: 30s
      timeout: 5s
      retries: 3
      start_period: 30s
```

### PostgreSQL
```yaml
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U USERNAME -d DBNAME"]
      interval: 10s
      timeout: 5s
      retries: 5
```

### Disable healthcheck
```yaml
    healthcheck:
      disable: true
```

## Adding a New Stack

1. Create `<name>/compose.yaml` with the header comment block, and `<name>/.env` as a symlink to `../.env` (`git add -f`)
2. Add `<name>` to the `ALL_STACKS` array in `nova.sh`
3. Add env vars to `.env.example` with `# Stack: name` annotation
4. Update `context/stacks.md`

If the stack needs `.env` values before it can start, make it opt-in: see "Opt-in services
(compose profiles)" above. Reconcile runs `up` on every stack within 15 minutes of a merge
reaching the host.

## On-Demand Container Spin-Up (Sablier)

For services used occasionally (photo tools, ad-hoc utilities), Sablier stops them after idle timeout and restarts on the next HTTP request. Traefik shows a themed loading page during cold start.

**Infrastructure:** `sablier` + `socket-proxy-sablier` in `infra/compose.yaml`; plugin registered in the Traefik static args (`--experimental.plugins.sablier.*`); one middleware per on-demand service defined in `traefik/dynamic.yaml` as `sablier-<service>@file` (60m session, ghost theme). Each service has its own middleware + group so a hit on one doesn't wake unrelated services.

**To make an existing service on-demand:**

1. Add a per-service middleware block in `traefik/dynamic.yaml` next to the existing `sablier-<service>` blocks — copy one and change `group:` and `displayName:` to match the new service.

2. In the service's Traefik labels, prepend `traefik.docker.allownonrunning: "true"` and reference the matching middleware **after** `authelia@file`:

   ```yaml
   traefik.docker.allownonrunning: "true"
   traefik.http.routers.myservice.middlewares: "authelia@file,sablier-myservice@file"
   sablier.enable: "true"
   sablier.group: "myservice"
   ```

3. Leave `restart: unless-stopped` in place — Sablier issues an explicit `docker stop`, which `unless-stopped` honours (won't fight it).

4. Add Homepage tile hints so the sleeping state reads as "idle" instead of "broken":

   ```yaml
   homepage.description: "<short desc>"
   homepage.id: "ondemand-<service>"
   ```

   Homepage's docker provider (`homepage/docker.yaml` → `socket-proxy`) surfaces container state as an emoji. The `ondemand-` id prefix makes `homepage/custom.css` show 💤 instead of ❌ while Sablier has the container stopped (or created but never woken), so idle reads differently from down without any extra description text. Clicking the tile navigates to the URL and Traefik/Sablier handle the wake via the ghost loading page — no separate button needed.

5. Verify: hit the URL after a fresh boot, cancel any active session (or wait 60m), then hit again — you should see the ghost loading theme, then the app. Homepage's tile should show 💤 while stopped and ✅ after the wake.

**Group semantics:** the Sablier plugin wakes/sleeps every container whose `sablier.group` label matches the `group` field of the middleware that was hit. For independent lifecycles (the default now), each service gets its own middleware with a unique `group` and a matching `sablier.group` label. If two services *must* wake together (e.g. a frontend that can't function without its backend — see `sablier-movienight-test` in `dynamic.yaml`), give them the same `sablier.group` value and point them at a shared middleware.

**Never put on-demand:**
- Databases (Postgres, Redis, MariaDB) — always up.
- Immich, media stack — mobile apps poll constantly, defeating idle.
- Authelia, Traefik, homepage, monitoring — infrastructure must be reachable.
- Home Assistant / Z-Wave — event driven, cannot miss triggers.

**Cold-start tuning:** if a service's `healthcheck.start_period` is longer than the loading-page refresh interval, the ghost theme will still poll and the container will surface when ready. If cold start exceeds a few minutes, consider raising `refreshFrequency` on the middleware or switching to `blocking` mode with an appropriate `timeout`.

**Long-lived connections:** the middleware sets `keepAliveInterval: 30s` so SSE, WebSockets, and long uploads renew the session while active. If a service depends heavily on WebSockets and users report drop-outs, drop this to `10s` or increase `sessionDuration`.

**Apps started outside Sablier:** `nova up`, a WUD update or a host reboot starts on-demand containers without a Sablier session. With only the default `auto-stop-on-startup` they would run until someone visited them. Sablier runs with `--provider.auto-warm-externally-started=true` and `--sessions.default-duration=60m`, so it gives such a container a 60m session and stops it when that expires. Keep this in Sablier rather than in `nova.sh`: it also covers reboots and WUD.

**Interaction with `nova.sh reconcile` and `nova-heal`:**

- `nova.sh reconcile` (systemd timer, every 15m via `host-scripts/nova-reconcile.timer`) checks each stack with `docker ps -a` — a container in `exited` state still exists, so a Sablier-stopped service is treated as *present* and never recreated. A long-running service (not Sablier, not `restart: "no"`) whose container has been stopped for over 5 minutes is logged as `[STOPPED]` and pushed to ntfy once per outage, but not started: that is heal's job, and it may be a deliberate `docker stop`. When something *is* missing it runs `up -d --no-recreate` on the missing services only (a whole-stack `up -d` would wake every sleeping app in that stack), and a missing Sablier service is only `create`d, left stopped for Sablier to wake on the next visit.
- `nova-heal.sh` (systemd timer, every 3h via `host-scripts/nova-heal.timer`) calls `nova.sh heal`, which is `up --no-recreate` per stack minus sleeping apps (`sablier.enable=true`) and one-shots (`restart: "no"`, e.g. `minecraft-extensions`). Sablier-stopped services and finished jobs are left alone; only genuinely-crashed or unstarted long-running containers get recovered. If you add `nova.sh heal` invocations elsewhere, keep this filter — bare `up --no-recreate` would fight Sablier every timer tick and generate phantom "container recovered" ntfys. **Mark every one-shot service `restart: "no"`** so heal recognises it.
- **The timers run installed copies.** `install-nova-heal.sh` / `install-nova-reconcile.sh` / `install-nova-location-areas.sh` render `host-scripts/nova-{heal,reconcile,location-areas}.*` into `/usr/local/bin` and `/etc/systemd/system` once; editing the repo changes nothing until you rerun them. `nova health` prints a `DRIFT:` line per stale file. A never-reinstalled `nova-heal.sh` kept running plain `nova.sh up` every 3h until Dec 2026, waking all nine sleeping apps per tick. The timers run as root on a repo owned by the host user, so any `git` call in a wrapper needs `-c safe.directory=<repo>` (git refuses other-owner repos); without it heal read the branch as `unknown` and skipped every run silently. Both wrappers skip unless the live tree is on `main`/`master` (heal since PR #201, reconcile after a Dec 2026 rollback from a stale feature branch), so testing a branch on the host pauses self-healing. Wrapper exits before `nova.sh` are logged to `/mnt/nova-logs` as `nova-heal.sh` / `nova-reconcile.sh` entries.
- **Both loops tolerate a per-stack failure, and any new stack loop must too.** `nova.sh` runs under `set -euo pipefail`, so an unguarded `run_compose` inside the loop aborts the whole run at the first bad stack and silently skips every stack after it in `ALL_STACKS` — this is exactly what happened to `heal`: an unpullable image in `dev` (8th of 13) left `tools`, `movienight`, `movienight-test`, `strava-hevy` and `todoassist` unhealed for weeks, with nothing in the ntfy alert to say so. Wrap the call in `if ! ...; then`, collect the failed stack names, and exit non-zero at the end with `_NTFY_DETAIL` set so the push names them.

**Version bumps:** the plugin version (in Traefik static args) and the daemon image tag (on the sablier service) must stay compatible. Bump both together; test the wake flow on a low-traffic candidate before merging.

## Adding a Host-Mode Service to Traefik

Edit `traefik/dynamic.yaml`:
```yaml
http:
  routers:
    myservice:
      rule: Host(`myservice.{{ env "NOVA_DOMAIN" }}`)
      entrypoints:
        - websecure
      tls: {}
      service: myservice
  services:
    myservice:
      loadBalancer:
        servers:
          - url: http://host.docker.internal:PORT
        passHostHeader: true
```

## Alert Channels (ntfy)

Self-hosted ntfy (`tools` stack) at `ntfy.${NOVA_DOMAIN}`. Topics:

| Topic | Publisher | Contents |
|---|---|---|
| `nova-compose` (`NTFY_TOPIC`) | `nova.sh` | up/down/update/heal/reconcile results |
| `nova-uptime` | Uptime Kuma (via AutoKuma) | end-to-end check failures/recoveries and TLS expiry (see "Uptime Kuma Monitors") |
| `nova-hardware` | Beszel | every Beszel alert: host down, CPU/memory/disk/temperature thresholds, container health, S.M.A.R.T. drive FAILED |

Discord (`discord.notify`) stays for WUD image-update chatter only.

**Beszel setup (one account, set in the UI, not compose):** Settings → Notifications → `ntfy://ntfy:80/nova-hardware?scheme=http&title=Beszel`. The hub reaches ntfy directly on `traefik_default` (plain HTTP), not through Traefik. That only works because the account is an **admin**: Beszel blocks internal notification hosts for non-admin accounts (`internal/alerts/notification_client.go`). S.M.A.R.T. pass→FAIL notifications are built in (no opt-in) and go to every user the system is shared with (`internal/alerts/alerts_smart.go`); all other alerts are enabled per system in the UI. Declarative provisioning of notifications is upstream issue henrygd/beszel#2527.

## Uptime Kuma Monitors (AutoKuma labels)

Uptime Kuma monitors are **declared as labels** on the service they test. `autokuma` (tools
stack) syncs them into Kuma, removes them about 10 min after the container is gone, and
leaves hand-made UI monitors alone.

**What Kuma is for here:** what Beszel and Docker healthchecks can't see — whether a
user can actually reach the app. Beszel already alerts on container health (`nova-hardware`),
and `nova-heal` restarts stopped containers, so **don't add plain container-is-running
(`docker`-type) monitors**. In Kuma 1.x an unhealthy container only shows PENDING anyway.

### Rules for a meaningful check
- **User-facing route → edge check** (`https://<app>.${NOVA_DOMAIN}/...`). It goes through
  Traefik, TLS and AdGuard's LAN rewrite, so one monitor covers the whole path, and it alerts
  on cert expiry.
- **Behind Authelia → internal check** (`http://<container>:<port>/...`). An edge request
  without a login stops at Authelia's 302 and never reaches the app. The `authelia-gate`
  monitor checks the forward-auth chain once for all of them.
- **Hit a real health/API endpoint and match a keyword** (`/ping` → `OK`, `/api/server/ping`
  → `pong`), not the SPA root. Many SPAs answer 200 for any path. zwave-js-ui's `/health` is
  one example, so it has no monitor.
- **Skip** Sablier-managed services (idle-stopped on purpose), one-shot/cron containers
  (kometa, recyclarr, decluttarr) and internal plumbing (socket proxies, runners, databases).

### The `health` snippet (one per container)
```yaml
labels:
  kuma.__health: '"Sonarr", "http://sonarr:8989/ping", "OK"'               # internal, keyword
  kuma.__health: '"Immich", "https://immich.${NOVA_DOMAIN}/api/server/ping", "pong"'  # edge
```
Args (JSON, double quotes): display name, URL, optional keyword. A `keyword` monitor is made
when a keyword is given, `http` otherwise. `http://` URLs go into the group
`Stack: <compose project>`, `https://` URLs into `Edge (HTTPS via Traefik)` with TLS-expiry alerts.
The monitor id is the slugified container name. **Ids share one namespace across monitors, groups and notifications**, so a raw-label id must not equal any container name. The notification is `nova-uptime`, not `ntfy`, for that reason. Retries (2 × 30s) and the ntfy notification come
from `AUTOKUMA__DEFAULT_SETTINGS` in `tools/compose.yaml`.

### Anything else → raw labels
`kuma.<id>.<type>.<setting>: <value>` (POST/GraphQL, DNS, GameDig, expected 302…). Set
`parent_name` to an existing group id (`edge`, `stack-<project>`). If no snippet in that stack
declares the group, declare it too (`kuma.stack-dns.group.name: "Stack: dns"`). Examples:
`movienight-backend` (POST), `authelia` (gate), `adguard` (dns), `minecraft` (gamedig),
`pomerium` and `actual-mcp` (shared `MCP connectors` group; a green "401 - Unauthorized" is correct).
Field names: https://autokuma.bigboot.dev/dev/entity-types/
