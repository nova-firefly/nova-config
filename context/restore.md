# Restoring from backup

How to get data back from the Backrest/restic repo on the desktop. Setup, plans and what is
backed up: `context/backups.md`. Run host commands from `~/git/nova-config`.

Pick the section that matches what was lost:

| Lost | Section |
|---|---|
| A file or folder (a config, a deleted photo) | [1. Single files](#1-single-files-or-folders) |
| One app's data (a corrupted volume) | [2. One app](#2-one-apps-data) |
| Immich (photos and/or database) | [3. Immich](#3-immich) |
| nova itself (dead disk, new server) | [4. Full rebuild](#4-full-rebuild-on-a-new-server) |
| nova **and** Backrest unusable, data needed now | [5. From the desktop alone](#5-from-the-desktop-alone) |

## Where things are

Snapshots store **container** paths. Map them back to the host:

| Path in snapshot | Host path | Plan |
|---|---|---|
| `/nova-config/...` | `~/git/nova-config/...` | `server-config` |
| `/volumes/<volume>/_data/...` | `/var/lib/docker/volumes/<volume>/_data/...` | `server-config` |
| `/hd1/plex_config/plex_config/_data/...` | `/data1/plex_config/plex_config/_data/...` | `server-config` |
| `/home/docker/...` | `~/docker/...` | `server-config` |
| `/hd3/immich_data/...` | `/data3/immich_data/...` | `immich` |

The Backrest container can only write to **`/restore`**, which is host
`${BACKREST_RESTORE_PATH}` (default `/data1/backrest-restore`). Every restore lands there
first, and you copy it into place with `sudo`. Nothing restores over live data directly.

Restic restores keep file owners and permissions, so copy with `rsync -a` (or `cp -a`) to
keep them. Empty `/data1/backrest-restore` when you're done.

### Two timers that can undo a restore

- **`nova-reconcile.timer`** (every 15 min) recreates any container that no longer exists.
  A `./nova.sh down` in the middle of a restore gets reversed.
- **`nova-heal.timer`** (every 3 h) starts containers that are stopped.

For anything that keeps an app stopped for more than a few minutes, pause both, and resume
them at the end:
```bash
sudo systemctl stop nova-reconcile.timer nova-heal.timer
# ... restore ...
sudo systemctl start nova-reconcile.timer nova-heal.timer
```
Stop an app with `docker stop <container>` (the container stays, so reconcile leaves it stopped; it sends one ntfy after 5 minutes),
or with Arcane → container → Stop.

## 1. Single files or folders

1. The desktop must be on.
2. Backrest UI → plan (`server-config` or `immich`) → pick a snapshot by date → browse to
   the file or folder → **Restore**. Target: `/restore/<something>`, e.g.
   `/restore/sonarr-2026-12-20`.
3. On the host, find where it landed (the restore may keep the snapshot's folder
   structure), then copy it into place:
   ```bash
   sudo ls -la /data1/backrest-restore/sonarr-2026-12-20/
   sudo cp -a /data1/backrest-restore/sonarr-2026-12-20/config.xml \
     /var/lib/docker/volumes/sonarr_config/_data/config.xml
   ```
4. If the file belongs to a running app, restart it: `./nova.sh restart media sonarr`.

For a config file that the app rewrites while running (most `*.xml`, `*.db`), stop the app
first (step 2 of the next section).

## 2. One app's data

For example `sonarr_config`, `tools_actual_data` or `ha_config`.

1. In the UI, restore `/volumes/<volume>/_data` from the snapshot you want to
   `/restore/<volume>`.
2. Stop the app, and pause the timers if it will take a while (see above):
   ```bash
   docker stop sonarr
   ```
3. Keep a copy of the broken data, then replace it:
   ```bash
   V=/var/lib/docker/volumes/sonarr_config/_data
   sudo mv "$V" "$V.broken-$(date +%F)" && sudo mkdir "$V"
   sudo rsync -a /data1/backrest-restore/sonarr_config/ "$V/"
   ```
   The restore has the snapshot's folder structure inside the target. If `rsync` puts
   files one level too deep, point it at the inner `_data` folder of the restore.
4. Start it and check: `docker start sonarr`, then open the app.
5. Once you're happy, delete `"$V.broken-*"` and empty the restore folder. Resume the
   timers if you paused them.

**Databases:** SQLite apps (arr apps, Uptime-Kuma, Actual, Home Assistant) restore this
way. The arr apps also keep their own zip backups inside their volume (`Backups/`), and
those can be restored from the app's UI (System → Backup). **Postgres data directories are
not in the backup** (`movienight_db` is excluded); Immich is restored from its dumps.

## 3. Immich

The `immich` plan holds `/data3/immich_data`: originals (`library/`, `upload/`), `profile/`,
and Immich's own nightly database dumps in `backups/`. `thumbs/` and `encoded-video/`
aren't backed up; Immich regenerates them (Administration → Jobs).

### Lost photos, database fine

Restore the missing files (section 1) from `/hd3/immich_data/library/...` or
`.../upload/...` back to the same path under `/data3/immich_data/`. The database still
knows those assets, so they reappear. Run *Generate Thumbnails* for missing previews.

### Lost or corrupted database

Use the newest dump in `/data3/immich_data/backups/`, or restore that folder from a
snapshot first if it's gone. Follow Immich's official restore procedure for the version
that is running (immich.app → Docs → Administration → Backup and Restore). As of Immich's
documented CLI procedure, it looks like this:

```bash
sudo systemctl stop nova-reconcile.timer nova-heal.timer
./nova.sh down immich
# DB_DATA_LOCATION from .env (a live Postgres dir under ~/immich-app/postgres):
sudo mv ~/immich-app/postgres ~/immich-app/postgres.broken-$(date +%F)
docker compose -f immich/compose.yaml create   # same invocation nova.sh uses
docker start immich_postgres
sleep 10   # let Postgres initialize
DUMP=$(sudo ls -t /data3/immich_data/backups/*.sql.gz | head -1)
sudo gunzip --stdout "$DUMP" \
  | sed "s/SELECT pg_catalog.set_config('search_path', '', false);/SELECT pg_catalog.set_config('search_path', 'public, pg_catalog', true);/g" \
  | docker exec -i immich_postgres psql --dbname=postgres --username="$(grep ^DB_USERNAME= .env | cut -d= -f2)"
./nova.sh up immich
sudo systemctl start nova-reconcile.timer nova-heal.timer
```
Check that the dump's Immich version (in its file name) matches the running image. If it
doesn't, restore onto the matching version first, then upgrade.

### Lost everything (photos and database)

Restore `/hd3/immich_data` to `/restore/immich`, `rsync -a` it to `/data3/immich_data/`,
then do the database steps above.

## 4. Full rebuild on a new server

Everything to rebuild nova is in the `server-config` plan; the compose files are in git.

**What you need:** the restic password (password manager), the desktop on, and a Linux box
with Docker.

1. **Base system.** Install Ubuntu + Docker, create the same user, and mount the data
   disks by UUID (see `host-scripts/` and the disk notes in `context/`). If the media disks
   survived, mount them as before. Media is not backed up; it can be downloaded again.
2. **Network.** Point nova's DHCP reservation (`192.168.0.23`) at the new machine's MAC. The
   desktop's firewall only accepts `192.168.0.23`.
3. **Access to the repo.** Generate a new key on the new box and put its public key in
   `C:\ProgramData\ssh\backrest_authorized_keys` on the desktop (desktop step 1 in
   `backups.md`).
4. **Restore with plain restic.** No Backrest needed. Restic's SFTP backend can't write to
   Windows' SFTP server, but restore only reads, so `--no-lock` avoids the one write:
   ```bash
   sudo apt install restic
   sudo mkdir -p -m 700 /root/.ssh   # restic runs ssh as root below; pin the desktop key
   ssh-keyscan -t ed25519 192.168.0.29 | sudo tee -a /root/.ssh/known_hosts
   export RESTIC_REPOSITORY=sftp:backrest@192.168.0.29:/nova
   export RESTIC_PASSWORD_FILE=~/restic-password   # paste it from the password manager
   sudo -E restic snapshots --no-lock -o sftp.args="-i $HOME/.ssh/id_ed25519"
   sudo -E restic restore latest --no-lock --tag plan:server-config \
     --target /srv/restore -o sftp.args="-i $HOME/.ssh/id_ed25519"
   ```
5. **Repo and secrets.**
   ```bash
   git clone https://github.com/nova-firefly/nova-config.git ~/git/nova-config
   sudo rsync -a --exclude .git /srv/restore/nova-config/ ~/git/nova-config/
   sudo chown -R "$USER": ~/git/nova-config
   ```
   This brings back `.env` and the untracked bind configs. Check `.env` for host-specific
   values (`NOVA_USER_HOME`, `NOVA_CONFIG_PATH`, disk paths) if anything changed.
6. **Volumes and bind data.**
   ```bash
   cd ~/git/nova-config && ./nova.sh init      # networks + empty external volumes
   sudo rsync -a /srv/restore/volumes/ /var/lib/docker/volumes/
   sudo rsync -a /srv/restore/hd1/plex_config/ /data1/plex_config/
   sudo rsync -a /srv/restore/home/docker/ ~/docker/
   ```
7. **Immich:** restore the `immich` plan the same way (`--tag plan:immich`) into
   `/data3/immich_data`, then do the database steps in section 3.
8. **Host scripts and timers:** re-run the installers in `host-scripts/` (`install-*.sh`),
   then `./nova.sh up`.
9. **Backrest again:** recreate `~/.backrest-ssh` (backups.md step 2; reuse the new key),
   put `restic-password` in it, and `./nova.sh recreate backup backrest`. It finds the
   existing repo and carries on.

Not recoverable from backup: `movienight_db` (not covered yet) and media files.

## 5. From the desktop alone

If nova is gone and you just need some files, read the repo directly on the desktop. It's
an ordinary folder there, so no SSH is involved.

1. Download restic for Windows (github.com/restic/restic/releases, `restic_*_windows_amd64.zip`)
   and unzip `restic.exe`.
2. In PowerShell as Administrator (the password is asked for):
   ```powershell
   .\restic.exe -r A:\Backups\nova snapshots
   .\restic.exe -r A:\Backups\nova restore latest --tag plan:server-config `
     --include /nova-config/.env --target C:\nova-restore
   ```
   Use `--tag plan:immich --include /hd3/immich_data/library` for photos.

Windows can't keep Linux file owners and permissions, so use this route for reading files
(the `.env`, photos), not for rebuilding volumes. Use section 4 for those.

## Test it

Restore something small every few months (section 1, e.g. `/nova-config/.env`) and compare:
```bash
sudo find /data1/backrest-restore -name .env -exec cmp {} ~/git/nova-config/.env \;
```
No output means it matches. A backup that has never been restored is untested.
