#!/usr/bin/env bash
# =============================================================================
# install-backupmount.sh — dataCore backup share (CIFS automount)
# =============================================================================
# Usage: install-backupmount.sh --share <//server/share/path> --user <name> [options]
#   --share <unc>        CIFS share incl. subfolder; the folder must exist.
#                        IPv6 servers without brackets: //2a02:...::13/Backup/x
#   --user <name>        SMB account
#   --domain <name>      Domain of the account (optional)
#   --mountpoint <dir>   Default: /mnt/backup
#   -h, --help           Show this help
#
# Password: $SMB_PASSWORD, else the one stored for the same account (on a
# terminal: Enter keeps it), else a prompt. It is never taken as an argument.
#
# What this script does:
#   1. Install cifs-utils
#   2. Write /root/.smbBackupCredentials (root-only)
#   3. Create the mountpoint
#   4. Write the /etc/fstab line (systemd automount, mounted on first access)
#   5. Start the automount and test it: mount, write, delete
#
# The boot never waits for the share (nofail, automount). When the server
# cannot be reached yet (e.g. a static IPv6 address that is only active after
# the reboot), everything is set up and only the test is postponed: run the
# script again after the reboot. A server that answers but refuses the mount
# is an error.
#
# Idempotent: files are only written when their content differs. An fstab line
# of the same mountpoint is replaced (backup: /etc/fstab.bak-<timestamp>).
#
# Repository: https://github.com/dataCore/bash-scripts-collection
# =============================================================================

set -euo pipefail

# Output helpers, log and apt_update (lib/common.sh)
LOG_TAG="install-backupmount"
# shellcheck source=lib/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"

# --------------- Config -------------------------------------------------------
FSTAB="/etc/fstab"
CRED_FILE="/root/.smbBackupCredentials"

# --------------- Flags & State ------------------------------------------------
OPT_SHARE=""
OPT_USER=""
OPT_DOMAIN=""
OPT_MOUNTPOINT="/mnt/backup"
PASSWORD=""
SERVER=""

