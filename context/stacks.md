# Stack & Service Inventory

All stacks managed via `./nova.sh` (or via the Dockge UI at `dockge.${NOVA_DOMAIN}`). Stack order in `ALL_STACKS` (nova.sh) controls startup order. Each stack lives in its own directory containing `compose.yaml` and a `.env` symlink to the shared root `.env`.

## Stack Summary

| Stack | File | Services |
|-------|------|----------|
| infra | infra/compose.yaml | traefik, homepage, arcane, dockge, duckdns, glances, beszel, beszel-agent, volume-sharer, wud, socket-proxy, socket-proxy-sablier, sablier, runners-socket-proxy, nova-config-sync, runner-nova-config, runner-movienight, runner-todoassist |
| dns | dns/compose.yaml | adguard, certs-dumper |
| authelia | authelia/compose.yaml | authelia, redis |
| media | media/compose.yaml | plex, radarr, sonarr, bazarr, prowlarr, tautulli, seerr, kometa, kometa-quickstart, internal-webhook, gluetun, qbittorrent, metube, decluttarr, recyclarr, homescreen-hero |
| immich | immich/compose.yaml | immich-server, immich-machine-learning, immich-postgres, immich-redis, immich-power-tools, immich-pet-tagger |
| home | home/compose.yaml | homeassistant, zwave-js-ui, music-assistant, matter-server |
| movienight | movienight/compose.yaml | movienight-frontend, movienight-backend, movienight-db |
| dev | dev/compose.yaml | claude-dev |
| tools | tools/compose.yaml | actual, actual-mcp, stirling-pdf, vikunja, uptime-kuma, ntfy, snapotter, shell |
| backup | backup/compose.yaml | backrest |
| gaming | gaming/compose.yaml | minecraft |
| movienight-test | movienight-test/compose.yaml | movienight-test-frontend, movienight-test-backend, movienight-test-db (CI-only; excluded from reconcile). Frontend + backend are **on-demand via Sablier** (group `movienight-test`, 60m idle); DB stays running. |
| strava-hevy | strava-hevy/compose.yaml | strava-hevy |
| todoassist | todoassist/compose.yaml | todoassist |
| hermes | hermes/compose.yaml | hermes |

---

## infra stack (`infra/compose.yaml`)

**Purpose:** Core infrastructure — reverse proxy, DNS, dashboard, monitoring, updates

| Service | Image | Port(s) | URL | Notes |
|---------|-------|---------|-----|-------|
| traefik | traefik:v3.6 | 80, 443 | traefik.NOVA_DOMAIN | Wildcard TLS via DuckDNS DNS-01 challenge |
| homepage | ghcr.io/gethomepage/homepage | 3000 | home.NOVA_DOMAIN | Dashboard; reads Docker labels + `../homepage/` config (root-level dir). Also reachable from the LAN at the same URL via the `dns` stack's DNS rewrite — no separate local dashboard needed. |
| arcane | ghcr.io/getarcaneapp/arcane | 3552 | arcane.NOVA_DOMAIN | Container management UI (per-container) |
| dockge | louislam/dockge:1 | 5001 | dockge.NOVA_DOMAIN | Compose stack manager (per-stack); mobile-friendly; reads/writes `<stack>/compose.yaml` on disk via **identity-mapped** `${NOVA_CONFIG_PATH}:${NOVA_CONFIG_PATH}` mount (host path = in-container path) so `../foo` bind-mounts in stack files resolve identically inside Dockge and on the host |
| duckdns | lscr.io/linuxserver/duckdns | — | — | Dynamic DNS updater |
| glances | nicolargo/glances:latest-full | 61208 (host) | glances.NOVA_DOMAIN | System monitor; host network mode → routed via traefik/dynamic.yaml |
| beszel | henrygd/beszel:latest | 127.0.0.1:8091 → 8090 | beszel.NOVA_DOMAIN | Monitoring hub with CPU/memory/network **history** for host + every container (Glances is live-only). Behind Authelia; `DISABLE_SSH=true`. Volume `beszel_data` |
| beszel-agent | henrygd/beszel-agent:alpine | — (host network, unix-socket listener) | — | **Also does S.M.A.R.T. (replaced Scrutiny)**: the 4 SATA drives are passed in by `/dev/disk/by-id/wwn-…` with `SYS_RAWIO`; failures alert via ntfy `nova-hardware` (see patterns.md → Alert Channels). Connects to the hub over WebSocket at `127.0.0.1:8091` (bypasses Authelia). Reads Docker via `socket-proxy` (`DOCKER_HOST=tcp://127.0.0.1:2375`). Needs `BESZEL_AGENT_KEY` + `BESZEL_AGENT_TOKEN` from the hub UI; restart-loops until set. Volume `beszel_agent_data` |
| volume-sharer | gdiepen/volume-sharer | 139, 445 (host) | — | Samba share of Docker volumes |
| wud | getwud/wud | 3003→3000 | wud.NOVA_DOMAIN | Watch Update Docker; notify-only (Discord). Manual deploys via Dockge / Arcane / `nova.sh update` |
| socket-proxy-sablier | tecnativa/docker-socket-proxy | — | — | Scoped write-allowlist socket proxy for Sablier only. `CONTAINERS=1,POST=1,INFO=1,VERSION=1,EVENTS=1`; no IMAGES/NETWORKS/VOLUMES/EXEC/BUILD/SYSTEM/SECRETS. Reachable only on `sablier_internal` (internal-only bridge, no egress). |
| sablier | sablierapp/sablier:1.15.0 | 10000 (internal only) | — | On-demand container controller: stops idle containers, wakes them on the next HTTP request via a Traefik plugin. Target services opt in with `sablier.enable=true` + `sablier.group=<service>` labels plus a matching per-service `sablier-<service>@file` middleware (one per on-demand service for independent lifecycles). See `context/patterns.md` for the pattern. Plugin version pinned in traefik's static args (`v1.3.0`) and daemon image tag must stay compatible. |
| runners-socket-proxy | tecnativa/docker-socket-proxy | — | — | Write-allowlist socket proxy for self-hosted runners (POST=1, EXEC=0, BUILD=0, SECRETS=0, SYSTEM=0); reachable only on `runners_net` |
| nova-config-sync | alpine/git (pinned digest) | — | — | Sole writer to `/srv/nova-config`; loops `git fetch && reset --hard origin/main` every 10 min. Replaces the deleted `.github/workflows/sync.yml` Actions round-trip |
| runner-nova-config | myoung34/github-runner (pinned digest) | — | — | Ephemeral self-hosted runner for `nova-firefly/nova-config`; labels `nova,nova-config`; jobs launch via `runners-socket-proxy` |
| runner-movienight | myoung34/github-runner (pinned digest) | — | — | Ephemeral runner for `nova-firefly/movienight`; serves both prod and test via labels `nova,movienight,movienight-test` (one runner per repo, not per environment) |

**External volumes:** `traefik_acme`, `samba_config`, `arcane_data`, `dockge_data`, `beszel_data`, `beszel_agent_data`

**External networks:** `traefik_default` (shared)

**Compose-managed networks:** `runners_net` (bridge, not internal — carries runner ↔ proxy traffic and gives runners outbound internet for GitHub long-poll), `sablier_internal` (bridge, `internal: true` — sablier ↔ socket-proxy-sablier only, no egress)

**Compose-managed volumes:** `runner_nova_config_state`, `runner_movienight_state`, `runner_todoassist_state` — per-runner registration state so ephemeral runners don't re-register on every restart

**Required env:** `GH_PAT` for the three runner containers (fine-grained PAT scoped to all three runner repos with `Administration: write`). See `context/runners.md` for setup, digest pinning, rotation, and troubleshooting.

**WUD mode:** notify-only (Discord). Manual deploys via Arcane UI or `nova.sh update`. Runner images are explicitly `wud.watch: "false"` — they are digest-pinned and updated only via deliberate PRs.

---

## dns stack (`dns/compose.yaml`)

| Service | Image | Port(s) | Route | Notes |
|---|---|---|---|---|
| adguard | adguard/adguardhome:latest | 53 (tcp+udp), 3001 (web UI), 853 (DoT, LAN only) — `network_mode: host` | dns.NOVA_DOMAIN | Local DNS resolver; exists specifically to make `*.NOVA_DOMAIN` resolve to nova's LAN IP for devices on the LAN (DNS rewrite, not a Traefik route) |
| certs-dumper | ldez/traefik-certs-dumper:latest | — (`network_mode: none`) | — | Copies Traefik's wildcard cert out of `acme.json` (read-only) into `adguard_certs` for AdGuard's DNS-over-TLS; see "Encrypted DNS" below |

