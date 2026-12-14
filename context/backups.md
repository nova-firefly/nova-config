# Backups (Backrest)

Backrest (`backup` stack) drives restic. Its config lives in the `backrest_backrest_config`
volume (`config.json`) and is edited in the UI at `backrest.${NOVA_DOMAIN}`. Repo passwords
and remote credentials are entered there and are **never** committed here. This file is the
source of truth for *what* the config should be, so it can be rebuilt on a new server.

## Container paths

| In container | Host | Notes |
|---|---|---|
| `/volumes` | `/var/lib/docker/volumes` | every named volume, `ro` |
| `/nova-config` | `${NOVA_CONFIG_PATH}` | includes the real `.env`, `ro` |
| `/home` | `${NOVA_USER_HOME}` | `ro` |
| `/hd1` `/hd2` `/hd3` | `/data1` `/data2` `/data3` | `ro` |
| `/restore` | `${BACKREST_RESTORE_PATH}` | the only writable mount; restore target |

The UI has no host port: it is reachable only through Traefik + Authelia (Backrest's own
auth is disabled).

## Repo

One remote restic repo, `offsite` (SFTP/S3). Settings:
- **Password:** generate a long one, and store it in the password manager **outside nova**.
  Without it the repo cannot be read, and a copy that only exists on nova is lost with nova.
- **Prune:** monthly, max unused 10%. **Check:** monthly, read 5% of data.
- **Hook:** on error, notify via ntfy (`tools` stack). Uptime-Kuma can watch success too.

## Plans

All plans: retention `keep-daily 7, keep-weekly 4, keep-monthly 12`.

### `server-config` — daily 03:00
Everything needed to rebuild nova on a new server.

Paths:
- `/nova-config` (the `.env` file, Authelia users, Homepage/Kometa/Traefik bind configs)
- `/volumes`
- `/hd1/plex_config/plex_config/_data` (Plex DB + prefs; not a Docker volume)
- `/home/docker` (music-assistant data and other bind dirs)

Excludes (regenerable, or live databases that are inconsistent when copied as files):
The long line is the anonymous-volume pattern (exactly 64 hex characters).
```
/nova-config/logs
/volumes/backrest_backrest_cache
/volumes/arcane-rustic-cache
/volumes/immich_immich-ml-model-cache
/volumes/movienight_db
/volumes/movienight_test_db
/volumes/[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]
/volumes/metadata.db
/volumes/backingFsBlockDev
**/Plex Media Server/Cache
**/Plex Media Server/Media
**/Plex Media Server/Logs
**/Plex Media Server/Crash Reports
**/logs/*.txt
```

Other SQLite DBs in volumes (arr apps, Uptime-Kuma, Actual, HA) are small and mostly idle at
03:00. Files copied from them are usually fine, and the arr apps also keep their own zip
backups inside their volumes.

### `immich` — daily 04:00
Paths: `/hd3/immich_data`
Excludes: `/hd3/immich_data/thumbs`, `/hd3/immich_data/encoded-video`

The Immich DB is **not** copied as files. `/home/immich-app/postgres` is a live Postgres dir.
Immich writes nightly `pg_dump`s to `immich_data/backups/` (Administration → Settings →
Backup), and those dumps go into this plan.

## Not covered yet
- `movienight_db` Postgres: needs a `pg_dump` sidecar or cron into a volume.
- Media on `/hd1-3`: can be downloaded again, so it is deliberately excluded.

## Restore test
After the first run of each plan, restore one file (for example `/nova-config/.env` and one
photo) to `/restore` and compare it. Do this before relying on the repo. It is also required
before enabling Actual MCP writes (`context/actual-mcp.md`).
