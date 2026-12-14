# Backups (Backrest)

Backrest (`backup` stack) drives restic. Its config lives in the `backrest_backrest_config`
volume (`config.json`) and is edited in the UI at `backrest.${NOVA_DOMAIN}`. Repo passwords
and keys are entered there or kept on the host and are **never** committed here. This file
is the source of truth for *what* the config should be, so it can be rebuilt on a new server.

## Container paths

| In container | Host | Notes |
|---|---|---|
| `/volumes` | `/var/lib/docker/volumes` | every named volume, `ro` |
| `/nova-config` | `${NOVA_CONFIG_PATH}` | includes the real `.env`, `ro` |
| `/home` | `${NOVA_USER_HOME}` | `ro` |
| `/hd1` `/hd2` `/hd3` | `/data1` `/data2` `/data3` | `ro` |
| `/restore` | `${BACKREST_RESTORE_PATH}` | writable; restore target |
| `/root/.ssh` | `${NOVA_USER_HOME}/.backrest-ssh` | SSH key + config for the desktop repo |

The UI has no host port: it is reachable only through Traefik + Authelia (Backrest's own
auth is disabled).

## Repo: `desktop` (SFTP to the Windows PC on the LAN)

The desktop is **not always on**. The design for that:
- Plans run **every 2 hours**. Each run starts by checking that the desktop answers on port
  22. If it doesn't, the run is **cancelled quietly** (no error, no alert). A backup
  therefore happens within about 2 h of the PC being on.
- If the PC sleeps mid-backup, `ServerAliveInterval` drops the connection within about a
  minute instead of hanging. The repo's **Auto Unlock** clears the stale restic lock. Restic
  only commits a snapshot at the end, so an interrupted run loses nothing.
- **Staleness alert instead of failure alerts:** each successful snapshot pings an
  Uptime-Kuma push monitor. If no backup has succeeded in 3 days, Uptime-Kuma alerts.

### 1. Windows desktop (one time, PowerShell **as Administrator**)

Give the desktop a fixed LAN IP first (a DHCP reservation on the router). The commands below
use `192.168.1.50` for the desktop, `192.168.1.10` for nova and `D:\Backups\nova` for the
backup folder. Substitute your own values.

```powershell
# OpenSSH Server runs as a Windows service: in the background, at boot, with nobody logged in.
Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
Set-Service sshd -StartupType Automatic
Start-Service sshd

# Accept SSH only from nova.
Set-NetFirewallRule -Name OpenSSH-Server-In-TCP -RemoteAddress 192.168.1.10 -Profile Any

# A dedicated local account for backups. Its password is never used (key auth only), but
# Windows requires one: type something long and throw it away.
$pw = Read-Host -AsSecureString "Throwaway password for backrest user"
New-LocalUser -Name backrest -Password $pw -PasswordNeverExpires -AccountNeverExpires `
  -Description "nova Backrest SFTP target"

# The backup folder; the backrest user may write only here.
New-Item -ItemType Directory -Force D:\Backups\nova | Out-Null
icacls D:\Backups /grant "backrest:(OI)(CI)M"

# authorized_keys lives in ProgramData, so the account never needs a profile.
# Paste nova's public key (step 2) between the quotes.
$keys = "$env:ProgramData\ssh\backrest_authorized_keys"
Set-Content -Path $keys -Value "ssh-ed25519 AAAA...paste... backrest@nova" -Encoding ascii
icacls $keys /inheritance:r /grant "Administrators:F" "SYSTEM:F"

# Lock the account to SFTP only, inside D:\Backups, key auth only.
Add-Content "$env:ProgramData\ssh\sshd_config" @"

Match User backrest
    AuthorizedKeysFile __PROGRAMDATA__/ssh/backrest_authorized_keys
    PasswordAuthentication no
    ChrootDirectory D:\Backups
    ForceCommand internal-sftp
    AllowTcpForwarding no
