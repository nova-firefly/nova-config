# Backups (Backrest)

Backrest (`backup` stack) drives restic. **Repos, plans, schedules, excludes, retention and
hooks are code:** `backup/backrest/config.json`, loaded in Backrest's external config mode
(`BACKREST_EXTERNAL_CONFIG`). They are read-only in the UI at `backrest.${NOVA_DOMAIN}`;
browsing snapshots and restoring still work there. To change a backup: edit the file, open
a PR, deploy, then `./nova.sh restart backup backrest`.

Secrets are **not** in that file:
- The repo password is `${file:/root/.ssh/restic-password}` (host `~/.backrest-ssh/`).
- The desktop IP and Uptime-Kuma push tokens are env vars from `.env`. Hook commands read
  them as `$VAR`. Use plain `$VAR` in hooks, never `${VAR}`: Backrest reserves `${...}` for
  its own expansion.

Once Backrest has started in external mode, it refuses to start without the file. Going back
means editing `config.json` in the `backrest_backrest_config` volume by hand.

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

## Repo: `desktop` (SFTP to the Windows PC on the LAN, through rclone)

**Why rclone:** restic's own `sftp:` backend `chmod`s every file it uploads, and Windows'
OpenSSH SFTP server rejects that with `SSH_FX_BAD_MESSAGE`. `restic init` then retries
until Backrest kills it, and the repo is never created. The repo therefore uses
`rclone:desktop:/nova`: restic runs `rclone serve restic --stdio`, and rclone's SFTP client
never `chmod`s. rclone is configured entirely by the `RCLONE_CONFIG_DESKTOP_*` entries in the
repo's `env` (host, user, key, `known_hosts`, `shell_type=none` because the account is
SFTP-only, and `set_modtime=false`). The desktop side is plain OpenSSH, unchanged.

The desktop is **not always on**. The design for that:
- Plans run **every 2 hours**. Each run starts by checking that the desktop answers on port
  22. If it doesn't, the run is **cancelled**: no restic run and no alert, though Backrest
  still lists it as a failed task with reason `cancel`, so expect a column of those while
  the PC is off. A backup therefore happens within about 2 h of the PC being on.
- If the PC sleeps mid-backup, `RCLONE_TIMEOUT=2m` (I/O idle timeout) drops the connection
  instead of hanging. The repo's **Auto Unlock** clears the stale restic lock. Restic
  only commits a snapshot at the end, so an interrupted run loses nothing.
- **Staleness alert instead of failure alerts:** each successful snapshot pings an
  Uptime-Kuma push monitor. If no backup has succeeded in 3 days, Uptime-Kuma alerts.

### 1. Windows desktop (one time, PowerShell **as Administrator**)

Addresses on the LAN (`192.168.0.0/24`, router Q1000K at `192.168.0.1`):

| Host | IP |
|---|---|
| nova | `192.168.0.23` |
| Windows desktop (wired) | `192.168.0.29` |

Both have **DHCP reservations** on the Q1000K. Keep them: the hook, the SSH config and the
firewall rule below all depend on these addresses. The backup folder is `A:\Backups\nova`.

```powershell
# OpenSSH Server runs as a Windows service: in the background, at boot, with nobody logged in.
Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
Set-Service sshd -StartupType Automatic
Start-Service sshd

# Accept SSH only from nova.
Set-NetFirewallRule -Name OpenSSH-Server-In-TCP -RemoteAddress 192.168.0.23 -Profile Any

# A dedicated local account for backups. Its password is never used (key auth only), but
# Windows requires one: type something long and throw it away.
$pw = Read-Host -AsSecureString "Throwaway password for backrest user"
New-LocalUser -Name backrest -Password $pw -PasswordNeverExpires -AccountNeverExpires `
  -Description "nova Backrest SFTP target"

# The backup folder; the backrest user may write only here.
New-Item -ItemType Directory -Force A:\Backups\nova | Out-Null
icacls A:\Backups /grant "backrest:(OI)(CI)M"

# Disk quota: Windows refuses the backrest user's writes past $limit, so backups can never
# fill A: (5.2 TB free at setup). Other users stay unlimited. Raise $limit later if needed.
$limit = [long]3TB
$warn  = [long]($limit * 0.9)
fsutil quota enforce A:
fsutil quota modify A: $warn $limit backrest
fsutil quota query A:     # the backrest entry should show these limits

# authorized_keys lives in ProgramData, so the account never needs a profile.
# Paste nova's public key (step 2) between the quotes.
$keys = "$env:ProgramData\ssh\backrest_authorized_keys"
Set-Content -Path $keys -Value "ssh-ed25519 AAAA...paste... backrest@nova" -Encoding ascii
icacls $keys /inheritance:r /grant "Administrators:F" "SYSTEM:F"

# Lock the account to SFTP only, inside A:\Backups, key auth only.
Add-Content "$env:ProgramData\ssh\sshd_config" @"

Match User backrest
    AuthorizedKeysFile __PROGRAMDATA__/ssh/backrest_authorized_keys
    PasswordAuthentication no
    ChrootDirectory A:\Backups
    ForceCommand internal-sftp
    AllowTcpForwarding no
