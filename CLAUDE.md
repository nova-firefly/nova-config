# Nova Config - Claude Context

Nova is a self-hosted Docker Compose infrastructure for a personal homelab. All services are organized into independent stacks managed via `nova.sh`.

## Project Layout

```
nova-config/
├── nova.sh                        # Master CLI: up/down/pull/update/logs/ps/config
├── .env / .env.example            # All secrets and shared settings (root only)
├── <stack>/compose.yaml           # One dir per stack — 16 total. compose.yaml is canonical name.
├── <stack>/.env -> ../.env        # Symlink so docker compose finds shared env from each stack dir
├── traefik/dynamic.yaml           # Routes for host-mode services (not Docker-discoverable)
├── homepage/                      # Dashboard config (settings/services/widgets YAML)
├── claude-dev/                    # Dev container running `claude remote-control` 24/7
└── movienight/                    # Stack dir; images pulled from GHCR (built by CI in upstream repo)
```

Stack dirs (each contains `compose.yaml` + `.env` symlink):
`infra`, `dns`, `tailscale`, `authelia`, `media`, `immich`, `home`, `backup`, `gaming`, `dev`, `tools`, `movienight`, `movienight-test`, `strava-hevy`, `mcp`, `location` (last two opt-in)

See `context/stacks.md` for full stack/service inventory and ports.
See `context/patterns.md` for conventions to follow when editing compose files.
See `context/claude-skills.md` for which Claude expert skill to use for each task type.
See `context/docker-access.md` for what Docker commands are allowed from inside the dev container (read-only proxy — no start/stop/exec/pull), how it runs `nova.sh` on the host (the `nova` command, SSH-pinned to `host-scripts/nova-gate.sh`), and how it sees host volumes.
See `context/backups.md` for the Backrest repo/plan layout (what is backed up, excludes, restore test).
See `context/oidc.md` for apps that log in through Authelia with OIDC (Immich) and how to add one.
See `context/restore.md` for restoring: single files, one app, Immich, full rebuild.

## Key Conventions

- **One compose file per stack** — never merge stacks into a single file
- **All services use `restart: unless-stopped`**
- **Traefik routing via labels** on each service; `traefik.enable: "true"` required
- **Homepage labels** expose services to the dashboard (see patterns.md for label format)
- **WUD labels** control auto-update watching per service (see patterns.md)
- **`cap_drop`** list applied to most media/arr services for security hardening
- **External volumes** declared at bottom of each compose file; pre-created before first `up`
- **`traefik_default` network** must exist before any stack comes up — `nova.sh up` creates it automatically
- **Environment variables** always sourced from `.env`; never hardcode secrets

## Common Tasks

### Add a new service to an existing stack
1. Add service block to `<stack>/compose.yaml` following patterns in `context/patterns.md`
2. Add Traefik, Homepage, and WUD labels, plus a `kuma.__health` label if users reach it (see patterns.md "Uptime Kuma Monitors")
3. Declare any new external volumes at bottom of the file
4. Add env vars to `.env.example` with stack annotation
5. Update `context/stacks.md` with the new service

### Add a new stack
1. Create `<stackname>/compose.yaml`
2. Add `<stackname>/.env` as a symlink to `../.env` (force-add: `git add -f`)
3. Add stack name to `ALL_STACKS` in `nova.sh`
4. Update `context/stacks.md`

### Add a host-mode service to Traefik
Edit `traefik/dynamic.yaml` — add router + service pointing to `http://host.docker.internal:<port>`

### Debug or restart a running service
Diagnose with `docker logs` / `docker inspect` (read-only proxy), `/mnt/volumes/<vol>/_data/...`
for app logs and config, and `/mnt/nova-logs/current.log` for the last `nova.sh` runs. Apply the
fix with the `nova` command, which runs `nova.sh` on the host: `nova health`,
`nova restart <stack> [service]`, `nova recreate <stack> [service]`, `nova up <stack>`.
Editing a compose file in this checkout changes nothing until it is merged and pulled on the
host — `/repos/nova-config` is not the live tree. See `context/docker-access.md`.

### Add a service to Homepage dashboard
Add `homepage.*` labels to the service (see patterns.md). Homepage reads Docker labels automatically.

## Environment Variables

Shared across stacks: `TZ`, `PUID`, `PGID`, `NOVA_HOSTNAME`, `NOVA_DOMAIN`

Stack-specific vars documented in `.env.example` and `context/stacks.md`.

The single source of truth is the root `.env`. Each stack dir has a `.env -> ../.env` symlink so that running `docker compose` from inside a stack dir picks up the same vars.

## Stack management interfaces

Two ways to manage stacks:

- **`nova.sh` CLI** — scripted/CI ops, init, reconcile, orphans, batch all-stacks, ntfy notifications.
- **Arcane** at `arcane.${NOVA_DOMAIN}` — container UI: start/stop/restart/recreate, logs. (Dockge was retired Dec 2026: editing compose files on the host bypasses git.)

Every `nova.sh` run (except `logs` and `config`) is teed to `logs/nova-YYYY-MM-DD.log`, with
`logs/current.log` symlinked to today's file and files older than 14 days pruned. The dev
containers read it at `/mnt/nova-logs` — see `context/docker-access.md`.

See `context/orchestration.md` for why we stay on plain Docker Compose vs. Swarm or k3s.

## Claude Skills

Claude expert skills (from Jeffallan/claude-skills) are installed in the `claude-dev`
container at `~/.claude/skills/`. They are pre-baked into the Docker
image and copied to the container's volume on first start via its `entrypoint.sh`.

See `context/claude-skills.md` for a task → skill mapping guide.

Quick reference for common tasks:
- Docker/compose work → `devops-engineer`
- Debugging → `debugging-wizard`
- Security review → `security-reviewer` + `secure-code-guardian`
- PostgreSQL → `postgres-pro`
- Movienight frontend → `react-expert`
- Movienight backend → `graphql-architect`
- Architecture decisions → `architecture-designer`

## Keeping Context Up To Date

When making changes, update the relevant context file:
- New/removed service → update `context/stacks.md`
- New convention or pattern → update `context/patterns.md`
- New skill guidance → update `context/claude-skills.md`
- Structural change → update this file (`CLAUDE.md`)
