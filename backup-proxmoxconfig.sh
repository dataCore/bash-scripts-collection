#!/bin/bash
# =======================================================================
# BACKUP PROXMOX HOST CONFIGURATION SCRIPT (works on any Debian host)
# by dataCore
#
# Writes one tar.gz of the host configuration: /etc (on a Proxmox VE node
# including the pmxcfs mount /etc/pve), root's SSH keys, crontabs,
# /usr/local/{bin,sbin,etc}, on Proxmox VE a consistent copy of the cluster
# database /var/lib/pve-cluster/config.db, plus an _info/ directory with
# command output that helps to rebuild the host (packages, disks, network,
# LVM/ZFS, pveversion, pvecm, storcli). Optionally a copy goes to a second
# host over SSH, for a host whose backup share lives on the host itself.
#
# The archive holds secrets (/etc/shadow, SSH host keys, /etc/pve/priv,
# corosync authkey): it is written with umask 077, and nothing of its content
# is printed (a log shipper may read the cron log).
# On a CIFS share umask 077 has no effect: owner and modes come from the
# mount options (uid=, file_mode=) and access from the share's ACL. Restrict
# the target folder on the file server to the backup account.
#
# HISTORY
# 2026-12-14 Initial Version
#
# Usage:   backup-proxmoxconfig [--dir <BACKUPDIR>] [--days <N>] [--copy-to <[user@]host:/dir>]
# Example: backup-proxmoxconfig --dir /mnt/backup --days 30 > /var/log/dataCoreBackupProxmoxconfig.log 2>&1
#
# Defaults come from /etc/backup-proxmoxconfig.conf (optional, root-owned),
# options on the command line win:
#   BACKUP_DIR="/mnt/backup"          # archive goes to BACKUP_DIR/<hostname>/
#   BACKUP_DAYS=30                    # delete older archives, the newest stays
#   COPY_TO="root@peer:/var/backups/proxmoxconfig"   # empty = no copy
#   EXTRA_PATHS="/opt/app/config"     # more absolute paths, space separated
#   EXCLUDE_PATHS="/etc/big-dir"      # absolute paths to leave out
#
# Exit codes: 0  archive written (and copied, if asked)
#             1  error, or the archive landed on the root filesystem because
#                BACKUP_DIR is not mounted, or the copy failed
# =======================================================================

export LANG="C.UTF-8"
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

if [ "$EUID" -ne 0 ]; then
    echo "❌  Run as root!"
    exit 1
fi

set -euo pipefail
umask 077

CONFIG_FILE="/etc/backup-proxmoxconfig.conf"
LOCKFILE="/run/lock/backup-proxmoxconfig.lock"

BACKUP_DIR="/mnt/backup"
BACKUP_DAYS=30
COPY_TO=""
EXTRA_PATHS=""
EXCLUDE_PATHS=""

if [ -f "$CONFIG_FILE" ]; then
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
fi

usage() {
    sed -n '/^# Usage:/,/^# Exit codes:/p' "$0" | sed 's/^# \{0,1\}//' | sed '$d'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dir)     BACKUP_DIR="${2:?--dir needs a value}"; shift 2 ;;
        --days)    BACKUP_DAYS="${2:?--days needs a value}"; shift 2 ;;
        --copy-to) COPY_TO="${2:?--copy-to needs a value}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "❌  Unknown option: $1"; usage; exit 1 ;;
    esac
done

if ! [[ "$BACKUP_DAYS" =~ ^[0-9]+$ ]]; then
    echo "❌  --days must be a number: $BACKUP_DAYS"
    exit 1
