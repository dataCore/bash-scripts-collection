#!/bin/bash
# =======================================================================
# UPDATE DOCKER ALL SCRIPT for all Containers on a Server
# by dataCore
#
# iterates over all docker container and check if there is an update
#
#
# Usage: update-docker-all
#
# =======================================================================
# Errors go to stdout (the log) and, from cron, to stderr, which cron mails
error() {
    printf '%s\n' "$@"
    [ -t 1 ] || printf '%s\n' "$@" >&2
}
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
    error "❌ ${LOCKFILE} is still held by another backup/update run after 1 h. Aborting."
    exit 1
fi
# START scripts
update-scripts || error "⚠️  update-scripts failed, continuing with the current scripts."
# START script
echo "===============> UPDATE 🔄 DOCKER ALL SCRIPT"
HOSTNAME="$(hostname)"
echo "===============> Starting update-docker-all SCRIPT for: '${HOSTNAME}'"
# Set the language
export LANG="en_US.UTF-8"
# Load the Pathes
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# Fehlerbehandlung aktivieren
set -euo pipefail
trap 'error "❌ Error in Line $LINENO. Update Script canceled."; exit 1' ERR
# =======================================================================
# Straight from docker ps: no inspect per container, which fails (and
# under pipefail ended the whole run) when a container exits meanwhile
ALLPROJECTS=$(docker ps --format '{{.Label "com.docker.compose.project"}}' | { grep -v '^$' || true; } | sort -u)
### Do the stuff
# A failing project must not abort the remaining updates – collect failures
# and report them at the end with a non-zero exit code for monitoring.
FAILED_PROJECTS=()
for PROJECTNAME in $ALLPROJECTS; do
    # compose writes its normal progress to stderr: into the log, not a mail
    if ! update-docker "$PROJECTNAME" --auto=y 2>&1; then
        echo "❌ Update of project '${PROJECTNAME}' failed. Continuing with next project."
        FAILED_PROJECTS+=("$PROJECTNAME")
    fi
done
# A failed prune must not hide the list of failed projects below
docker image prune -f || echo "⚠️  docker image prune failed"
echo "Script to update all Docker Compose Projects completed"
# =======================================================================
echo "===============> End of update-docker-all SCRIPT for: '${HOSTNAME}' "
if [ "${#FAILED_PROJECTS[@]}" -gt 0 ]; then
    error "❌ Failed projects: ${FAILED_PROJECTS[*]}"
    exit 1
fi