"@
Restart-Service sshd
```

Notes:
- **Space:** the repo needs the sources plus history. The Docker volumes are about 8 GB;
  Immich is most of the rest. The 3 TB quota leaves at least 2 TB of `A:` free. When the
  repo reaches the quota, backups fail cleanly (restic only commits a snapshot once all
  its data is written), and after 3 days the Uptime-Kuma staleness monitor alerts. To
  recover, raise `$limit` (re-run the `fsutil quota modify` line), or shorten retention in
  `config.json` and run **Prune now**. Prune needs a little headroom to repack, so raise
  the quota slightly first if the repo is right at the limit. Current usage:
  `fsutil quota query A:` on the desktop, or the repo's stats page in Backrest.
- **Sleep** pauses backups, and that's fine (see above). To back up while you're away, set
  Power → Sleep to *Never* while plugged in.
- If a Windows feature update rewrites `sshd_config`, re-add the `Match` block.

### 2. nova host: SSH key and config for the container

rclone uses `id_ed25519` and `known_hosts`. The `config` file is only for testing by hand
from a container shell (`sftp desktop`). Keep every file **root-owned**: ssh runs as root in
the container and rejects a config file owned by anyone else.

```bash
sudo mkdir -p -m 700 ~/.backrest-ssh
sudo ssh-keygen -t ed25519 -N "" -C backrest@nova -f ~/.backrest-ssh/id_ed25519
sudo tee ~/.backrest-ssh/config >/dev/null <<'CFG'
Host desktop
  HostName 192.168.0.29
  User backrest
  IdentityFile /root/.ssh/id_ed25519
  IdentitiesOnly yes
  ConnectTimeout 10
  ServerAliveInterval 15
  ServerAliveCountMax 4
CFG
sudo cat ~/.backrest-ssh/id_ed25519.pub      # paste this into step 1
# After step 1 is done, pin the desktop's host key:
ssh-keyscan -t ed25519 192.168.0.29 | sudo tee ~/.backrest-ssh/known_hosts
sudo chmod 600 ~/.backrest-ssh/*
```

Then run `./nova.sh recreate backup backrest` so the container picks up the mount.

### 3. Repo password (host)

```bash
openssl rand -base64 32 | sudo tee ~/.backrest-ssh/restic-password >/dev/null
sudo chmod 600 ~/.backrest-ssh/restic-password
sudo cat ~/.backrest-ssh/restic-password   # copy into the password manager
```
Store it in the password manager **outside nova**. Without it the repo cannot be read, and a
copy that only exists on nova is lost along with nova.

### 4. Staleness monitors (Uptime-Kuma)

Create two **Push** monitors: `backrest server-config` and `backrest immich`. Set the
heartbeat interval to 259200 s (3 days), retries 0, with your usual notifications. Put each
push token (the part after `/api/push/`) in the host `.env` as
`BACKREST_KUMA_TOKEN_SERVER_CONFIG` and `BACKREST_KUMA_TOKEN_IMMICH`. Also set
`BACKREST_DESKTOP_HOST` to the desktop's IP.

### 5. Validate, then deploy

From the host's `nova-config` checkout:
```bash
docker run --rm --entrypoint /backrest \
  -v "$PWD/backup/backrest:/cfg:ro" -v ~/.backrest-ssh:/root/.ssh:ro \
  garethgeorge/backrest:v1.15.1 --validate-config --external-config /cfg/config.json
./nova.sh recreate backup backrest
```
The reachability hook uses `timeout` + bash `/dev/tcp`, both confirmed in
the image (BusyBox `nc` may lack `-z`). It cancels the run if the desktop refuses the
connection or doesn't answer within 5 s.

## Plans

Defined in `backup/backrest/config.json`; this section explains the choices behind it. All
plans use repo `desktop`, run every 2 h (`server-config` on the hour, `immich` at :30), and
keep 7 daily, 4 weekly and 12 monthly snapshots. Backrest runs one operation per repo at a
time, so the plans queue rather than collide. The repo prunes on the 1st of each month
(max 10% unused) and checks 5% of data on the 15th.

### `server-config`
Everything needed to rebuild nova on a new server.

Backs up `/nova-config` (`.env`, Authelia users, bind-mounted configs), `/volumes`, Plex's
DB and prefs (`/hd1/plex_config/...`, not a Docker volume) and `/home/docker`. It excludes
what can be regenerated (caches, logs, Plex Cache/Media) and live Postgres dirs
(`movienight_db`), which are inconsistent when copied as files. The long exclude matches
anonymous volumes (exactly 64 hex characters).

Other SQLite DBs in volumes (arr apps, Uptime-Kuma, Actual, HA) are small and mostly idle.
Files copied from them are usually fine, and the arr apps also keep their own zip backups
inside their volumes.

### `immich`
`/hd3/immich_data`, minus `thumbs/` and `encoded-video/` (Immich regenerates both).

The Immich DB is **not** copied as files. `/home/immich-app/postgres` is a live Postgres dir.
Immich writes nightly `pg_dump`s to `immich_data/backups/` (Administration → Settings →
Backup), and those dumps go into this plan.

## Not covered yet
- `movienight_db` Postgres: needs a `pg_dump` sidecar or cron into a volume.
- Media on `/hd1-3`: can be downloaded again, so it is deliberately excluded.
- Offsite: the desktop is in the same house as nova. A second repo (B2/R2) would add a
  true offsite copy later.

## Restore test

Full restore procedures (single files, one app, Immich, new server): `context/restore.md`.

After the first run of each plan, restore one file (for example `/nova-config/.env` and one
photo) to `/restore` and compare it. Do this before relying on the repo. It is also required
before enabling Actual MCP writes (`context/actual-mcp.md`).