fi
case "$BACKUP_DIR" in
    /*) ;;
    *) echo "❌  --dir must be an absolute path: $BACKUP_DIR"; exit 1 ;;
esac
if [ -n "$COPY_TO" ] && ! [[ "$COPY_TO" =~ ^([A-Za-z0-9._-]+@)?[A-Za-z0-9.:_-]+:/[A-Za-z0-9._/-]+$ ]]; then
    echo "❌  --copy-to must look like [user@]host:/absolute/dir (no spaces): $COPY_TO"
    exit 1
fi

exec 9>"$LOCKFILE"
if ! flock -n 9; then
    echo "❌  Another backup-proxmoxconfig is running ($LOCKFILE)"
    exit 1
fi

HOST="$(hostname -s)"
STAMP="$(date '+%Y%m%d-%H%M%S')"
NAME="${HOST}-proxmoxconfig-${STAMP}.tar.gz"
TARGET_DIR="${BACKUP_DIR%/}/${HOST}"
RC=0

WORKDIR="$(mktemp -d /tmp/backup-proxmoxconfig.XXXXXX)"
trap 'rm -rf "$WORKDIR"; rm -f "${TARGET_DIR}/.${NAME}.part"' EXIT

echo "=== backup-proxmoxconfig on ${HOST} — $(date '+%Y-%m-%d %H:%M:%S') ==="

# --- TARGET ---
# Share not writable (automount with the file server down): with --copy-to the
# second copy is still worth it, so build the archive in the work directory.
if ! mkdir -p "$TARGET_DIR" || ! [ -w "$TARGET_DIR" ]; then
    if [ -z "$COPY_TO" ]; then
        echo "❌  ${TARGET_DIR} is not writable"
        exit 1
    fi
    echo "❌  ${TARGET_DIR} is not writable — only the copy to ${COPY_TO} is made"
    RC=1
    TARGET_DIR="${WORKDIR}/_archive"
    mkdir -p "$TARGET_DIR"
fi
mnt="$(findmnt -n -o TARGET --target "$TARGET_DIR" 2>/dev/null || echo /)"
if [ "$mnt" = "/" ] && [ "$RC" -eq 0 ]; then
    echo "⚠️  ${TARGET_DIR} is on the root filesystem (share not mounted?) — writing there anyway"
    RC=1
fi

# --- INFO: command output for a rebuild ---
INFO="${WORKDIR}/_info"
mkdir -p "$INFO"

# Usage: capture <file> <command> [args...] — a missing tool or a failing
# command is noted in the file, it does not stop the backup.
capture() {
    local file="$1"
    shift
    command -v "$1" >/dev/null 2>&1 || return 0
    if ! "$@" >"${INFO}/${file}" 2>&1; then
        echo "(command exited non-zero: $*)" >>"${INFO}/${file}"
    fi
}

capture uname.txt          uname -a
capture os-release.txt     cat /etc/os-release
capture dpkg-selections.txt dpkg --get-selections
capture apt-manual.txt     apt-mark showmanual
capture ip-addr.txt        ip addr
capture ip-route.txt       ip route
capture ip6-route.txt      ip -6 route
capture lsblk.txt          lsblk -o NAME,SIZE,TYPE,FSTYPE,UUID,MOUNTPOINTS,MODEL,SERIAL
capture df.txt             df -hT
capture findmnt.txt        findmnt
capture blkid.txt          blkid
capture pvs.txt            pvs
capture vgs.txt            vgs
capture lvs.txt            lvs -a
capture zpool-status.txt   zpool status
capture zfs-list.txt       zfs list
capture systemctl-enabled.txt systemctl list-unit-files --state=enabled
capture timers.txt         systemctl list-timers --all
capture pveversion.txt     pveversion -v
capture pvecm-status.txt   pvecm status
capture pvecm-nodes.txt    pvecm nodes
capture boot-tool.txt      proxmox-boot-tool status
for storcli in /opt/MegaRAID/storcli/storcli64 "$(command -v storcli64 || true)"; do
    if [ -n "$storcli" ] && [ -x "$storcli" ]; then
        capture storcli-c0.txt "$storcli" /c0 show all
        capture storcli-pds.txt "$storcli" /c0/eall/sall show all
        break
    fi
done

# --- PROXMOX VE: cluster database ---
# /etc/pve is only the FUSE view of this database. A file copy of a database
# that pmxcfs is writing can be torn; sqlite3 .backup takes a consistent copy.
PVE_DB="/var/lib/pve-cluster/config.db"
if [ -f "$PVE_DB" ]; then
    mkdir -p "${WORKDIR}/pve-cluster"
    if command -v sqlite3 >/dev/null 2>&1; then
        if sqlite3 "$PVE_DB" ".backup '${WORKDIR}/pve-cluster/config.db'"; then
            echo "✅  Proxmox cluster database copied (sqlite3 .backup)"
        else
            echo "⚠️  sqlite3 .backup of ${PVE_DB} failed — /etc/pve is still in the archive"
            RC=1
        fi
    else
        cp -p "$PVE_DB" "${WORKDIR}/pve-cluster/config.db"
        echo "⚠️  sqlite3 not installed: ${PVE_DB} copied as a file (may be inconsistent; apt install sqlite3)"
    fi
fi

# --- PATHS ---
paths=()
for p in /etc /root/.ssh /var/spool/cron /usr/local/bin /usr/local/sbin /usr/local/etc $EXTRA_PATHS; do
    case "$p" in
        /*) ;;
        *) echo "⚠️  Skipped non-absolute path: $p"; RC=1; continue ;;
    esac
    if [ -e "$p" ]; then
        paths+=("${p#/}")
    fi
done

excludes=(--exclude='etc/pve/.rrd' --exclude='etc/pve/.clusterlog')
for p in $EXCLUDE_PATHS; do
    excludes+=(--exclude="${p#/}")
done

# --- ARCHIVE ---
# No --one-file-system: /etc/pve is a FUSE mount below /etc and must be in.
part="${TARGET_DIR}/.${NAME}.part"
extra=(_info)
[ -d "${WORKDIR}/pve-cluster" ] && extra+=(pve-cluster)
set +e
tar -czf "$part" "${excludes[@]}" --warning=no-file-ignored \
    -C / "${paths[@]}" \
    -C "$WORKDIR" "${extra[@]}"
tar_rc=$?
set -e
if [ "$tar_rc" -ge 2 ]; then
    echo "❌  tar failed (exit ${tar_rc})"
    exit 1
elif [ "$tar_rc" -eq 1 ]; then
    echo "⚠️  tar: some files changed while being read (exit 1) — archive kept"
fi
if ! gzip -t "$part"; then
    echo "❌  Archive is corrupt: ${part}"
    exit 1
fi
mv "$part" "${TARGET_DIR}/${NAME}"
echo "✅  ${TARGET_DIR}/${NAME} ($(du -h "${TARGET_DIR}/${NAME}" | cut -f1))"

# --- CLEANUP: older than BACKUP_DAYS, the newest archive always stays ---
newest="$(find "$TARGET_DIR" -maxdepth 1 -type f -name "${HOST}-proxmoxconfig-*.tar.gz" -printf '%T@ %p\n' \
    | sort -n | tail -n 1 | cut -d' ' -f2-)"
deleted=0
while IFS= read -r -d '' f; do
    [ "$f" = "$newest" ] && continue
    rm -f "$f"
    deleted=$((deleted + 1))
done < <(find "$TARGET_DIR" -maxdepth 1 -type f -name "${HOST}-proxmoxconfig-*.tar.gz" -mtime +"$BACKUP_DAYS" -print0)
echo "🧹  Removed ${deleted} archive(s) older than ${BACKUP_DAYS} days"

# --- COPY TO A SECOND HOST ---
if [ -n "$COPY_TO" ]; then
    remote_host="${COPY_TO%%:/*}"
    remote_dir="/${COPY_TO#*:/}"
    remote_dir="${remote_dir%/}/${HOST}"
    ssh_opts=(-o BatchMode=yes -o ConnectTimeout=15 -o LogLevel=ERROR)  # ERROR: no pre-auth banner in the log
    # The remote shell gets only validated values (host name, digits, a path
    # without spaces or quotes), see the checks above; expanding them here,
    # on the client side, is intended.
    # shellcheck disable=SC2029
    if ssh "${ssh_opts[@]}" "$remote_host" "umask 077 && mkdir -p '${remote_dir}'" \
        && scp -q "${ssh_opts[@]}" -p "${TARGET_DIR}/${NAME}" "${remote_host}:${remote_dir}/.${NAME}.part" \
        && ssh "${ssh_opts[@]}" "$remote_host" \
            "mv '${remote_dir}/.${NAME}.part' '${remote_dir}/${NAME}' && cd '${remote_dir}' && \
             find . -maxdepth 1 -type f -name '${HOST}-proxmoxconfig-*.tar.gz' -mtime +${BACKUP_DAYS} ! -name '${NAME}' -delete"; then
        echo "✅  Copied to ${remote_host}:${remote_dir}/${NAME}"
    else
        echo "❌  Copy to ${COPY_TO} failed"
        RC=1
    fi
fi

echo "=== done (exit ${RC}) ==="
exit "$RC"