Split into its own stack (not folded into `infra`) because its blast radius is different — taking it down affects LAN-wide DNS resolution for every device, not just the reverse-proxy/dashboard stack. Router DHCP hands out nova's LAN IP as primary DNS with the router itself (`192.168.0.1`) as secondary, so an outage here degrades gracefully instead of breaking LAN-wide DNS — see the fallback/failover note below.

**`network_mode: host`, not `traefik_default`:** publishing host port 53 from a container on a Docker bridge network collides with Docker's own embedded DNS, which already binds port 53 on every bridge network's gateway IP — confirmed by ruling out everything else first (stale container, stale iptables/nft/ip6tables nat rules, portallocator state via a full `dockerd` restart, orphaned `docker-proxy` processes — all clean, yet the bind still failed identically every time). Same reason `plex`/`ha`/`ma`/`glances` run host-networked: routed manually via `dynamic.yaml` (`dns` router → `adguard-local` service → `http://host.docker.internal:3001`) instead of `traefik.*` labels, though `homepage.*` labels still work fine on a host-network container.

**`command:` note:** the image's entrypoint execs the binary directly (no wrapper script appending args to a default CMD), so `command:` in compose fully *replaces* the image's default args rather than layering on top. The `command:` here must always include `--work-dir /opt/adguardhome/work --config /opt/adguardhome/conf/AdGuardHome.yaml` alongside `--web-addr` — omitting the first two silently drops config persistence (AdGuardHome falls back to internal default paths instead of the mounted volumes, so every restart looks like a fresh install and any DNS rewrites configured through the wizard vanish on the next restart). Learned this the hard way; don't trim this list down to "just the flag you need."

