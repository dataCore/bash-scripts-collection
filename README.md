# bash-scripts-collection

Bash scripts for provisioning and maintaining Debian-based servers (plus `install-log.ps1` and `update-scripts.ps1` for Windows Server): SSH hardening,
Docker installation, monitoring and log agents, swap setup, Docker Compose backup and
restore, and unattended system updates.

Written for Debian 12/13 and Proxmox hosts. Use at your own risk.
License: MIT.

## Installation

```bash
sudo mkdir -p /usr/bin/datacore/bash
git clone https://github.com/dataCore/bash-scripts-collection.git /usr/bin/datacore/bash/
bash /usr/bin/datacore/bash/link.sh
```

`link.sh` symlinks every script into `/usr/bin/` without the `.sh` suffix, so
`install-ssh.sh` is called as `install-ssh`. Verify with `show-lastreboot`.

### Windows Server

Windows has no git, so `update-scripts.ps1` keeps a copy of `main` up to date
instead. Fetch it alone into an empty directory; its first run fetches the
rest:

```powershell
New-Item -ItemType Directory -Force C:\Scripts\bash-scripts-collection | Out-Null
Invoke-WebRequest -UseBasicParsing https://raw.githubusercontent.com/dataCore/bash-scripts-collection/main/update-scripts.ps1 -OutFile C:\Scripts\bash-scripts-collection\update-scripts.ps1
powershell -ExecutionPolicy Bypass -File C:\Scripts\bash-scripts-collection\update-scripts.ps1
```

Run the same last line before using a script to update the copy. The Bash
scripts come along but are not used on Windows, and the Linux hosts ignore
the `.ps1` files (`link.sh` only links what it lists).

## Scripts

### Installation and setup