"@
Restart-Service sshd
```

Notes:
- Restic needs space on `D:` for the sources plus history. The Docker volumes are about
  8 GB; Immich is most of the rest.
- **Sleep** pauses backups, and that's fine (see above). To back up while you're away, set
  Power → Sleep to *Never* while plugged in.
- If a Windows feature update rewrites `sshd_config`, re-add the `Match` block.

### 2. nova host: SSH key and config for the container

The files must be **root-owned**: ssh runs as root in the container and rejects a config
file owned by anyone else.

```bash
sudo mkdir -p -m 700 ~/.backrest-ssh
sudo ssh-keygen -t ed25519 -N "" -C backrest@nova -f ~/.backrest-ssh/id_ed25519
sudo tee ~/.backrest-ssh/config >/dev/null <<'CFG'
Host desktop
  HostName 192.168.1.50
  User backrest
  IdentityFile /root/.ssh/id_ed25519
  IdentitiesOnly yes
  ConnectTimeout 10
  ServerAliveInterval 15
  ServerAliveCountMax 4
CFG
sudo cat ~/.backrest-ssh/id_ed25519.pub      # paste this into step 1
# After step 1 is done, pin the desktop's host key:
ssh-keyscan -t ed25519 192.168.1.50 | sudo tee ~/.backrest-ssh/known_hosts
sudo chmod 600 ~/.backrest-ssh/*
```

Then run `nova recreate backup backrest` so the container picks up the mount.

### 3. Backrest UI → Add Repo

- **Name:** `desktop`. **URI:** `sftp:desktop:/nova` (relative to the chroot `D:\Backups`).
- **Password:** generate a long one, and store it in the password manager **outside nova**.
  Without it the repo cannot be read.
- **Auto Unlock:** on (only Backrest uses this repo).
- **Prune:** monthly, max unused 10%. **Check:** monthly, read 5% of data. If the desktop is
  off at that moment the run is cancelled, and it happens again the next month.
- **Hook** (on the repo, so it covers every plan): type *Command*; conditions
  `SNAPSHOT_START`, `PRUNE_START`, `CHECK_START`; error behavior **Cancel**:
  ```
  nc -z -w 5 192.168.1.50 22
  ```
  Test it once in a container shell (Arcane → backrest → shell). If `nc` is missing, use
  `bash -c '</dev/tcp/192.168.1.50/22'`.

### 4. Staleness alert (Uptime-Kuma)

Create two **Push** monitors: `backrest server-config` and `backrest immich`. Set the
heartbeat interval to 259200 s (3 days), retries 0, with your usual notifications. In each
plan add a hook: type *Command*, condition `SNAPSHOT_SUCCESS`:
```
curl -fsS -m 10 "http://uptime-kuma:3001/api/push/<TOKEN>?status=up&msg=OK"
```
Backrest and Uptime-Kuma share `traefik_default`, so the container name resolves.

## Plans

All plans use repo `desktop`, with schedule **cron `0 */2 * * *`** and retention
`keep-daily 7, keep-weekly 4, keep-monthly 12`. Backrest runs one operation per repo at a
time, so the two plans queue rather than collide.

### `server-config`
Everything needed to rebuild nova on a new server.

Paths:
- `/nova-config` (the `.env` file, Authelia users, Homepage/Kometa/Traefik bind configs)
- `/volumes`
- `/hd1/plex_config/plex_config/_data` (Plex DB + prefs; not a Docker volume)
- `/home/docker` (music-assistant data and other bind dirs)

Excludes (regenerable, or live databases that are inconsistent when copied as files). The
long line is the anonymous-volume pattern (exactly 64 hex characters):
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

Other SQLite DBs in volumes (arr apps, Uptime-Kuma, Actual, HA) are small and mostly idle.
Files copied from them are usually fine, and the arr apps also keep their own zip backups
inside their volumes.

### `immich`
Paths: `/hd3/immich_data`
Excludes: `/hd3/immich_data/thumbs`, `/hd3/immich_data/encoded-video`

The Immich DB is **not** copied as files. `/home/immich-app/postgres` is a live Postgres dir.
Immich writes nightly `pg_dump`s to `immich_data/backups/` (Administration → Settings →
Backup), and those dumps go into this plan.

## Not covered yet
- `movienight_db` Postgres: needs a `pg_dump` sidecar or cron into a volume.
- Media on `/hd1-3`: can be downloaded again, so it is deliberately excluded.
- Offsite: the desktop is in the same house as nova. A second repo (B2/R2) would add a
  true offsite copy later.

## Restore test
After the first run of each plan, restore one file (for example `/nova-config/.env` and one
photo) to `/restore` and compare it. Do this before relying on the repo. It is also required
before enabling Actual MCP writes (`context/actual-mcp.md`).