usage() {
    awk 'NR==1 {next} /^#/ {started=1; sub(/^# ?/, ""); print; next} started {exit}' "$0"
    exit "${1:-0}"
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --share|--user|--domain|--mountpoint)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || die "$1 needs a value (use --help)"
                case "$1" in
                    --share)      OPT_SHARE="${2%/}" ;;
                    --user)       OPT_USER="$2" ;;
                    --domain)     OPT_DOMAIN="$2" ;;
                    --mountpoint) OPT_MOUNTPOINT="${2%/}" ;;
                esac
                shift 2 ;;
            -h|--help) usage 0 ;;
            *) die "Unknown argument: $1 (use --help)" ;;
        esac
    done
    [[ -n "$OPT_SHARE" && -n "$OPT_USER" ]] || die "--share and --user are required (use --help)"
    # fstab separates its fields by blanks
    [[ "$OPT_SHARE" =~ ^//[^/[:space:]]+/[^[:space:]]+$ ]] \
        || die "--share ${OPT_SHARE}: expected //server/share[/path] without blanks"
    [[ "$OPT_MOUNTPOINT" =~ ^/[^[:space:]]+$ ]] || die "--mountpoint ${OPT_MOUNTPOINT}: expected an absolute path without blanks"
    SERVER="${OPT_SHARE#//}"
    SERVER="${SERVER%%/*}"
}

# A value of the credentials file
cred_value() {
    [[ -r "$CRED_FILE" ]] || return 0
    sed -n "s/^$1=//p" "$CRED_FILE" | head -1
}

get_password() {
    print_section "Credentials"
    local stored=""
    [[ "$(cred_value username)" != "$OPT_USER" ]] || stored=$(cred_value password)
    if [[ -n "${SMB_PASSWORD:-}" ]]; then
        PASSWORD="$SMB_PASSWORD"
        ok "Password: (from \$SMB_PASSWORD)"
    elif [[ -t 0 ]]; then
        read -r -s -p "  SMB password for ${OPT_USER}${stored:+ (Enter = keep stored)}: " PASSWORD
        echo ""
        [[ -n "$PASSWORD" ]] || PASSWORD="$stored"
    else
        PASSWORD="$stored"
        [[ -z "$stored" ]] || ok "Password: stored for ${OPT_USER} kept"
    fi
    [[ -n "$PASSWORD" ]] || die "No password: use \$SMB_PASSWORD or run it on a terminal"
}

step_package() {
    print_section "Package"
    if pkg_installed cifs-utils; then
        ok "cifs-utils already installed"
    else
        apt_update
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq cifs-utils >/dev/null
        ok "Installed: cifs-utils"
    fi
}

step_credentials() {
    local want tmp
    want="username=${OPT_USER}
password=${PASSWORD}"
    [[ -z "$OPT_DOMAIN" ]] || want+="
domain=${OPT_DOMAIN}"
    if [[ -f "$CRED_FILE" && "$(cat "$CRED_FILE")" == "$want" ]]; then
        chmod 600 "$CRED_FILE"
        ok "${CRED_FILE} already up to date"
        return 0
    fi
    tmp=$(mktemp "${CRED_FILE}.XXXXXX")   # mktemp creates it with mode 600
    printf '%s\n' "$want" > "$tmp"
    mv -f "$tmp" "$CRED_FILE"
    ok "Written: ${CRED_FILE} (chmod 600)"
}

# Is the share itself mounted? The automount alone shows up as autofs.
share_mounted() {
    findmnt -n -t cifs --mountpoint "$OPT_MOUNTPOINT" &>/dev/null
}

step_mountpoint() {
    print_section "Mountpoint"
    if findmnt -n --mountpoint "$OPT_MOUNTPOINT" &>/dev/null; then
        ok "${OPT_MOUNTPOINT} is already a mountpoint — directory left alone"
        return 0
    fi
    mkdir -p "$OPT_MOUNTPOINT"
    if [[ -n "$(ls -A "$OPT_MOUNTPOINT")" ]]; then
        warn "${OPT_MOUNTPOINT} holds local files — the mount will hide them, move them away"
        return 0
    fi
    ok "${OPT_MOUNTPOINT} created"
}

step_fstab() {
    print_section "Automount (fstab)"
    local opts line current backup tmp
    opts="credentials=${CRED_FILE},vers=3.1.1,iocharset=utf8,file_mode=0600,dir_mode=0700,nounix,ignorecase,rw"
    opts+=",nofail,_netdev,x-systemd.automount,x-systemd.idle-timeout=60,x-systemd.mount-timeout=30,echo_interval=60"
    line="${OPT_SHARE} ${OPT_MOUNTPOINT} cifs ${opts} 0 0"

    current=$(awk -v m="$OPT_MOUNTPOINT" '!/^[[:space:]]*#/ && $2 == m' "$FSTAB")
    if [[ "$current" == "$line" ]]; then
        ok "${FSTAB} already has ${OPT_MOUNTPOINT}"
    else
        backup="${FSTAB}.bak-$(date +%Y%m%d-%H%M%S)"
        cp -a "$FSTAB" "$backup"
        tmp=$(mktemp "${FSTAB}.XXXXXX")
        awk -v m="$OPT_MOUNTPOINT" '/^[[:space:]]*#/ || $2 != m' "$FSTAB" > "$tmp"
        printf '%s\n' "$line" >> "$tmp"
        chmod 644 "$tmp"
        mv -f "$tmp" "$FSTAB"
        [[ -z "$current" ]] || warn "Replaced the old ${OPT_MOUNTPOINT} line (backup: ${backup})"
        ok "${FSTAB}: ${OPT_SHARE} on ${OPT_MOUNTPOINT}"
    fi

    local unit
    unit=$(systemd-escape --path --suffix=automount "$OPT_MOUNTPOINT")
    systemctl daemon-reload
    if [[ -n "$current" && "$current" != "$line" ]]; then
        # Drop the old mount so the new options and share take effect
        systemctl stop "$unit" "${unit%.automount}.mount" 2>/dev/null || true
    fi
    if share_mounted && ! systemctl is-active --quiet "$unit"; then
        ok "${OPT_MOUNTPOINT} is mounted — the automount takes over at the next boot"
    else
        systemctl start "$unit"
        ok "Automount active: ${unit}"
    fi
}

server_reachable() {
    # shellcheck disable=SC2016  # expanded by the inner bash
    timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/445"' _ "$SERVER" 2>/dev/null
}

step_test() {
    print_section "Test"
    if ! share_mounted && ! server_reachable; then
        warn "${SERVER} does not answer on port 445 — set up, but NOT tested"
        info "After the reboot (static address active) run install-backupmount again, or:"
        cmd "ls ${OPT_MOUNTPOINT} && findmnt -t cifs ${OPT_MOUNTPOINT}"
        return 0
    fi
    # The first access triggers the mount
    ls "$OPT_MOUNTPOINT" &>/dev/null || true
    if ! share_mounted; then
        err "The server answers, but the mount failed. Usual causes: folder missing on the share, wrong password, no permission"
        die "Details: journalctl -b -u '$(systemd-escape --path --suffix=mount "$OPT_MOUNTPOINT")'; dmesg | grep -i cifs"
    fi
    local probe
    probe=$(mktemp "${OPT_MOUNTPOINT}/.install-backupmount.XXXXXX" 2>/dev/null) \
        || die "${OPT_SHARE} is mounted but not writable for ${OPT_USER}"
    rm -f "$probe"
    ok "${OPT_SHARE} mounted and writable"
}

main() {
    parse_args "$@"
    [[ "$EUID" -eq 0 ]] || die "This script must be run as root."
    ! systemd-detect-virt -cq 2>/dev/null \
        || die "This is a container — mount the share on the host and pass it in as a bind mount"
    log_init

    print_header "dataCore — Backup Share (CIFS)"
    get_password
    step_package
    step_credentials
    step_mountpoint
    step_fstab
    step_test
    echo ""
}

[[ "${BASH_SOURCE[0]}" != "$0" ]] || main "$@"
