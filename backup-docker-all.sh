#!/bin/bash
# =======================================================================
# BACKUP DOCKER ALL SCRIPT for all Containers on a Server
# by dataCore
# inspired by https://github.com/alaub81/backup_docker_scripts/blob/main/backup-docker-volume.sh
#
# iterates over all docker container and backups each docker container with the corresponding 'docker-backup.sh'
#
# HISTORY
# 2024-04-15 Initial Version
# 2025-07-14 Redesign with generic backup scripts
# 2026-10-19 Refuses an unmounted BACKUPDIR, lock shared with update-docker-all,
#            PBS upload of this host's dir only, skip code 75
# 2026-10-26 backup-docker checks the mount itself; the check here stays so
#            an unmounted BACKUPDIR aborts once instead of failing every project
# 2026-11-30 Unmounted BACKUPDIR is only a warning, the backup goes on
#            (ALLOW_UNMOUNTED removed)
#
# Usage: backup-docker-all {BACKUPDIR} {BACKUPDURATIONDAYS} {PROXMOXBACKUP}
# Example: backup-docker-all '/mnt/backup' 2 'root@pam@192.168.1.100:Backup-HDD' > /var/log/itpbackupscript.log
#
# =======================================================================
# Check if the script is run as root
if [ "$EUID" -ne 0 ]; then
  echo "Please run this script with sudo or as root."
  exit 1
fi
# Backup and update runs must not overlap (an update recreating containers
# while their volumes are tarred): backup-docker-all and update-docker-all
# share this lock and wait up to 1 h for each other.
LOCKFILE=/run/lock/datacore-docker.lock
exec 9>"$LOCKFILE"
if ! flock -w 3600 9; then
    echo "❌ ${LOCKFILE} is still held by another backup/update run after 1 h. Aborting."
    exit 1
fi
# Update scripts
update-scripts
# START script
echo "===============> BACKUP 📦 DOCKER ALL SCRIPT"
HOSTNAME="$(hostname)"
echo "===============> Starting backup-docker-all SCRIPT for: '${HOSTNAME}'"
# Set the language
export LANG="en_US.UTF-8"
# Load the Pathes
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# Error handling
set -euo pipefail
trap 'echo -e "\n❌ Error in Line $LINENO. Backup Script canceled."; exit 1' ERR
# SET Variables
TIMESTAMP=$(date +"%Y%m%d_%H%M")
BACKUPDIR="${1:-"/mnt/backup"}"
BACKUPDURATIONDAYS=${2:-2}
# =======================================================================
# Print Variables
echo "HOSTNAME=${HOSTNAME}"
echo "CURRENTDATE=${TIMESTAMP}"
echo "BACKUPDIR=${BACKUPDIR}"
echo "BACKUPDURATIONDAYS=${BACKUPDURATIONDAYS}"
# An automount (x-systemd.automount) whose server is down stays "autofs": nothing
# can be written below it, so abort once instead of failing every project.
timeout 60 ls "$BACKUPDIR/" >/dev/null 2>&1 || true
if [ "$(findmnt -n -o FSTYPE -T "$BACKUPDIR" 2>/dev/null | tail -n 1)" == autofs ]; then
    echo "❌ '${BACKUPDIR}' is an automount that cannot be mounted (file server down?) – no backup possible. Aborting."
    exit 1
fi
# A missing CIFS/NFS mount fills the local disk: warn, but back up anyway.
# BACKUPDIR may be a subdir of a mount; it should just not live on the root fs.
BACKUPMOUNT=$(findmnt -n -o TARGET -T "$BACKUPDIR" 2>/dev/null || true)
if [ -z "$BACKUPMOUNT" ] || [ "$BACKUPMOUNT" == "/" ]; then
    echo "⚠️  Warning: '${BACKUPDIR}' is not on a mounted backup filesystem – writing to the local disk."
fi
# =======================================================================
# Straight from docker ps: no inspect per container, which fails (and
# under pipefail ended the whole run) when a job container exits meanwhile
ALLPROJECTS=$(docker ps --format '{{.Label "com.docker.compose.project"}}' | { grep -v '^$' || true; } | sort -u)
### Do the stuff
# A failing project must not abort the remaining backups – collect failures
# and report them at the end with a non-zero exit code for monitoring.
FAILED_PROJECTS=()
for PROJECTNAME in $ALLPROJECTS; do
    RC=0
    backup-docker "$PROJECTNAME" "$BACKUPDIR" "$BACKUPDURATIONDAYS" || RC=$?
    # 75 = skipped (EXIT_SKIPPED in backup-docker); 2 is a real error of tar etc.
    if [ "$RC" -eq 75 ]; then
        echo "⚠️  Project '${PROJECTNAME}' skipped (no running containers)."
    elif [ "$RC" -ne 0 ]; then
        echo "❌ Backup of project '${PROJECTNAME}' failed (exit $RC). Continuing with next project."
        FAILED_PROJECTS+=("$PROJECTNAME")
    fi
done
TIMESTAMP=$(date +"%Y%m%d_%H%M")
echo "$TIMESTAMP Backup for all Docker Compose Projects completed"
# =======================================================================
# OPTIONAL: UPLOAD TO PROXMOX BACKUP SERVER
# Check if PBS_REPOSITORY is provided as 3rd argument
PBS_REPO="${3:-}"

if [ -n "$PBS_REPO" ]; then
    START_PBS=$(date +%s)
    echo "🚀 Uploading to PBS: $HOSTNAME (All Projects)..."

    # PBS_PASSWORD and PBS_FINGERPRINT must be in the environment of the
    # cron job (crontab variables or an env file it sources): cron does not
    # read ~/.bashrc.

    # Archiv: hostname.pxar – only this host's dir: BACKUPDIR may be a share
    # that other hosts back up to as well. A failed upload is reported with
    # the failed projects below, not by the ERR trap before them.
    if proxmox-backup-client backup \
        "${HOSTNAME}.pxar:${BACKUPDIR}/${HOSTNAME}" \
        --repository "$PBS_REPO"; then
        END_PBS=$(date +%s)
        echo "✅ PBS upload completed in $((END_PBS - START_PBS))s"
    else
        echo "❌ PBS upload to ${PBS_REPO} failed"
        PBS_FAILED=1
    fi
fi
# =======================================================================
echo "===============> End of backup-docker-all SCRIPT for: '${HOSTNAME}' "
if [ "${#FAILED_PROJECTS[@]}" -gt 0 ]; then
    echo "❌ Failed projects: ${FAILED_PROJECTS[*]}"
fi
if [ "${#FAILED_PROJECTS[@]}" -gt 0 ] || [ "${PBS_FAILED:-0}" -eq 1 ]; then
    exit 1
fi