| Script | Parameters | Description |
|---|---|---|
| `install-ssh.sh` | `<username> [--bantime <duration>]` | SSH hardening: openssh-server, pre-auth warning banner, figlet hostname + OS/IP as MOTD (`/etc/update-motd.d/20-datacore`), fail2ban, sudo, `ssh-users` group, authorized_keys. Public keys are read from `pubkeys/<username>.pub`; the keys are installed first, and sshd is only hardened once `authorized_keys` holds at least one valid key. The hardening lives in `/etc/ssh/sshd_config.d/00-datacore-hardened.conf` (sshd keeps the first value it reads, so it sorts before other drop-ins; the older `99-datacore-hardened.conf` is removed) and is checked with `sshd -T` after the reload. Because the hardening now wins over `sshd_config` and drop-ins such as `50-cloud-init.conf`, a re-run on a host where password or root login was effective until now cuts off accounts that relied on it: before changing anything the script lists what changes and which accounts would lose SSH access (not in `ssh-users`, or a password but no `authorized_keys`, root), asks for confirmation on a terminal and only warns when run non-interactively. Idempotent: a file is only written when its content differs (the generated files carry no timestamp), sshd is only reloaded and fail2ban only restarted when their config changed, and a re-run on a configured host ends with "No change". Each run backs up `sshd_config` and its drop-ins to `/etc/ssh/install-ssh-backup/<timestamp>/` and keeps that backup only when it changed something under `/etc/ssh` (the newest 10 are kept); a failed `sshd -t` restores that state. On a Proxmox VE cluster node (`/etc/pve/corosync.conf` present) root keeps key-only SSH from the corosync addresses of the nodes (`99-pve-cluster.conf` with `Match Address`), root joins `ssh-users` and fail2ban ignores the nodes: PVE needs root SSH for migration, replication and `pvesh` on another node. |
| `install-docker.sh` | `[--subnet <v4-cidr>] [--subnet6 <v6-cidr>]` | Installs Docker CE with NFS support. Uses the same address pool on every host: `172.16.0.0/16` (networks of `/24`) + `fd00:172:16::/64`; `--subnet` sets another IPv4 pool (IPv6 then derived as `fd00:<a>:<b>::/64` unless `--subnet6` is given). A new pool that overlaps the routing table is refused. Address pools already in `daemon.json` are always kept, so an existing host's networks never move. `daemon.json` is merged, not replaced: a log-driver set by `install-log.sh --docker` stays, `json-file` with log limits is only set when no driver is configured. Re-runs install only missing packages (updates are left to `update-system`) and restart Docker only when `daemon.json` changed, since every restart stops all containers. Before installing, it checks (never changes) the boot network config of the default-route interface on ifupdown hosts: `iface <if> inet dhcp` or `allow-hotplug` without `auto` let Docker start its containers before `/etc/resolv.conf` has a nameserver (Docker then falls back to `127.0.0.1` and DNS fails in every container); a `resolv.conf` without a usable nameserver is reported on every host. Each warning prints the manual fix (static stanza, `auto`, hand-written `resolv.conf`, `apt-get purge dhcpcd-base`) to run from a console; the summary repeats it. netplan, NetworkManager and systemd-networkd hosts skip the ifupdown part. |
| `install-dockeradminagent.sh` | `--core-ip <ip>[,<ip>...] --core-public-key <key>` | Installs [Komodo](https://komo.do) Periphery as the systemd service `periphery`: pinned release, sha256-verified. The first run writes `/etc/komodo/periphery.config.toml` (root-only): inbound only on port 8120, only Komodo Core's address and public key accepted, no host shell through the web UI. Stack secrets go into its `[secrets]` section and never leave the host. Run again without arguments to update the binary; the config is never overwritten. If the installed binary already matches the pinned sha256, nothing is downloaded and the running service is left alone. |
| `install-mon.sh` | `<monitoring-server> [--zabbix-version <X.Y>]` | Installs Zabbix Agent2 with PSK encryption, generates the PSK and prints the matching host configuration for the Zabbix frontend. The official Zabbix repository is pinned to 7.0 (LTS, like our server); `--zabbix-version` picks another release when the repository is added. |
| `install-log.sh` | `--host <fqdn> [--docker] [--proxmox] [--unifi] [--bmc] [--truenas] [--user <email>] [--pass <secret>] [--vlan <id>] [--org <name>]` | Installs Fluent Bit and ships logs to OpenObserve. The password comes from `--pass`, `$O2_PASSWORD`, the one stored for the same user in `datacore.env` (on a terminal Enter keeps it) or a prompt. Source configs live in `logconfs/` (`linux` always, the rest on demand). IP and VLAN are auto-detected. Configuration is written to `/etc/fluent-bit/datacore.conf` and `datacore.env` and wired in through a systemd drop-in, so the packaged `fluent-bit.conf` stays untouched and `apt upgrade` never triggers a conffile prompt. An installed Fluent Bit is not upgraded; updates are left to `update-system`. |
| `install-log.ps1` | `-O2Host <fqdn> [-Dc] [-Hmail] [-Ntlm] [-User <email>] [-Pass <secret>] [-Vlan <id>] [-Org <name>] [-FluentBitVersion <x.y.z>]` | Windows counterpart of `install-log.sh` (Windows Server, PowerShell 5.1, run as Administrator). Installs Fluent Bit when it is missing (MSI from `packages.fluentbit.io`, latest release or `-FluentBitVersion`; the MSI is unsigned and has no published checksum, so the script prints its SHA256), but never upgrades an installed one: updates are left to the package (installer, winget, UniGetUI). Writes its own config to `C:\ProgramData\fluent-bit\` (`datacore.conf`, credentials in `datacore-secrets.conf`, `conf.d\`, DB, disk buffer, agent log; the whole directory readable by SYSTEM and Administrators only) and points the `fluent-bit` service at it through the Service Control Manager, with restart on failure. The installer's `fluent-bit.conf` is never used, because every update overwrites it. Verifies the credentials and validates the new config (`--dry-run`) before it stops the service: if validation fails, the current config and the running agent stay untouched. Checks the agent log after the start. A re-run offers the credentials from `datacore-secrets.conf` when neither `-User` nor `-Pass` is given. Event log channels a host does not have or has disabled are left out with a warning (the script never enables one): `winevtlog` refuses to start on a missing channel, and `--dry-run` does not notice. `-Ntlm` adds the NTLM audit log `Microsoft-Windows-NTLM/Operational` (`logconfs/ntlm.conf`, events 8001–8004 from the "Restrict NTLM: Audit …" policies, 4020–4033 on current releases without a policy) to the `windows_events` stream; it is independent of `-Dc`, since file servers log incoming NTLM too, and skipped with a warning when the channel is missing or disabled. Re-run without `-Ntlm` to stop shipping it. A hand-made setup in the install directory is moved to `legacy-<timestamp>\` and its DB files are taken over. Event logs are read with the `winevtlog` input (since 2026-10, before `winlog`): its field names differ (`ProviderName`, `Computer`, `EventRecordID`, `TimeCreated`, numeric `Level` instead of `SourceName`, `ComputerName`, `RecordNumber`, `TimeGenerated`, `EventType`), see `logconfs/windows.conf`. Run with `powershell -ExecutionPolicy Bypass -File .\install-log.ps1 -O2Host log.geek.ch -Hmail`. |
| `install-mail.sh` | `--relay <host:port> --from <address> (--user <login> \| --no-auth) [--root-to <address>] [--password-file <file>] [--tls verify\|encrypt] [--test <rcpt>] [--dry-run]` | Sends all mail of the host (cron, smartd, apt, Proxmox notifications) through a relay instead of delivering it to port 25 of the recipient's MX: installs postfix as satellite and `libsasl2-modules`, sets `relayhost`, the SASL login (or none with `--no-auth`, for an internal smarthost) and TLS — by default `verify`, so the relay certificate is checked; `--tls encrypt` for a relay with an internal certificate. Port 465 uses implicit TLS (`smtp_tls_wrappermode`), every other port STARTTLS. Every sender (`root@host.lan…`) is rewritten to `--from`. `--root-to` forwards mail for the local root (cron, smartd, mdadm, ZFS ZED, unattended-upgrades) via `/etc/aliases`; without it that mail stays in `/var/mail/root`. The password comes from `--password-file`, `$SMTP_PASSWORD`, the entry already stored for the same login, or a prompt — never from an argument. Idempotent: only differing settings are written, postfix is only reloaded on a change, and `main.cf`, `sasl_passwd`, `sender_canonical` and `/etc/aliases` are backed up to `/etc/postfix/install-mail-backup/<timestamp>/` first. `--test` sends a test mail and waits until it has left the queue. Warns when postfix listens beyond loopback. |
| `install-swap.sh` | `[--size <n>] [--swappiness <n>] [--remove-old] [--fix-resume] [--dry-run]` | Sets up `/pagefile.sys` including fstab entry and persistent `vm.swappiness` (default 10). Size defaults to RAM, capped at 8G and floored at 2G. `--remove-old` disables previous swap partitions or files and cleans up fstab, and points to `--fix-resume` if the resume config still names a removed partition. Refuses to run inside LXC containers, where `pct set <ctid> -swap` is the correct tool. |
| `komodo-migrate-env.sh` | `<project-dir> [<secret-prefix>]` | Moves a Compose project's `.env` into a Komodo stack: secrets (names containing `TOKEN`, `SECRET`, `PASSW`, `PWD`, `_KEY`, `APIKEY`, `CREDENTIAL` or `PRIVATE`, or ending in `PASS`, and URLs with credentials such as `postgres://user:pass@host`) go to the `[secrets]` of the local Periphery as `<PREFIX>_<NAME>`, and the script prints the stack Environment with `[[<PREFIX>_<NAME>]]` placeholders to paste into Komodo. Periphery fills them in on the host, so secret values never reach Komodo Core. Only when secrets were added is the config backed up (`periphery.config.toml.bak-<timestamp>`) and Periphery restarted; if it is not active afterwards, the previous config is put back (the rejected one is kept as `periphery.config.toml.failed-<timestamp>`) and the script fails. A key defined twice in `.env` is written once, with the last value, like compose reads it. Values with `${...}` interpolation are kept interpolating and reported. The `.env` is left unchanged; re-running skips secrets already there. |

### Backup and restore

| Script | Parameters | Description |
|---|---|---|
| `backup-docker.sh` | `{PROJECT} {BACKUPDIR:/mnt/backup/} {DAYS:2}` | Backs up one Docker Compose project: compose configuration, volumes and databases (MariaDB, MySQL, PostgreSQL, MongoDB, GitLab). Database containers are recognised by their exact image name (`mariadb`, `mysql`, `postgres`, `timescale/timescaledb(-ha)`, `postgis/postgis`, `pgvector/pgvector`, `ghcr.io/immich-app/postgres`, `tensorchord/pgvecto-rs`, the `bitnami/` and `linuxserver/` variants, …) and dumped whether their data lives in a named volume or a bind mount; the label `datacore.backup.type=postgres\|mariadb\|mysql\|none` overrides the detection. MariaDB/MySQL dumps use `--single-transaction --routines --events --triggers`; the root password comes from `MYSQL_ROOT_PASSWORD`, `MARIADB_ROOT_PASSWORD`, `DB_ROOT_PASSWORD` or the `*_FILE` variants and is resolved inside the container. PostgreSQL uses `POSTGRES_USER`/`POSTGRES_PASSWORD` (or bitnami's `POSTGRESQL_POSTGRES_PASSWORD`, `POSTGRESQL_USERNAME`/`POSTGRESQL_PASSWORD`), default user `postgres`; a password is handed to the clients as `PGPASSWORD` inside the container. When a dump is skipped or fails, the container's named volumes are tarred instead as a fallback. GitLab: the newest `gitlab-backup` archive (then removed from `/mnt/backup-cache/gitlab-backup`) plus `gitlab.rb` and `gitlab-secrets.json` (`.gitlabconfig.tar.gz`); `gitlab-backup` runs with `SKIP=artifacts,registry`, so CI artefacts and the container registry are not in the backup. Volumes are read from their Docker mountpoint; a volume whose data dir is missing, or a `driver_opts` volume (NFS, CIFS) that is not mounted because its container is stopped, counts as failed instead of producing an empty archive. SQL dumps are compressed with `zstd` (all cores, `.sql.zst`) when it is installed, otherwise with `gzip` (`.sql.gz`). A container labelled `datacore.backup.ignore=true` is skipped with all its volumes, one labelled `datacore.backup.stop=true` is stopped while its volumes are tarred. Warns (and backs up anyway) when `BACKUPDIR` is missing or lies on the root filesystem, like `backup-docker-all`. Files are written with `umask 077` (600, new directories 700) as `.<name>.part` and renamed when complete. Cleanup deletes files older than `DAYS` but always keeps the newest file of every artefact. A missing password or a failed dump does not stop the other containers, but the run exits with 1; exit 75 means the project has no running containers. For TimescaleDB the dump starts with one comment line per database (`-- backup-docker timescaledb: <db> <version>`), and pg_dump's expected warnings about circular foreign keys in the TimescaleDB catalog are hidden (only counted), so a log monitor does not alert on every run. |
| `backup-docker-all.sh` | `{BACKUPDIR:/mnt/backup/} {DAYS:2} {PBS_REPO}` | Backs up all running Compose projects, optionally uploading `BACKUPDIR/<hostname>` to a Proxmox Backup Server (archive `<hostname>.pxar`; since 2026-10-19 its root is `BACKUPDIR/<hostname>`, one level deeper than in older snapshots, which held the whole `BACKUPDIR`). Warns (and backs up anyway) when `BACKUPDIR` is missing or lies on the root filesystem (a subdirectory of a mount is fine). Shares the lock `/run/lock/datacore-docker.lock` with `update-docker-all` and waits up to 1 h for it. |
| `restore-docker.sh` | `{BACKUPDIR:/mnt/backup/}` | Interactive restore of a Compose project. Run from the project directory. Restores every type `backup-docker.sh` writes. The compose restore asks first and saves the current files to `/var/backups/restore-docker/` before it overwrites them. Without existing containers the service is derived from the default container name `<project>-<service>-<n>`. A PostgreSQL dump is only restored into an empty database (fresh volume), a volume only while no running container uses it. A volume archive is tested and extracted next to the target first; the current volume dir is kept as `<dir>.bak-<timestamp>`, not deleted. Compose files and project name come from the container labels when the project exists, so non-default compose file names work. GitLab: restore the `.gitlabconfig.tar.gz` (secrets) before the `.gitlabbackup.tar`; the script waits until GitLab is healthy. Wait limits: `RESTORE_TIMEOUT` (default 180 s), `RESTORE_GITLAB_TIMEOUT` (default 900 s). TimescaleDB: the image must have the same extension version as the dump (checked against the header, otherwise the restore stops and says which tag to pin); the restore runs between `timescaledb_pre_restore()` and `timescaledb_post_restore()`. Dumps made before 2026-10-13 have no header, the version is then not checked. |
| `backup-remoteserver.sh` | `<remote-ip> <remote-path>` | Backs up a remote path to a Proxmox Backup Server through an SSH reverse tunnel. Credentials in `/etc/backup-remoteserver.conf`. On the target it calls `pbs-remote-backup` through `sudo`, with the password on stdin. Where the wrapper is not installed yet, it falls back to the old `sudo env PBS_PASSWORD=… proxmox-backup-client` call and prints a deprecation warning. Setup and migration are described in the script header. |
| `pbs-remote-backup.sh` | `<archive>.pxar <path> <repository> <fingerprint>` | Wrapper for the **target** of `backup-remoteserver`, not linked by `link.sh`. Install it as `/usr/local/sbin/pbs-remote-backup` (`install -o root -g root -m 0755`) and allow only this one command: `sa_backup ALL=(root) NOPASSWD: /usr/local/sbin/pbs-remote-backup` in `/etc/sudoers.d/`. Validates every argument (archive name, existing absolute path, repository on `localhost` only, SHA-256 fingerprint); System directories (`/`, `/etc`, `/root`, `/boot`, `/usr`, `/var/lib`, …) are always refused. In `/etc/pbs-remote-backup.conf` `PBS_REMOTE_ALLOWED_PATHS` restricts the paths and `PBS_REMOTE_REPOSITORY`/`PBS_REMOTE_FINGERPRINT` pin the target; set them: otherwise the caller chooses repository and fingerprint, so a stolen backup key can send any other directory to a PBS of its own (the wrapper warns on every run until they are set). Reads the password from stdin (`PBS_PASSWORD_FD=0`). **Migration:** the old rule `/usr/bin/env PBS_PASSWORD=* PBS_FINGERPRINT=* /usr/bin/proxmox-backup-client *` lets the backup user run any command as root (sudoers `*` also matches spaces). Install the wrapper and the new rule, then delete the old rule. |

### Updates

| Script | Parameters | Description |
|---|---|---|
| `fix-apt-sources.sh` | `[--apply]` | Moves the official Debian/Ubuntu repositories into one deb822 file (`/etc/apt/sources.list.d/debian.sources` or `ubuntu.sources`) with `<release>`, `-updates` and `-security`, keeps the mirror, components and `-backports`/`-proposed-updates` in use, and takes security updates straight from `security.debian.org`/`security.ubuntu.com`. An entry counts as official only when its Release file says `Origin: Debian`/`Ubuntu` (hosts under `debian.org`/`ubuntu.com` when apt never fetched it); third-party repositories (Docker, Zabbix, Proxmox, PPAs, ...) stay untouched, also when they sit in `sources.list`. Official `deb-src` and CD-ROM entries are dropped. Without `--apply` it only shows the entries and the planned file. `--apply` backs up `/etc/apt` sources to `/var/backups/fix-apt-sources-<timestamp>/`, writes the change and runs `apt-get update`; new apt errors or a still missing `-security` suite restore the backup (errors that were there before are only reported). Linux Mint is only checked (mintsources manages it), openmediavault is refused (omv-salt writes the sources), Debian testing/sid has no security suite. |
| `fix-dockernet.sh` | `[--apply] [--all] [--pool <v4-cidr>] [--resume <dir>]` | Moves a Docker host to the standard address pool `172.16.0.0/16` (networks of `/24`) that `install-docker.sh` sets since 2026-11. The `install-docker.sh` of 2026-05 to 2026-10 derived the pool from the last octet of the host IP (`172.<octet>.0.0/16`), which outside 16-31 is public address space: Keycloak, ASP.NET forwarded headers or Traefik `trustedIPs` then treat container traffic as external. Without `--apply` it only shows the plan. The containers are kept (no compose down/up, so image tags, variables a pipeline exported at deploy time and stopped containers stay as they are); only the networks are recreated: `daemon.json` gets the new pool and `bip` (IPv6 pools and every other key stay) and dockerd restarts, then per network the containers on it are stopped, every endpoint (also of stopped containers) is disconnected, the network is created again with the same name, driver, options, labels (compose labels included, so `docker compose up` keeps using it), internal/attachable flags and IPv6 subnet, and every endpoint is reconnected with its aliases. Only what was running before is started again in three levels (no dependencies, compose `depends_on`, `network_mode: container:`/`service:`); before the next level starts, the containers of a level with a healthcheck get up to 3 min to turn healthy, as `depends_on: service_healthy` would. Migrated are bridge networks with a subnet outside RFC 1918; `--all` also moves private pools and networks outside the target. Reported but never migrated: networks of compose projects whose files pin a `subnet:`, networks with static endpoint IPv4 addresses, non-bridge drivers. Files in `/etc` and the compose directories that still name the old range (e.g. `trustedIPs`) are listed for a manual change. Refuses a target pool that overlaps a routed network. State and backup (`daemon.json`, networks, plan; no container environment) in `/var/backups/fix-dockernet-<timestamp>/`; an aborted run is finished with `--resume <dir>`. Takes `/run/lock/datacore-docker.lock`. A second run ends with "No change". |
| `update-docker.sh` | `{PROJECT} --auto={y,n,b}` | Updates one Compose project. `--auto` controls the restart: yes, no, or backup first; any other value is rejected, and at the prompt only `y` or `b` update (anything else aborts). Compose is called with the project name and the compose files from the container labels, so non-default file names work. Warns when the project directory has uncommitted or unpushed changes, and when it is behind its Git remote and should be pulled before the containers are updated. Git runs as the owner of the project directory (root would hit "dubious ownership"), and Git errors are shown instead of skipping the check silently. Also warns when an env file (`.env`, `.env.*`, `*.env`, templates excluded) is readable by group/others or tracked by Git. Checks for newer images with HEAD requests on the registry manifest, which Docker Hub does not count against its pull rate limit, and pulls only the services whose image changed; `up` then only touches the services that were running, so a stopped service or a finished one-shot container is not started. An image that cannot be checked (Docker Hub not reachable, pull of a private image failed) is listed and the run exits 1. A private Docker Hub repository is pulled when the host is logged in to Docker Hub. Images from private registries that refuse an anonymous token fall back to a `docker pull` with the host's credentials. A project with the label `datacore.update.ignore=true` on any container (e.g. a Komodo stack with Renovate-pinned versions) is skipped. |
| `update-docker-all.sh` | | Updates all running Compose projects with `--auto=y`, then prunes unused images. Waits up to 1 h for a running `backup-docker-all` (shared lock `/run/lock/datacore-docker.lock`). |
| `update-system.sh` | `[-y]` | Full `dist-upgrade` (on Docker hosts it first takes the lock `/run/lock/datacore-docker.lock`, waiting up to 1 h, so a Docker upgrade or the reboot never hits a running `backup-docker-all`/`update-docker-all`; warns when no `*-security` repository is configured and points to `fix-apt-sources`, runs `autoremove` first when `/boot` lacks room for one more kernel plus a second copy of its initrd (derived from the largest installed kernel, 300 MB if none is found) and stops if that is still not enough, finishes an interrupted `dpkg` run first, keeps locally modified conffiles, waits up to 10 min for the apt lock). A failed upgrade exits 1 without cleanup or reboot. On Docker hosts it restarts Docker when the upgrade removed Docker's firewall rules (an nftables/iptables upgrade restarts `nftables.service`, whose `flush ruleset` wipes them and cuts every container off from outbound connections). With `-y` reboots automatically when required; pending kernel updates are detected on Debian and Proxmox, a kernel pinned with `proxmox-boot-tool kernel pin` is respected. It reboots only once per target kernel (remembered in `/var/lib/datacore/update-system.reboot-target`): if the host still runs another kernel afterwards, it warns instead of rebooting every week. Also updates this collection. |
| `update-scripts.ps1` | `[-Force]` | Windows counterpart of `update-scripts.sh`, without git: asks GitHub for the commit at the tip of `main`, stops when the copy is already there (`-Force` mirrors anyway), downloads the ZIP of exactly that commit, removes the internet mark (`Unblock-File`, so `RemoteSigned` does not block the scripts) and mirrors it into its own directory with `robocopy /MIR`. Local changes and files no longer in the repository are removed; the commit is kept in `.commit`. A directory with other files and no `.commit` is refused, so a wrong location is never wiped. No signature check (no git for `verify-commit`). See [Windows Server](#windows-server). |
| `update-scripts.sh` | | Updates this collection: `git fetch origin main` (120 s timeout, on failure the repository stays as it is), then `git reset --hard` to exactly the fetched (and, if configured, verified) commit, so local changes are always discarded (it says so when there are any), and re-runs `link.sh`. Optionally verifies the commit signature first, see [Signed updates](#signed-updates). |

### Security

| Script | Parameters | Description |
|---|---|---|
| `check-cve.sh` | `[--fix] [--json]` | As root it first runs `update-scripts` and restarts with the new version. Checks the host against CVE-2026-98432 (IPv4 TCP use-after-free, remote root via a SYN with IP options): kernel patch status (fixed versions for Debian 12/13, Ubuntu (per kernel source package and release, also on derivatives like Linux Mint), the Proxmox 7.0 kernel and upstream stable; otherwise the CVE in the kernel changelog), IPv4-reachable TCP listeners, MPTCP listeners on the host and, as root, in Docker containers (Go >= 1.24 opens them by default), `net.mptcp.enabled`, `net.ipv4.tcp_migrate_req` and crash traces in the kernel log. `--fix` (not on a patched kernel) sets both sysctls to 0 in `/etc/sysctl.d/99-cve-2026-98432.conf` and loads an nftables table that drops IPv4 TCP with IP options, persisted by `cve-2026-98432-nft.service`; neither is vendor-confirmed, and the sysctl does not reach container network namespaces. On a patched kernel `--fix` prints the commands to remove the mitigation. Mitigation files from earlier versions (Copy Fail, Dirty Frag, Fragnesia, CIFSwitch) are only listed. `--json` produces machine-readable output. |

### Utilities

| Script | Parameters | Description |
|---|---|---|
| `show-lastreboot.sh` | | Prints the time of the last reboot. |
| `link.sh` | | Symlinks all scripts into `/usr/bin/`, skips missing ones and removes links into the collection whose script is gone. Run once after cloning; `update-scripts` re-runs it. |

## Data directories

| Directory | Used by | Contents |
|---|---|---|
| `logconfs/` | `install-log.sh`, `install-log.ps1` | Fluent Bit input configs: `linux.conf`, `docker.conf`, `proxmox.conf`, `unifi.conf`, `bmc.conf`, `truenas.conf` (Linux); `windows.conf`, `dc.conf`, `hmail.conf`, `ntlm.conf` (Windows). | |
| `pubkeys/` | `install-ssh.sh` | One SSH public key file per user, named `<username>.pub`. |
| `lib/` | `install-docker.sh`, `install-log.sh`, `install-mail.sh`, `install-mon.sh`, `install-ssh.sh`, `install-swap.sh` | `common.sh`: shared output helpers, the install log (`/var/log/datacore-install.log`, root-only since 2026-10-31) and `apt_update`. Sourced by the scripts' resolved path, so they need the whole checkout, not a single copied file. |

## Provisioning a new server

Order used for a fresh Debian 13 install:

```bash
install-ssh datacore --bantime 30m     # SSH hardening, sudo, fail2ban, keys
install-docker                          # only where containers run
install-dockeradminagent --core-ip <core-ip> --core-public-key <key>   # Komodo agent, Docker hosts only
install-mon dataCoreMonitor             # Zabbix agent; itpmonitor for ITP hosts
install-swap                            # swap file, size derived from RAM
install-mail --relay mail.geek.ch:587 --user serviceaccount@geek.ch --from <host>@geek.ch --root-to sysadmin@geek.ch --test <you>@geek.ch
install-log --host log.example.ch --docker
check-cve
```

## Signed updates

`update-scripts` (and with it the weekly `update-system -y`) runs whatever is
on `origin/main` as root. Signature verification is opt-in per host: as soon
as `gpg.ssh.allowedSignersFile` is set in the git config of the repository
(or the system/root git config), `update-scripts` runs
`git verify-commit origin/main` and leaves the repository unchanged when the
newest commit is not signed by a listed key. Without the setting it updates
unverified, as before.

Enable on a host:

```bash
# One line per trusted key: <email> <public key> (works for multi-key files)
sed 's/^/you@example.ch /' pubkeys/<username>.pub | sudo tee /etc/datacore-allowed-signers
sudo git -C /usr/bin/datacore/bash config gpg.ssh.allowedSignersFile /etc/datacore-allowed-signers
```

Sign commits with an SSH key (on the machine you commit from):

```bash
git config --global gpg.format ssh
git config --global user.signingkey ~/.ssh/id_ed25519.pub
git config --global commit.gpgsign true
```

Only the commit at the tip of `main` is checked; it covers the history
before it through the commit hashes. Merge on your own machine (signed), not
with the GitHub web UI: a web merge is signed with GitHub's key, which is not
in the allowed signers file, and the hosts stop updating until the next
signed commit. Enable the check on a host only after the tip of `main` is
signed.

## Cron

```bash
# Only required when uploading to a Proxmox Backup Server:
PBS_PASSWORD="..."
PBS_FINGERPRINT="..."

# m   h   dom mon dow   command
  03  03   *   *   *    backup-docker-all '/mnt/backup' 0 > /var/log/dataCoreBackupScript.log 2>&1
  03  05   *   *   03   update-system -y > /var/log/dataCoreUpdateScript.log
  43  05   *   *   03   update-docker-all > /var/log/dataCoreUpdateDockerScript.log
```

`backup-docker-all` (and `backup-docker` alone) prints a warning when `/mnt/backup` is not on a mounted
filesystem (it lies on `/`) and backs up to the local disk anyway; `2>&1` sends error
messages to the log as well.