**Bootstrap:** `docker volume create adguard_work && docker volume create adguard_conf` before first `nova.sh up dns` (external volumes, not auto-created). First boot has no `AdGuardHome.yaml` yet, so the setup wizard listens on port 3001 directly on the host — reach it at `http://<nova's LAN IP>:3001` once to complete setup (admin password, confirm web UI stays on 3001 / DNS on 53 to match `dynamic.yaml`'s `adguard-local` service). **On Ubuntu, this will fail with `listen udp 0.0.0.0:53: bind: address already in use`** even though `ss`/`lsof` show nothing but `systemd-resolved` on loopback (`127.0.0.53`/`127.0.0.54`) — its stub listener still blocks AdGuard's wildcard bind. Fix (disables just the stub listener, not `systemd-resolved` itself): see [AdGuard's FAQ](https://adguard-dns.io/kb/adguard-home/faq/#bindinuse) — `/etc/systemd/resolved.conf.d/adguardhome.conf` with `DNSStubListener=no` + `DNS=127.0.0.1`, re-point `/etc/resolv.conf` at `/run/systemd/resolve/resolv.conf`, `systemctl reload-or-restart systemd-resolved`.

Then add DNS rewrites for `NOVA_DOMAIN` and `*.NOVA_DOMAIN` → nova's LAN IP (Filters → DNS rewrites). This lets LAN clients resolve the exact same hostnames used remotely straight to nova's LAN IP — they hit the same Traefik routers, same TLS certs, same Authelia login as everyone else. No separate local dashboard or LAN-only hostnames needed.

**Why this exists:** the LAN's actual router is the Quantum Fiber **Q1000K** — confirmed via `ip route show default` + a traceroute showing a public IP at hop 2, meaning the Q1000K itself holds the public WAN IP and does all NAT/DHCP (an earlier "Lumen C4000" reference turned out to be a mix-up; no such device is in the active path — there's a separate **W1700K**, but that's just a WiFi 7 access point, not a router). The Q1000K has no confirmed NAT loopback/hairpin NAT support, and its **DNS Host Mapping** field (Advanced Setup → LAN Settings) caps hostnames at 20 characters — confirmed by directly testing it — too short for any real `*.NOVA_DOMAIN` name. So LAN clients can't reach `*.NOVA_DOMAIN` directly without this.

**Browser gotcha:** Chromium-based browsers (confirmed on Vivaldi) can have "Secure DNS" (DNS-over-HTTPS) enabled, which resolves hostnames via the browser's own encrypted DNS straight to a cloud provider — bypassing AdGuard and the OS resolver entirely, so the rewrite never applies and you get the same hairpin-NAT-style timeout as before. Turn it off (or set it to follow the OS/current network resolver) in the browser's privacy settings if `*.NOVA_DOMAIN` doesn't resolve locally despite DNS being configured correctly.

**Before pointing the router's DHCP DNS setting here:** test by manually setting one device's DNS server to nova's LAN IP first (confirm both external sites and `*.NOVA_DOMAIN` resolve correctly, and that DNS still works if the `adguard` container is briefly stopped — proving the fallback actually kicks in). Once confirmed, on the Q1000K admin UI (`192.168.0.1` or `http://modem`): **Advanced Setup → LAN Settings → DHCP Settings → DHCP DNS Type: Custom Servers**, Primary DNS = nova's LAN IP, Secondary DNS = `192.168.0.1` (the router itself — **not** a public resolver like `1.1.1.1`; see "Encrypted DNS" below for why Android needs the secondary to lack DoT). The secondary matters: if the `dns` stack or host goes down, clients fail over to it instead of losing all DNS resolution LAN-wide.

**Encrypted DNS (DNS-over-TLS on port 853, LAN only).** Why this matters for Android (verified in AOSP `DnsResolver`, `res_send.cpp` / `DnsTlsDispatcher.cpp`): with Private DNS on **Automatic** (the default), Android probes *every* DHCP-provided DNS server on port 853, and once any of them answers it sends **all** queries over DoT to the validated ones only, falling back to plain DNS only if none work. `1.1.1.1` (the router's secondary) supports DoT and AdGuard didn't, so the phone was sending everything to Cloudflare at home and getting the WAN IP for `*.NOVA_DOMAIN` (the ntfy failures). Adding DoT to AdGuard alone does **not** fix that: validated servers are kept in a map sorted by IP address (`AddressComparator` in `DnsTlsServer.cpp`), not DHCP order, so `1.1.1.1` always sorts ahead of `192.168.0.x` and wins. Confirmed in the query log: the phone passed DoT validation against AdGuard (`*-dnsotls-ds.metric.gstatic.com` probes) but none of its real queries arrived. **The secondary DNS must be a server without DoT** — the router itself (`192.168.0.1`, answers plain DNS, 853 closed). Then AdGuard is the only DoT server, so Android sends everything to it encrypted; if nova is down, opportunistic mode falls back to plain DNS and the router answers. Automatic mode does **not** check the certificate (`DnsTlsSocket.cpp` only verifies when a hostname is set), so the real cert is for correctness/strict-mode clients, not required by Android. **Do not** set Private DNS to a hostname like `dns.NOVA_DOMAIN`: that pins the phone to one server everywhere, needing 853 open to the internet, and means no DNS at all whenever nova/AdGuard is down. **Don't port-forward 853** on the router.

- **Cert:** the `certs-dumper` sidecar (`ldez/traefik-certs-dumper`, `file --version v3 --domain-subdir --clean=false --watch`) reads Traefik's `acme.json` read-only from the `traefik_acme` volume and writes PEM files to the `adguard_certs` volume as `<NOVA_DOMAIN>/certificate.crt` + `privatekey.key` (the cert covers `NOVA_DOMAIN` + `*.NOVA_DOMAIN`). One cert to maintain — Traefik's DNS-01 renewals flow through automatically. AdGuard mounts the volume read-only at `/opt/adguardhome/certs`. `--clean=false` matters: the default empties the folder before each dump, and if AdGuard loads during that gap it finds no cert, disables encryption and *saves* `enabled: false` to its config (`aghtls/defaultmanager.go`).
- **AdGuard config** lives in `AdGuardHome.yaml` (in the `adguard_conf` volume, not this repo). `tls:` block: `enabled: true`, `server_name: dns.<NOVA_DOMAIN>`, **`port_https: 0`** (host networking — the default 443 would take Traefik's port and break every site), `port_dns_over_tls: 853`, `certificate_path: /opt/adguardhome/certs/<NOVA_DOMAIN>/certificate.crt`, `private_key_path: /opt/adguardhome/certs/<NOVA_DOMAIN>/privatekey.key`. `port_dns_over_quic: 853` (UDP) can stay. `force_https` stays `false` (web UI is behind Traefik).
- **Renewal:** nothing to do. Traefik renews, `certs-dumper` rewrites the files, and AdGuard (v0.107.72+, issue #3962) notices the change and reloads them itself — no restart, no host timer.
- **Client IPs preserved:** DoT clients connect straight to AdGuard on 853 (not through Traefik), so per-client query logs still show each device's real LAN IP.
- **Setup (host, once):**
  1. `docker volume create adguard_certs && ./nova.sh up dns` — starts `certs-dumper`; confirm `sudo ls /var/lib/docker/volumes/adguard_certs/_data/*/` shows `certificate.crt privatekey.key`.
  2. `docker stop adguard`, edit `/var/lib/docker/volumes/adguard_conf/_data/AdGuardHome.yaml`'s `tls:` block as above (set `port_https: 0` **before/with** `enabled: true`), then `./nova.sh up dns`.
  3. Verify from the LAN: `openssl s_client -connect <nova LAN IP>:853 -servername dns.<NOVA_DOMAIN> </dev/null 2>/dev/null | grep -E 'subject|Verify return'` and `curl -sI https://home.<NOVA_DOMAIN>` (Traefik still owns 443). On the phone, leave Private DNS on Automatic; AdGuard's query log should show its queries with protocol **DoT**.
- **Router secondary DNS:** must be `192.168.0.1` (the router's own resolver), **not** a public resolver — every major public one (Cloudflare, Google, Quad9) speaks DoT and would win for Android as above. Non-Android devices can still occasionally use the secondary and get the WAN IP for `*.NOVA_DOMAIN`; the only fix for that is no secondary at all, at the cost of LAN-wide DNS going down whenever nova does.

**Blocklist:** just **OISD Big** (`https://big.oisd.nl`, also in AdGuard's built-in Filters → DNS blocklists picker). Chosen specifically because it prioritizes zero false positives over maximum coverage — maintainers actively remove entries that break real sites/apps — unlike HaGeZi's more aggressive Pro++/Ultimate tiers, which trade that safety for more tracker coverage. Deliberately not stacking OISD with StevenBlack's hosts list or similar; they overlap heavily and add maintenance overhead without real coverage gain. If something ever does break (a streaming app, a TV's casting feature), AdGuard's Query Log shows exactly which domain got blocked — allowlist it there rather than pre-guessing breakage with a more conservative list upfront.

---

## authelia stack (`authelia/compose.yaml`)

**Purpose:** Central authentication portal; provides forward-auth middleware for all protected services via Traefik

| Service | Image | Port(s) | URL | Notes |
|---------|-------|---------|-----|-------|
| authelia | authelia/authelia:4 | 9091 | auth.NOVA_DOMAIN | Authentication portal + forwardAuth API |
| redis | redis:7-alpine | — | — | Session storage; internal network only |

**External volumes:** `authelia_data` (SQLite DB at `/config/data/db.sqlite3`), `authelia_redis` (Redis persistence)

**Config files (bind-mounted):** sit alongside `compose.yaml` inside the `authelia/` dir
- `./configuration.yml` (i.e. `authelia/configuration.yml`) — Main config (read-only); uses Go template syntax via `X_AUTHELIA_CONFIG_FILTERS=template`
- `./users_database.yml` (i.e. `authelia/users_database.yml`) — User accounts (writable — Authelia updates on password change)

**Middleware reference:** `authelia@file` — defined in `traefik/dynamic.yaml`; add to any router with: `traefik.http.routers.<name>.middlewares: "authelia@file"`

**Path bypasses (`access_control.rules` in `configuration.yml`):** `bazarr` `^/api` — key-authenticated API reachable by scripts; UI stays behind 2FA. Add other `*arr` APIs the same way if needed.

**Services excluded from Authelia protection:**
- `plex` — native Plex app uses token auth; redirect breaks all clients
- `homeassistant` — webhooks, integrations, mobile app use Bearer tokens; routed via dynamic.yaml (host network mode)
- `immich` — mobile app uses API key headers; redirect breaks sync
- `overseerr` — "Sign in with Plex" OAuth flow + mobile app
- `ma` (Music Assistant) — deep HA integration (add `middlewares: [authelia]` in dynamic.yaml to enable)
- `root-redirect` — redirect rule, not a service; wrapping causes redirect loop

**Required env:** `AUTHELIA_JWT_SECRET`, `AUTHELIA_SESSION_SECRET`, `AUTHELIA_STORAGE_ENCRYPTION_KEY`

**Networks:** `authelia_internal` (authelia ↔ redis only), `traefik_default` (traefik ↔ authelia)

**Setup:**
```bash
# Generate secrets
openssl rand -hex 64  # run 3x for JWT_SECRET, SESSION_SECRET, STORAGE_ENCRYPTION_KEY

# Generate password hash (replace placeholder in authelia/users_database.yml — alongside compose.yaml)
docker run --rm authelia/authelia:4 authelia crypto hash generate argon2 --password 'YourPassword'

# Create volumes
docker volume create authelia_data && docker volume create authelia_redis

# Start
./nova.sh up authelia
```

**Disabling native auth in *arr apps (recommended once Authelia is running):**
- Radarr/Sonarr/Prowlarr/Bazarr: Settings → General → Authentication → **External**
- Tautulli: Settings → Web Interface → **Disable login**

---

## media stack (`media/compose.yaml`)

**Purpose:** Media server and content acquisition pipeline

| Service | Image | Port(s) | URL | Notes |
|---------|-------|---------|-----|-------|
| plex | ghcr.io/linuxserver/plex | 32400 | plex.NOVA_DOMAIN | Media server; NVIDIA GPU passthrough |
| radarr | ghcr.io/linuxserver/radarr | 7878 | radarr.NOVA_DOMAIN | Movie management; on `media` network |
| sonarr | ghcr.io/linuxserver/sonarr | 8989 | sonarr.NOVA_DOMAIN | TV show management; on `media` network |
| bazarr | lscr.io/linuxserver/bazarr | 6767 | bazarr.NOVA_DOMAIN | Subtitle management |
| prowlarr | lscr.io/linuxserver/prowlarr | 9696 | prowlarr.NOVA_DOMAIN | Indexer aggregator; on `media` network |
| tautulli | ghcr.io/tautulli/tautulli | 8181 | tautulli.NOVA_DOMAIN | Plex stats/monitoring |
| seerr | ghcr.io/seerr-team/seerr | 5055 | seerr.NOVA_DOMAIN | Media request management |
| homescreen-hero | trentferguson/homescreen-hero | 8000 | homescreen-hero.NOVA_DOMAIN | Plex dashboard: collection rotation, Tautulli/Seerr widgets, watch history tools. **On-demand via Sablier** (group `tools`, 60m idle); no Authelia because the app has its own JWT login — probe-wake risk mitigated by `ignoreUserAgent`. Revert if kiosk/bot traffic keeps it warm. |
| kometa | kometateam/kometa | — | — | Plex collection manager; runs daily at 05:00 via trigger-wrapper.sh; config in `../kometa/` (root-level dir, mounted from media stack); no web UI |
| kometa-quickstart | kometateam/quickstart:develop | 7171 | kometa-quickstart.NOVA_DOMAIN | Web UI config wizard for Kometa; shares `../kometa/` bind-mount to write config.yml |
| internal-webhook | local build (`../internal-webhook/`) | 9000 (internal only) | — | Internal webhook server for container-to-container triggers; only reachable from `internal_webhook` internal Docker network; currently handles `/kometa/trigger` |
| gluetun | qmcgaw/gluetun | 8090 | qbittorrent.NOVA_DOMAIN | Mullvad WireGuard VPN gateway; Traefik routes qBittorrent through it |
| qbittorrent | lscr.io/linuxserver/qbittorrent | (via gluetun) 8090 | qbittorrent.NOVA_DOMAIN | Torrent client; `network_mode: service:gluetun`; WebUI on 8090 (WEBUI_PORT=8090) |
| metube | ghcr.io/alexta69/metube | 8081 (no host port) | metube.NOVA_DOMAIN | yt-dlp web UI behind Authelia, for films free on YouTube. Saves to `/srv/downloads/metube`, which Radarr sees as `/metube` for Manual Import. YouTube "Free with ads" titles are DRM-locked and won't download |
| decluttarr | ghcr.io/manimatter/decluttarr | — | — | Auto-cleans stalled / failed / slow downloads from *arr queues; config in `../decluttarr/config.yaml` (root-level dir); no UI |
| recyclarr | ghcr.io/recyclarr/recyclarr | — | — | Syncs TRaSH Guides quality profiles + custom formats to Sonarr & Radarr; config in `../recyclarr/recyclarr.yml`; cron via `CRON_SCHEDULE` (default 04:00 daily); no UI |

**Key:** qbittorrent runs inside gluetun's network namespace (`network_mode: service:gluetun`). Traefik labels are on gluetun, not the sidecar.

### Storage topology

Four physical disks, four separate filesystems:

| Host mount | Disk (stable ID) | Medium | Size | Holds |
|---|---|---|---|---|
| `/` | `ubuntu--vg-ubuntu--lv` on the SSD (SanDisk Ultra II 480GB, `wwn-0x5001b44f2a9cf9fc`) | SSD 480G | 200 GiB | all Docker named volumes (arr SQLite, Immich, Postgres) |
| `/srv/downloads` | `ubuntu--vg-downloads--lv` on the same SSD | SSD 480G | ~245 GiB | qBittorrent `/downloads`; MeTube (`metube/` subdir) |
| `/data1` | WD2003FZEX, `wwn-0x50014ee6064fe1a7`, UUID `791f264b-…` | HDD | 1.8T | `/plex_tv_1`, `/plex_movies_1`, plex config |
| `/data2` | WD10EZEX, `wwn-0x50014ee2101ae7a2`, UUID `95b71e16-…` | HDD | 931G | `/plex_tv_2`, `/plex_movies_2` |
| `/data3` | WD101EFBX, `wwn-0x5000cca0b0dfa69c`, UUID `1d2d4241-…` | HDD | 9.1T | `/plex_tv_3`, `/plex_movies_3` |

**Never identify disks by `sdX`.** Kernel names reshuffled after the Oct 2026 motherboard swap (as of Dec 2026: SSD=sdb, data1=sda, data2=sdd, data3=sdc) and can change again. Mount by UUID; pass drives to containers by `/dev/disk/by-id/wwn-…`.

**Media paths:** `/data1`, `/data2`, `/data3` — mounted directly (not volumes) for media libraries

**Download paths in arr services:** torrents at `/downloads`, bind-mounted from
`/srv/downloads/qbittorrent` on a dedicated LVM volume. It is deliberately *not* a Docker
named volume: on 2026-09-04 a 30-episode season grab preallocated ~88 GB into the old
`qbittorrent_data` volume, filled the root LV to 0 bytes, and Sonarr's SQLite started
returning `disk I/O error`. Splitting downloads onto their own filesystem means a runaway
download can only break downloads.

**No hardlinks, ever.** `/downloads` and all six library roots are on four different
filesystems, so Sonarr/Radarr imports are always copy+delete, never atomic moves or
hardlinks. Because the library itself is spread across three disks, no single download
location could hardlink into all root folders — this is a deliberate trade-off, not an
oversight. Budget for the transient second copy during import.

**Disk guard:** `host-scripts/disk-space-guard.sh` (systemd timer, every 15 min) watches all
five mounts, warns via ntfy at 85% and pauses qBittorrent at 92%. Install with
`sudo ./host-scripts/install-disk-space-guard.sh`.

**GPU access gets silently revoked (cgroup v2 + systemd):** Plex's NVENC transcoding can run
fine for days, then fail mid-session with `CUDA_ERROR_NOT_PERMITTED` / `CUDA_ERROR_NO_DEVICE`
(no Xid logged — the GPU itself is fine). Root cause: on cgroup v2 with the systemd cgroup
driver, nvidia-container-cli grants GPU access via a dynamic cgroup device rule added outside
systemd's own bookkeeping; any unrelated udev event can make systemd-udevd reapply its device
cgroup eBPF program host-wide and silently wipe that rule for already-running containers.
`nvidia-persistenced` being enabled does **not** fix this — confirmed it was already running
continuously and the failure still occurred. The Dec 1 2026 attempt
(`host-scripts/fix-nvidia-cgroup-revocation.sh`, `no-cgroups = true`) also did **not** hold:
the failure came back on Dec 10, hitting both plex and `immich_pet_tagger`. Current fix: both
services list `/dev/nvidiactl`, `/dev/nvidia0` and `/dev/nvidia-uvm` under `devices:` as well as
the `deploy` GPU reservation. Docker then records them in the container's systemd scope,
so they survive the udev reapply (NVIDIA's documented workaround). Immediate recovery is still a
**recreate**, not a restart: `./nova.sh recreate media plex`. Triage: grep `/mnt/plex-logs` for
`cuInit` (a plain `ERROR` grep can miss it).

**External volumes:** `bazarr_config`, `gluetun_data`, `homescreen_hero_data`, `overseerr_config` (aliased as `seerr_config`), `prowlarr_config`, `qbittorrent_config`, `radarr_config`, `sonarr_config`, `tautulli_config`

**Required env:** `PUID`, `PGID`, `TZ`, `PLEX_CLAIM_TOKEN`, `PLEX_TOKEN`, `MULLVAD_WIREGUARD_PRIVATE_KEY`, `MULLVAD_WIREGUARD_ADDRESSES`, `QBITTORRENT_USER`, `QBITTORRENT_PASS`, `RADARR_API_KEY`, `SONARR_API_KEY`, `RADARR_ROOT_FOLDER`, `RADARR_QUALITY_PROFILE`, `TAUTULLI_API_KEY`, `SEERR_API_KEY`, `HSH_AUTH_PASSWORD`, `HSH_AUTH_SECRET_KEY`

---

## immich stack (`immich/compose.yaml`)

**Purpose:** Photo/video management with ML-based organization

| Service | Image | Notes |
|---------|-------|-------|
| immich-server | ghcr.io/immich-app/immich-server | Main app |
| immich-machine-learning | ghcr.io/immich-app/immich-machine-learning | ML inference |
| immich-postgres | tensorchord/pgvecto-rs | PostgreSQL with vector extension |
| immich-redis | redis | Cache |
| immich-power-tools | ghcr.io/immich-power-tools/immich-power-tools | Library organizer UI — face merge, album suggestions, analytics; at `immich-power-tools.NOVA_DOMAIN`. **On-demand via Sablier** (group `tools`, 60m idle). Now gated by Authelia (previously exposed) — Sablier needs an auth layer in front so probes don't wake it. |
| immich-pet-tagger | ghcr.io/tedornitier/immich-pet-tagger:cuda-legacy | Tags pets as people in Immich (YOLO + CLIP, hourly poll of new photos); UI at `immich-pet-tagger.NOVA_DOMAIN`, gated by Authelia. **Always-on** (no Sablier — the poller must run). NVIDIA GPU (GTX 970) via the `cuda-legacy` tag (Maxwell support); CPU limited to 2 cores so backfills don't starve Plex. Models (~360 MB) download to its data volume on first scan. |

**External volumes:** `immich_power_tools_data`, `immich_pet_tagger_data`

**Required env:** `IMMICH_DB_PASSWORD`, `UPLOAD_LOCATION`, `DB_DATA_LOCATION`, `DB_USERNAME`, `DB_DATABASE_NAME`, `IMMICH_POWER_TOOLS_API_KEY`, `IMMICH_PET_TAGGER_API_KEY`

---

## home stack (`home/compose.yaml`)

**Purpose:** Home automation and smart devices

| Service | Notes |
|---------|-------|
| homeassistant | Core home automation platform; host network mode → routed via traefik/dynamic.yaml at `ha.NOVA_DOMAIN:8123` |
| zwave-js-ui | Z-Wave device management |
| music-assistant | Music streaming; host network mode → routed via traefik/dynamic.yaml at `ma.NOVA_DOMAIN:8095` |
| matter-server | Matter protocol server; host network mode; WebSocket on port 5580; HA connects via `ws://[host_ip]:5580/ws` |

**External volumes:** `matter_server_data`

**Required env:** `ZWAVE_SESSION_SECRET`

---

## movienight stack (`movienight/compose.yaml`)

**Purpose:** Movie suggestion web app (custom-built)

| Service | Image/Build | Notes |
|---------|-------------|-------|
| movienight-frontend | ghcr.io/nova-firefly/movienight:latest | React frontend; routes all non-/graphql traffic |
| movienight-backend | ghcr.io/nova-firefly/movienight-backend:latest | GraphQL API on port 4000; built by CI in movienight repo |
| movienight-db | postgres:15-alpine | Internal network only |

**Networks:** `movienight_internal` (internal: true) isolates DB from Traefik; `internal_webhook` (external, internal: true) connects backend to `internal-webhook` in media stack

**Routing:** Traefik routes `/graphql` to backend, everything else to frontend — both on `movienight.NOVA_DOMAIN`

**Image:** Both images are built by CI in [`nova-firefly/movienight`](https://github.com/nova-firefly/movienight) on push to `master` and published to GHCR. Deploy runs on `runner-movienight` (self-hosted, see `context/patterns.md § CI Deploy via Self-Hosted Runner`) and does `docker compose pull && up -d` against `movienight/compose.yaml`, gated on all three services reporting `running`. `deploy-test.yml` uses the same runner via the shared `movienight-test` label to deploy PR branches to `movienight-test`. WUD watches the digest of `:latest` and notifies on Discord (redundant with the runner deploy but kept as a drift alarm); redeploy manually with `./nova.sh update movienight`.

**Required env:** `MOVIENIGHT_DB_PASSWORD`

---

## dev stack (`dev/compose.yaml`)

**Purpose:** Development environment

| Service | Image/Build | Notes |
|---------|-------------|-------|
| claude-dev | local build (`../claude-dev`) | One `claude remote-control` server per git repo under `/repos`; gh CLI, Docker CLI. **No ports, no Traefik** — outbound-only |

**claude-dev** replaced vibe-kanban (removed 2026-09-10, along with vibe-kanban-tools and
its CI runner). `/repos` still lives on the `vibe-kanban-repos` volume — the name is
historical, and the out-of-repo `kandev` project mounts it too, so it must not be removed.

Reach it from the Claude mobile app or claude.ai/code. There is no web UI on the host and no
listener: `claude remote-control` speaks outbound HTTPS to api.anthropic.com only.

**One server per repo.** At startup the entrypoint scans `/repos/*/` and starts a supervised
`claude remote-control` server in each git checkout, so the session list shows one online entry
per repo (`nova-config`, `movienight`, ...) rather than a single generic one. Clone a repo into
`/repos` and restart the container to get a server for it — no config change. Set
`CLAUDE_DEV_REPOS` (space-separated names) to narrow the set. With no git repos found it falls
back to a single `--spawn same-dir` server at `/repos`.

The per-repo split is not cosmetic. A server's working directory decides where its sessions
live, and `--spawn worktree` **requires that directory to be a git repository** — `/repos` is
just a folder of checkouts, so a single server rooted there could only run `--spawn same-dir`,
where concurrent sessions edit one working tree and conflict.

**Sessions are on demand.** Each server pre-creates one session that stays in the repo root
(`--create-session-in-dir`, on by default), and every *additional* session spawned from the app
gets its own git worktree at `<repo>/.claude/worktrees/<name>/` on a `worktree-<name>` branch.
Those branch from the **remote's default branch**, not your local work — set
`worktree.baseRef: "head"` in settings to change that. `.claude/` is gitignored in nova-config;
check the other repos or spawned worktrees will show up as untracked files.

**Restarts re-adopt worktree sessions.** Root sessions survive a restart on their own — their ID
is derived from the directory, so each server re-creates the identical one and it looks like a
resume. Sessions spawned into worktrees do not: nothing serves them and they drop off
claude.ai, even though worktree, branch and transcript are all still on disk. After starting the
per-repo servers the entrypoint therefore scans `<repo>/.claude/worktrees/bridge-cse_*` and
re-attaches each one with `--session-id` — the spawner encodes the claude.ai session ID in that
directory name, so no extra state is needed. `--continue` cannot do this: its "last session"
record is keyed to the directory the *server* ran in, so from inside a worktree it resolves to
the root session and is refused as already served. Adoption is one-shot (`--session-id` exits
when the session ends) and only applies within the CLI's ~4h window, so a container down longer
than that leaves those sessions to be reopened from the app.

**A root session that dies is rebuilt.** `--create-session-in-dir` runs once, when the server
starts. End that session from the app or let it crash and nothing recreates it: the server stays
up, keeps serving worktree sessions, and the repo is left with nothing to type into — the symptom
is a repo showing one fewer session than its siblings for no visible reason. `supervise()` is
blind to it because it only watches for the *server* exiting. `claude-dev/root-session-watchdog.sh`
polls each repo's `bridge-pointer.json` for its root session id, checks whether a runner process
still carries that id, and after two consecutive misses restarts that repo's server so step 8
recreates the session. Re-adopting the dead session by `--session-id` would be wrong here — it
resurrects the ended conversation, where the point of the root session is that it is empty.
Restarting a server drops every session it holds, so the watchdog waits until the server is
serving none: a root session lost while you are working in a worktree is repaired once that work
ends, never at its expense. A `CLAUDE_DEV_WATCHDOG_COOLDOWN` (default 600s) floor between
restarts keeps a root session that dies on every boot from becoming a restart loop. Disable with
`CLAUDE_DEV_ROOT_SESSION_WATCHDOG=false`.

**Stale worktree locks are cleared at boot.** Capacity is 32 per server — nova passes no
`--capacity`, and 32 is the CLI default for `--spawn worktree`. A repo showing **"1 of 1 sessions"**
in the app instead of "N of 32" is not a capacity setting: it means
`projects.<repo>.activeWorktreeSession` is set in `claude.json`. A session that enters a worktree
writes that record and clears it on exit; if the container stops first the record is orphaned, and
because it lives in the `claude-dev-claude` volume rather than in the process, it survives every
restart and permanently pins that repo's server to the recorded worktree — no new sessions can be
spawned, and nothing in the logs says why. Step 5 of the entrypoint therefore strips
`activeWorktreeSession` from every project on the same pass that seeds workspace trust; nothing is
live that early in boot, so any record found is stale by definition. Cleared locks are logged as
`[entrypoint] Cleared stale worktree lock: <repo> (<worktree>)`. Note the status line in
`docker logs claude-dev` reads `Capacity: <in-use>/<max>`, so an idle healthy server sits at `1/32`
— the pre-created root session — not `0/32`.

**Auth is a one-time interactive OAuth login.** API keys and `claude setup-token` tokens are
not supported by remote-control. On first boot `docker logs claude-dev` prints the login
command; it is asked once, then never again while the `claude-dev-claude` volume survives.
To log in again later:

```bash
docker exec -it claude-dev claude    # then /login
```

`shell.${NOVA_DOMAIN}` gets you a host shell from a phone if you are not at the machine.

**Supervision:** in server mode Claude Code exits after ~10 min of network outage, so each
server runs under its own relaunch loop and SIGTERM is forwarded down to every one of them on
`docker stop`. `--continue` is deliberately absent: the docs state it "can't be combined with
`--session-id`, `--spawn`, `--capacity`, or `--create-session-in-dir`", and this uses `--spawn`.

The healthcheck (`claude-dev/healthcheck.sh`) compares live server count against the number the
entrypoint recorded at startup in `/run/claude-dev-expected`, so one repo's server dying
permanently marks the container unhealthy — a bare "is anything alive" check would not.

**Volume access:** one read-only bind of
`/var/lib/docker/volumes`, so paths carry a `_data` segment
(`/mnt/volumes/radarr_config/_data/logs/...`). See `context/docker-access.md`.

**Rebuild:** `./nova.sh recreate dev claude-dev` — `up` and `update` do not rebuild `build:`
services.

**Required env:** `GH_TOKEN` (claude-dev's `CLAUDE_DEV_*` vars are all optional and default sensibly)

---

## tools stack (`tools/compose.yaml`)

| Service | Image | Port | URL | Notes |
|---------|-------|------|-----|-------|
| actual | actualbudget/actual-server | 5006 | actual.NOVA_DOMAIN | Personal budgeting. **Always-on** (Sablier removed) — the `actual-mcp` connector reaches it directly at `http://actual:5006`, which bypasses Sablier, so it must stay up. Behind Authelia on the browser route. |
| actual-mcp | sstefanov/actual-mcp:v1.12.0 | 3000 (no host port) | actual-mcp.NOVA_DOMAIN | Actual Budget MCP (SSE) — remote Claude connector. **Public, no Authelia** (Claude calls from Anthropic's cloud); bearer-token auth (`--enable-bearer`) + `actual-mcp-sse@file` rate limit. Reaches `actual` over `traefik_default`; downloads a local budget copy to `/data`. Runbook + security posture: `context/actual-mcp.md`. |
| stirling-pdf | stirlingtools/stirling-pdf | 8080 | stirling-pdf.NOVA_DOMAIN | PDF manipulation tool. **On-demand via Sablier** (group `tools`, 60m idle); JVM cold start — `start_period` bumped to 60s so wake doesn't briefly flip to unhealthy. |
| vikunja | vikunja/vikunja | 3456 | vikunja.NOVA_DOMAIN | Task management. **On-demand via Sablier** (group `tools`, 60m idle). Assumes browser-only usage; if CalDAV subscribers or the mobile app poll the host, they'll keep it warm — revert this service and remove sablier labels. |
| uptime-kuma | louislam/uptime-kuma | 3002→3001 | status.NOVA_DOMAIN | Service uptime monitoring and alerting |
| ntfy | binwiederhier/ntfy | 80 | ntfy.NOVA_DOMAIN | Push notification server; no Authelia — must be reachable by webhooks. Also used by nova.sh to notify on up/down/update/recreate/restart (topic: `$NTFY_TOPIC`) |
| snapotter | ghcr.io/snapotter-hq/snapotter | 1349 | snapotter.NOVA_DOMAIN | Self-hosted image manipulation (50+ tools, local AI). Behind Authelia; internal auth also on with default `admin`/`admin` (change on first login). `/tmp/workspace` is a compose-managed volume — auto-cleaned by the app. **On-demand via Sablier** (group `tools`, 60m idle; see patterns.md). Cold-start ~60s. |
| shell | local build (`../shell/`) | 7681 | shell.NOVA_DOMAIN | Browser SSH terminal to host. ttyd (alpine) + openssh-client; reaches host sshd via `host.docker.internal:22` (docker bridge gateway). No SSH creds in the image — user types host secret in browser. |

**External volumes:** `stirling_config`, `uptime_kuma_data`, `vikunja_db`, `vikunja_files`, `ntfy_data`, `snapotter_data`

**Compose-managed volumes:** `actual_data` (named `tools_actual_data` by Docker Compose), `actual_mcp_data` (disposable local budget copy for `actual-mcp`; re-downloads on start), `snapotter_workspace` (ephemeral processing dir; safe to wipe)

**Shell auth model (defense in depth):**
1. Traefik TLS at the edge.
2. **Authelia 2FA** (default policy is `two_factor`, inherited automatically by `shell.NOVA_DOMAIN`).
3. **Host sshd** validates with whatever sshd is configured for (password, key, or key + PAM-TOTP).

Image is built locally from `../shell/Dockerfile` (just `tsl0922/ttyd:alpine` + `openssh-client`). Reason: the upstream `wettyoss/wetty` image hasn't been rebuilt since 2022; `tsl0922/ttyd` is rebuilt every few weeks.

Container hardening: `cap_drop: ALL`, `no-new-privileges`, `read_only: true` with `/tmp` tmpfs (ssh's `UserKnownHostsFile` is pointed at `/tmp/known_hosts`).

Recommended host hardening once `shell` is up (see `.env.example` Shell section for commands):
- Bind sshd to `127.0.0.1` + `172.17.0.1` only so it's unreachable from LAN / WAN.
- Add `pam_google_authenticator` to `$SHELL_SSH_USER` for a TOTP factor at the sshd layer.

**Required env (for shell):** `SHELL_SSH_USER` (stack refuses to start without it).

---

## backup stack (`backup/compose.yaml`)

| Service | Notes |
|---------|-------|
| backrest | Restic-based backup manager (Restic-based; supports S3, B2, SFTP, and more) |

**External volumes:** `backrest_backrest_cache`, `backrest_backrest_config`, `backrest_backrest_data`

---

## gaming stack (`gaming/compose.yaml`)

| Service | Image | Port(s) | URL | Notes |
|---------|-------|---------|-----|-------|
| minecraft | itzg/minecraft-server:java25 | 25565/tcp (Java), 19132/udp (Bedrock) | — | Paper 26.3 + Geyser/Floodgate (Bedrock crossplay) + ViaVersion, CoreProtect (rollback), PlaytimeLimiter (daily limits), EasyChatFilter (PG13 chat); whitelist enforced; data in `minecraft_paper_data` volume |
| minecraft-extensions | curlimages/curl:latest | — | — | One-shot (`restart: "no"`, exits 0): downloads the MCXboxBroadcast Geyser extension into `plugins/Geyser-Spigot/extensions/` before `minecraft` starts. A failed download doesn't block the server. Re-run by `nova.sh heal`; the jar is swapped atomically. |

**External volumes:** `minecraft_paper_data`. The old vanilla world (opened on 26.4, so it can't be loaded on 26.3) stays in `minecraft_data`, which is no longer mounted.

**Env:** `MINECRAFT_WHITELIST`, `MINECRAFT_OPS` (comma-separated Java usernames). Bedrock players get a `.` prefix and are whitelisted from the console: `docker attach minecraft` → `fwhitelist add <gamertag>` (detach with Ctrl-P Ctrl-Q).

**Idle mode:** `PAUSE_WHEN_EMPTY_SECONDS=60` stops world ticking when empty (resumes instantly on join, all editions); heap is `INIT_MEMORY=1G`/`MAX_MEMORY=3G` with `-XX:G1PeriodicGCInterval=300000` so idle heap is returned to the host. Full stop + wake-on-connect (lazymc/mc-router) was rejected: Java-only, and it would take the console Friends-tab entry offline.

**Version pin:** `VERSION=26.3` because Paper 26.4 is experimental and Geyser/Floodgate don't start on it yet. Bump only after both support the new version, since a world can't be downgraded once it's been opened on a newer version.

**Consoles (Switch / Switch 2 / Xbox / PS):** MCXboxBroadcast signs a **spare** Microsoft account into Xbox Live and lists the server in its Friends tab. On first start, `docker logs minecraft` shows a microsoft.com/link device code; sign in with the spare account. The auth cache lives in `plugins/Geyser-Spigot/extensions/mcxboxbroadcast/`. Players add the spare account as a friend once, then join from the Friends tab. Console players also need Nintendo Switch Online (Switch) and "Join multiplayer games" + "Cross-network play" allowed on their Microsoft account.

**Remote play:** players outside the LAN need router forwards for TCP 25565 and UDP 19132. MCXboxBroadcast advertises the public IP, so console players on the LAN also rely on the UDP 19132 forward (NAT loopback).

**Updates:** WUD watches the image digest and sends Discord notifications; redeploy with `./nova.sh update gaming`. Geyser/Floodgate download their latest builds on each container start.

**First-run setup:**
```bash
docker volume create minecraft_paper_data
./nova.sh up gaming
```

---

## strava-hevy stack (`strava-hevy/compose.yaml`)

**Purpose:** Always-on Strava → Hevy workout import service. Polls Strava on a schedule and pushes matching activities into Hevy. Companion to the desktop `underthebar` app — same import logic, different deployment.

| Service | Image/Build | Port | URL | Notes |
|---------|-------------|------|-----|-------|
| strava-hevy | ghcr.io/kjsb25/underthebar-server:latest | 8000 | strava-hevy.NOVA_DOMAIN | FastAPI; SQLite state at `/data/state.db`; protected by Authelia |

**Image:** Built by CI in [`kjsb25/underthebar`](https://github.com/kjsb25/underthebar) (`.github/workflows/build-server.yml`) on every push to `main` that touches `server/**`. Tags: `:latest` and `:sha-<short>`. WUD watches the digest and notifies on Discord; redeploy with `./nova.sh update strava-hevy`.

**External volumes:** `strava_hevy_data` (SQLite + persistent state — rotating Hevy refresh tokens, imported activity IDs, event log)

**Required env:** none — all secrets are entered through the web UI on first run and persisted in the volume. Optional: `STRAVA_HEVY_LOG_LEVEL`.

**Auth model:** Authelia (forwardAuth via `authelia@file`). The Strava OAuth callback is browser-initiated and carries the Authelia session cookie (domain set to `NOVA_DOMAIN`), so the callback passes through cleanly.

**Security hardening:** runs as non-root (uid 1000), read-only rootfs, `cap_drop: ALL`, `no-new-privileges`, `/tmp` tmpfs. Only `/data` is writable.

**Bootstrap (one-time, after `nova.sh up strava-hevy`):**
1. Create a Strava API app at <https://www.strava.com/settings/api>; set **Authorization Callback Domain** to `strava-hevy.${NOVA_DOMAIN}`.
2. Visit `https://strava-hevy.${NOVA_DOMAIN}/`, authenticate via Authelia.
3. Settings → paste Strava Client ID/Secret.
4. Auth → Authorize Strava (completes OAuth, refresh token stored).
5. Auth → Hevy → paste `access_token` + `refresh_token` from your desktop's `~/.underthebar/session.json`.
6. Settings → enable polling, set interval (default 10 min).

**Recovery:** if Strava or Hevy refresh tokens are revoked, re-do the matching auth step. To wipe state, remove the `strava_hevy_data` volume; already-imported Hevy workouts are not duplicated because Hevy 409s and the service then PUTs to the same deterministic workout ID.

---

## todoassist stack (`todoassist/compose.yaml`)

**Purpose:** Todoist automation add-ons for a single user / single Todoist account. Runs a small set of modules on a schedule against the Todoist Sync API. v1 ships with one module — **Recurring task hygiene** — which detects recurring tasks that are overdue by more than a configurable grace threshold and either reschedules them to today or reports them to the activity log.

| Service | Image/Build | Port | URL | Notes |
|---------|-------------|------|-----|-------|
| todoassist | ghcr.io/nova-firefly/todoassist:latest | 8000 | todoassist.NOVA_DOMAIN | FastAPI; SQLite state at `/data/state.db`; protected by Authelia |

**Image:** Built by CI in [`nova-firefly/todoassist`](https://github.com/nova-firefly/todoassist) (`.github/workflows/build.yml`) on every push to `main`. Tags: `:latest` and `:sha-<short>`. WUD watches the digest and notifies on Discord; redeploy with `./nova.sh update todoassist`.

**External volumes:** `todoassist_data` (SQLite + persistent state — encrypted Todoist token, module config, activity log)

**Required env:** `TODOASSIST_ENCRYPTION_KEY` (Fernet key used to encrypt the Todoist API token at rest). Optional: `TODOASSIST_LOG_LEVEL`.

**Auth model:** Authelia (forwardAuth via `authelia@file`). No inbound webhooks in v1 — the Recurring task hygiene module runs on an internal scheduler only.

**Security hardening:** runs as non-root, read-only rootfs, `cap_drop: ALL`, `no-new-privileges`, `/tmp` tmpfs. Only `/data` is writable.

**Bootstrap (one-time, after `nova.sh up todoassist`):**
1. Generate `TODOASSIST_ENCRYPTION_KEY` (see `.env.example`) and add to root `.env`.
2. Visit `https://todoassist.${NOVA_DOMAIN}/`, authenticate via Authelia.
3. Settings → paste Todoist API token (from Todoist → Settings → Integrations → Developer → API token) and **Test connection**.
4. Modules → **Recurring task hygiene** → set grace-days threshold, choose action (`reschedule` or `report`), enable **dry-run**, click **Run now**, review the activity log, then flip dry-run off and enable the schedule.

**Recovery:** if the Todoist token is revoked, re-do step 3. Losing `TODOASSIST_ENCRYPTION_KEY` means the stored token can no longer be decrypted — re-enter it via the UI. To wipe state, remove the `todoassist_data` volume.

## hermes stack (`hermes/compose.yaml`)

**Purpose:** Self-hosted [NousResearch Hermes Agent](https://github.com/NousResearch/hermes-agent) — always-on chat agent (Signal) with memory and cron, on a cheap model. Development work is **handed off to Claude Code** (your Claude subscription) through GitHub, never done by Hermes itself.

```
You ──Signal───▶ Hermes (MiniMax M3 via OpenRouter, US hosts, capped key)
                     │ files issue "@claude …" as kjsb25 (fine-grained PAT, Issues RW)
                     ▼
     GitHub ──▶ .github/workflows/claude.yml (claude-code-action, CLAUDE_CODE_OAUTH_TOKEN)
                     │ GitHub-hosted runner → branch / PR
                     ▼
     Hermes reports status back on request
```

| Service | Image/Build | Port | URL | Notes |
|---------|-------------|------|-----|-------|
| hermes | nousresearch/hermes-agent:stable | 9119 (container only) | hermes.NOVA_DOMAIN | `gateway run` + dashboard (`HERMES_DASHBOARD=1`), both supervised by s6-overlay inside the one container |
| hermes-signal-cli | ghcr.io/asamk/signal-cli:0.14.9 | 8080 (`hermes_signal` network only) | — | signal-cli HTTP daemon (JSON-RPC + SSE) for the bot's own Signal number. Non-root, `cap_drop: ALL`, read-only rootfs (`/tmp` tmpfs is `exec` — libsignal loads its JNI library from there). Pinned semver tag; WUD notifies on new releases |

**Image:** Upstream publishes `nousresearch/hermes-agent` on Docker Hub (`stable` = release-gated); it ships `docker-cli`, python3, git, curl (no `gh`, no `jq`). WUD watches the digest and notifies on Discord; redeploy with `./nova.sh update hermes`.

**Deviation from upstream's `docker-compose.yml`:** Upstream uses `network_mode: host`. Nova drops host mode so the container sits on `traefik_default` (Traefik label routing) and `socket_proxy`. Gateway and dashboard stay in **one** container — upstream only supports a split dashboard container when it shares the gateway's PID namespace.

**Dashboard auth (two layers):** Authelia 2FA at the Traefik edge, then Hermes' built-in username/password gate. Upstream made its gate mandatory on any non-loopback bind after the June 2026 exposed-dashboard campaign (`--insecure` / `HERMES_DASHBOARD_INSECURE` are now no-ops), so the dashboard **fails closed at startup** if `HERMES_DASHBOARD_USERNAME`/`_PASSWORD` are unset. `HERMES_DASHBOARD_PUBLIC_URL` must match the Traefik host or requests are rejected with "Invalid Host header".

**Model + data residency:** MiniMax M3 on OpenRouter, pinned in `hermes/managed/config.yaml` (read-only managed scope — the agent can't switch models or hosts) with `provider_routing.models` to US-hosted providers (DeepInfra, Together, Parasail), `require_parameters: true`, `data_collection: deny` (`only` means no other host is ever tried). MiniMax's own API (not US) is never used. ~$0.28/$1.10 per M tokens. The spend cap is the credit limit on the dedicated `HERMES_OPENROUTER_API_KEY` — no other provider key is wired into the container.

**GitHub + Claude handoff:** Hermes' **built-in `github` skill** works unmodified once `gh` exists and is logged in: `./hermes/gh-setup.sh` installs `gh` (SHA-256 checked) into `/opt/data/.local/bin` (on the image PATH, persisted in `hermes_data`) and writes `/opt/data/home/.config/gh/hosts.yml` (the agent's tool shells run with `HOME=/opt/data/home`). It must be file-based: Hermes always strips `GH_TOKEN`/`GITHUB_TOKEN` from tool subprocesses and refuses to pass them through, and the skill's `.env` curl fallback is buried too deep in its reference for the model to find reliably. `hermes/skills/claude-handoff/SKILL.md` (bind-mounted read-only into `/opt/data/skills/software-development/claude-handoff`; the skill loader ignores managed scope) uses the same `gh` to file an issue whose body starts with `@claude` and track Claude's comments / workflow runs. The bundled `claude-code` and `codex` skills are disabled once with `hermes config set skills.disabled` so Hermes never runs a coding CLI itself. Workflow side: `.github/workflows/claude.yml` — only fires for actor `kjsb25`, runs on **GitHub-hosted** runners (not the nova self-hosted runner), auth via `CLAUDE_CODE_OAUTH_TOKEN` (plan usage, shared with interactive Claude Code). To enable another repo, copy the workflow and its secret there.

**Docker access:** `DOCKER_HOST=tcp://socket-proxy:2375` on the `socket_proxy` network. Read-only verbs only (see `context/docker-access.md`).

**Repo read access:** The `/repos` checkouts (`vibe-kanban-repos` volume, shared with `claude-dev`) at `/repos:ro`. Service config volumes are deliberately **not** mounted — they hold API keys (arr `config.xml`, qbittorrent) and the agent is chat-reachable with internet egress. Use `docker logs` via the proxy instead.

**External volumes:** `hermes_data` (persistent agent state — sessions, memory, skills, `.env`, `config.yaml`, kanban SQLite), `hermes_signal_data` (bot's Signal identity keys + message store — back it up; losing it means re-registering the number) and `vibe-kanban-repos` (`:ro`).

**Required env:** `HERMES_DASHBOARD_USERNAME`, `HERMES_DASHBOARD_PASSWORD`, `HERMES_DASHBOARD_SECRET`, `HERMES_OPENROUTER_API_KEY`, `HERMES_GITHUB_TOKEN`, `HERMES_SIGNAL_ACCOUNT`, `HERMES_SIGNAL_ALLOWED_USERS` (plus shared `NOVA_DOMAIN`, `TZ`, `PUID`, `PGID`). Prefixed so they are dedicated, scoped credentials rather than shared host keys.

**Security:**
- Dashboard stores state on disk in `hermes_data` — never publish port 9119.
- Container hardening: `cap_drop: ALL` + only what s6-overlay's root-run init needs (`CHOWN DAC_OVERRIDE FOWNER SETUID SETGID KILL`), `no-new-privileges`, `pids_limit: 1024`, `mem_limit: 4g`. No read-only rootfs (init rewrites `/etc/passwd` via usermod).
- Signal answers only `HERMES_SIGNAL_ALLOWED_USERS` (groups ignored). The signal-cli daemon has **no auth** — it is reachable only on the stack-private `hermes_signal` network; never add Traefik labels or ports to it.
- The bot uses a **dedicated number**, not yours. Linking signal-cli to your own number ("Note to Self" mode) would give it a copy of every Signal conversation you have.
- `nova-config` is a **public** repo: issues Hermes files are public. The skill forbids secrets in issue text and treats GitHub content from anyone but `kjsb25`/bots as untrusted data.
- Known gap: the socket proxy allows `docker inspect`, which exposes every container's env vars (most of `.env`). Hermes inherits this, as does `claude-dev`.

**First-run setup:**

*A. Accounts (phone/browser)*
1. **OpenRouter** → Keys → Create key `hermes-nova` with a **credit limit** (e.g. $15). Settings → Privacy: disable prompt logging/training. Optionally also set the account-wide allowed providers to DeepInfra, Together, Parasail as a second lock. Don't enable auto top-up.
2. **GitHub** → Settings → Developer settings → Fine-grained tokens → resource owner `nova-firefly`, Repository access **All repositories** → Issues: Read & write; Contents, Pull requests, Actions: Read-only. (It can also read any public repo, including `kjsb25`'s; `kjsb25` private repos would need a separate token.)
3. **A second phone number for the bot** that can receive one SMS or voice call: a Google Voice number (free, US) usually works, or a cheap prepaid SIM. Don't use your own number.

*B. Claude Code Action (any machine with Claude Code logged in to your plan)*
```bash
claude setup-token                       # prints a long-lived OAuth token
gh secret set CLAUDE_CODE_OAUTH_TOKEN -R nova-firefly/nova-config   # paste it
```
Then install the Claude GitHub App on the repo (https://github.com/apps/claude) — the action uses it to comment and push.

*C. Host*
```bash
cd ~/nova-config && git pull
# .env: fill the HERMES_* block (see .env.example)
docker volume create hermes_data
docker volume create hermes_signal_data

# Register the bot's Signal number (one-time). Captcha: open
# https://signalcaptchas.org/registration/generate.html in a browser, solve it,
# then copy the "Open Signal" link (signalcaptcha://...) — long-press it on a phone.
cd hermes
docker compose run --rm --no-deps signal-cli -a +1BOTNUMBER register --captcha 'signalcaptcha://...'
#   (no SMS after ~1 min? re-run register with --voice to get a call instead)
docker compose run --rm --no-deps signal-cli -a +1BOTNUMBER verify 123456
docker compose run --rm --no-deps signal-cli -a +1BOTNUMBER updateProfile --given-name Hermes
cd ..

./nova.sh up hermes
docker logs -f hermes        # wait for the dashboard + gateway to come up

# One-time: disable the bundled self-coding skills (skills.* can't be managed)
docker exec hermes hermes config set skills.disabled '["claude-code","codex"]'

# One-time (and on token rotation): install + log in gh for the agent, so the
# built-in github skill's normal path works. Reads HERMES_GITHUB_TOKEN from .env.
./hermes/gh-setup.sh       # ends with "gh auth status" → Logged in to github.com
docker restart hermes

# Optional check — header should name /etc/hermes/config.yaml and list the pinned keys
docker exec hermes hermes config
```

Model and provider routing need no post-up commands: they come from `hermes/managed/config.yaml`, mounted read-only as Hermes' **managed scope** (`/etc/hermes/config.yaml`). Managed keys win over the user config and env, and Hermes refuses to change them (dashboard, `hermes config set`, or the agent itself). To change one, edit the file and `./nova.sh recreate hermes`.

*D. Smoke test*
1. `https://hermes.${NOVA_DOMAIN}` → Authelia → Hermes login → dashboard loads.
2. In Signal, message the bot's number "hi" → it replies. From any other number → no reply.
3. OpenRouter → Activity: requests show provider DeepInfra/Together/Parasail.
4. DM: "Ask Claude to fix a typo in context/stacks.md" → issue appears starting `@claude`, the **Claude Code** workflow runs, Claude comments with a branch/PR.
5. Approval allowlist (dashboard): add read-only docker verbs (`docker ps*`, `docker logs*`, `docker inspect*`, `docker stats*`) so troubleshooting doesn't prompt every time.

**Cost:** Hermes only spends tokens when messaged or when a cron job fires; idle is free. Expect ~$5–15/month for light daily use; the OpenRouter key limit is the hard ceiling. Claude Code Action runs count against your Claude plan's usage limits.

---

## Shared Infrastructure

### Networks (pre-created externally)
- `traefik_default` — all internet-facing services; created by `nova.sh up` if missing
- `wud_default` — WUD and watched services
- `media` — internal network for *arr suite + gluetun
- `internal_webhook` — `internal: true` network shared between `internal-webhook` (media stack) and authorised caller containers (currently `movienight-backend`); no internet egress; created by `nova.sh up` if missing

### Homepage Dashboard Groups
Services appear on homepage grouped by their `homepage.group` label:
- Infrastructure, Media, Downloads, Tools, Development, Home Automation

### traefik/dynamic.yaml
Routes for host-mode services that Docker provider can't discover, plus global middleware definitions:
- `ha.NOVA_DOMAIN` → `host.docker.internal:8123` (Home Assistant)
- `ma.NOVA_DOMAIN` → `host.docker.internal:8095` (Music Assistant)
- `glances.NOVA_DOMAIN` → `host.docker.internal:61208` (Glances) — protected by `authelia@file`
- `dns.NOVA_DOMAIN` → `host.docker.internal:3001` (AdGuard Home, `adguard-local` service) — protected by `authelia@file`; host-networked for the port-53/embedded-DNS reason in the `dns` stack section above
- `authelia` middleware — forwardAuth to `http://authelia:9091/api/authz/forward-auth`
- Per-service `sablier-<service>` middlewares — one per on-demand container for independent wake/sleep lifecycles: `sablier-stirling-pdf`, `sablier-vikunja`, `sablier-snapotter`, `sablier-immich-power-tools`, `sablier-homescreen-hero`
- `actual-mcp-sse` middleware — rate limit for the public Actual Budget MCP (SSE) route (not behind Authelia; bearer-token auth). See `context/actual-mcp.md`.
- `sablier-movienight-test` middleware — intentional shared group: frontend + backend wake together (the app is unusable without both)

LAN access to `*.NOVA_DOMAIN` (the Quantum Fiber Q1000K router doesn't support NAT loopback) is handled entirely by the `dns` stack's AdGuard Home DNS rewrites, not by anything in this file — see the `dns` stack section above. LAN clients resolve straight to nova's LAN IP and hit the exact same routers, certs, and Authelia as everyone else; there's no separate local-only dashboard or `.nova`-hostname scaffolding. An earlier iteration of this routed LAN access through plain-HTTP `.nova` hostnames with their own dashboard and no Authelia (Authelia's cookie domain made that structurally impossible to protect) — that's been retired in favor of the DNS-rewrite approach, which covers the same need with one dashboard, one set of URLs, and Authelia intact locally too.
