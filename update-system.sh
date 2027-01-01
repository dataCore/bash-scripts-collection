#!/bin/bash

# =======================================================================
# UPDATE SYSTEM SCRIPT to update the Linux System automaticly
# by dataCore
#
# Usage: update-system -y (optional: reboot automaticly)
# Example: update-system -y
#
# HISTORY
# 2024-04-15 Initial Version
# 2026-05-01 Fix reboot detection for Proxmox (proxmox-kernel-* package names)
# 2026-08-19 Fix "reboot: command not found" (sbin missing from PATH)
# 2026-10-19 Abort on a failed upgrade, keep local conffiles
# 2026-10-19 Respect a pinned kernel, reboot only once per target kernel
# 2026-10-30 Remove old kernels first when /boot runs out of space
# 2026-10-30 Warn when no *-security repository is configured
# 2026-11-11 Derive the /boot space requirement from the installed kernels
# 2026-12-05 Restart Docker when the upgrade wiped its firewall rules
# 2026-12-17 Errors also to stderr, so cron mails the reason of a failed run
#
# =======================================================================
# START script
# =======================================================================

# Errors go to stdout (the log) and to stderr: from cron, stdout is
# redirected to the log and stderr is what cron mails, so a failed run sends
# its reason. On a terminal, print once.
error() {
    printf '%s\n' "$@"
    [ -t 1 ] || printf '%s\n' "$@" >&2
}

# Check if the script is run as root
if [ "$EUID" -ne 0 ]; then
    echo "Please run this script with sudo or as root."
    exit 1
fi

# Check for -y flag to skip confirmation
AUTO_REBOOT=false
for arg in "$@"; do
    if [[ "$arg" == "-y" ]]; then
        AUTO_REBOOT=true
    fi
done

# Deactivate interactive menues
export DEBIAN_FRONTEND=noninteractive

# Make sure the sbin directories are in PATH. Started from cron, "su" or a
# sudo setup with a sanitized secure_path, /sbin and /usr/sbin can be missing
# and tools like "reboot" are not found.
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

# Reboot the machine, whatever the init system provides.
do_reboot() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl reboot
    elif command -v reboot >/dev/null 2>&1; then
        reboot
    else
        error "Error: no reboot command found. Please reboot manually."
        return 1
    fi
}

# --- reboot detection (begin) ---
# Kernel the last automatic reboot was meant to boot into
STATE_DIR="/var/lib/datacore"
REBOOT_STATE="$STATE_DIR/update-system.reboot-target"

# Kernel version as dpkg and uname name it, without the Proxmox suffix
normalize_kernel() {
    sed -E 's/(-pve-signed|-pve)$//'
}

# Newest installed kernel package
# Supports Debian (linux-image-*) and Proxmox (proxmox-kernel-*-pve-signed)
newest_kernel() {
    dpkg -l | grep '^ii' | awk '{print $2}' |
        grep -E '^(linux-image|proxmox-kernel)-[0-9]' |
        grep -v 'proxmox-kernel-helper' |
        sed -E 's/^(linux-image|proxmox-kernel)-//' |
        normalize_kernel |
        sort -V | tail -1
}

# Kernel pinned with "proxmox-boot-tool kernel pin"; a next-boot pin wins
pinned_kernel() {
    command -v proxmox-boot-tool >/dev/null 2>&1 || return 0
    proxmox-boot-tool kernel list 2>/dev/null | awk '
        /^Pinned kernel:/                   { section = "pin";  next }
        /[Pp]inned on next-boot:?[[:space:]]*$/ { section = "next"; next }
        /^[[:space:]]*$/                    { section = "";     next }
        section == "pin"  && pin == ""      { pin = $1 }
        section == "next" && nextboot == "" { nextboot = $1 }
        END { if (nextboot != "") print nextboot; else if (pin != "") print pin }
    ' | normalize_kernel
}

# Kernel the next boot is expected to run
target_kernel() {
    local pinned
    pinned="$(pinned_kernel)"
    if [ -n "$pinned" ]; then
        echo "$pinned"
    else
        newest_kernel
    fi
}

# Decide whether a reboot is due: sets REBOOT_REASON and KERNEL_TARGET,
# returns 0 when due. A kernel mismatch triggers one reboot per target
# kernel. If the host still runs another kernel after that reboot (boot
# default is not the newest kernel, GRUB_DEFAULT set by hand, ...), it
# warns instead of rebooting again every week.
reboot_due() {
    local running attempted=""
    running="$(uname -r | normalize_kernel)"
    KERNEL_TARGET="$(target_kernel)"
    REBOOT_REASON=""
    [ -f "$REBOOT_STATE" ] && attempted="$(cat "$REBOOT_STATE")"

    if [ -n "$KERNEL_TARGET" ] && [ "$running" != "$KERNEL_TARGET" ]; then
        if [ "$attempted" = "$KERNEL_TARGET" ]; then
            echo "[!] Warning: still running $(uname -r) after a reboot for $KERNEL_TARGET."
            echo "    Check the boot default (proxmox-boot-tool kernel list, GRUB_DEFAULT)."
            echo "    No further automatic reboot for this kernel (state: $REBOOT_STATE)."
        else
            REBOOT_REASON="running: $(uname -r) → target: $KERNEL_TARGET"
        fi
    elif [ -n "$attempted" ]; then
        # Target kernel is running: forget the attempt
        rm -f "$REBOOT_STATE"
    fi

    if [ -z "$REBOOT_REASON" ] && [ -f /var/run/reboot-required ]; then
        REBOOT_REASON="/var/run/reboot-required is present"
    fi
    [ -n "$REBOOT_REASON" ]
}

# Remember the target kernel if it is not running yet, then reboot
reboot_for_target() {
    if [ -n "$KERNEL_TARGET" ] && [ "$(uname -r | normalize_kernel)" != "$KERNEL_TARGET" ]; then
        mkdir -p "$STATE_DIR"
        echo "$KERNEL_TARGET" >"$REBOOT_STATE"
    fi
    if ! do_reboot; then
        # Not rebooted: forget the attempt, so the next run tries again
        rm -f "$REBOOT_STATE"
        error "Error: the reboot was refused or failed."
        exit 1
    fi
    # "systemctl reboot" returns at once. Stay alive until the shutdown ends
    # this script, so a waiting backup/update run does not get the lock now.
    sleep 600
    error "Error: still running 10 minutes after the reboot command."
    exit 1
}
# --- reboot detection (end) ---

# Update the script collection
update-scripts
rc=$?
if [ "$rc" -eq 0 ]; then
    echo "[✓] update-scripts finished (exit 0)."
else
    error "[!] Warning: update-scripts failed (exit $rc), continuing with the current scripts."
fi

# A full /boot breaks the initramfs of a new kernel halfway ("No space left
# on device") and leaves dpkg unconfigured. The cleanup below only runs after
# a successful upgrade, so remove old kernels first when /boot is low, and
# refuse to upgrade when there is still too little room.
# Room needed: the largest installed kernel set (vmlinuz, initrd.img,
# System.map, config of one version) plus its initrd once more, because
# update-initramfs writes <initrd>.new next to the old one before replacing
# it. 300 MB when no kernel is found in /boot. A fixed value would block
# hosts with a small separate /boot (e.g. 456 MB, two kernels installed).
boot_need_mb() {
    local dir="$1" k ver kset initrd need=0
    for k in "$dir"/vmlinuz-*; do
        [ -e "$k" ] || continue
        ver="${k#"$dir"/vmlinuz-}"
        kset=$(du -cm --apparent-size "$dir"/{vmlinuz,initrd.img,System.map,config}-"$ver" 2>/dev/null | awk 'END { print $1 }')
        initrd=$(du -m --apparent-size "$dir/initrd.img-$ver" 2>/dev/null | awk '{ print $1 }')
        [ $((${kset:-0} + ${initrd:-0})) -gt "$need" ] && need=$((${kset:-0} + ${initrd:-0}))
    done
    if [ "$need" -gt 0 ]; then echo "$need"; else echo 300; fi
}
BOOT_MIN_FREE_MB=$(boot_need_mb /boot)
boot_free_mb() {
    df -Pm /boot | awk 'NR == 2 { print $4 }'
}
if [ "$(boot_free_mb)" -lt "$BOOT_MIN_FREE_MB" ]; then
    echo "Only $(boot_free_mb) MB free on /boot, removing old kernels..."
    apt-get -o DPkg::Lock::Timeout=600 autoremove --purge -y
    if [ "$(boot_free_mb)" -lt "$BOOT_MIN_FREE_MB" ]; then
        error "Error: only $(boot_free_mb) MB free on /boot (need $BOOT_MIN_FREE_MB MB)." \
            "       Remove old kernels by hand (proxmox-boot-tool kernel list, dpkg -l '*kernel*')." \
            "       No upgrade, no reboot."
        exit 1
    fi
fi

# Finish an interrupted dpkg run first, otherwise apt-get refuses to work
# ("dpkg was interrupted"). Only when dpkg --audit reports something; keep
# local conffiles instead of prompting. dpkg has no lock timeout of its own
# and apt-get cannot do this step, so retry for up to 10 minutes while
# unattended-upgrades or another apt run holds the lock.
if [ -n "$(dpkg --audit)" ]; then
    echo "Finishing an interrupted dpkg run..."
    for attempt in $(seq 1 60); do
        if dpkg --force-confdef --force-confold --configure -a </dev/null; then
            break
        fi
        if [ "$attempt" -eq 60 ]; then
            error "Error: dpkg --configure -a failed for 10 minutes."
            exit 1
        fi
        sleep 10
    done
fi

# A Docker upgrade restarts dockerd and -y may reboot: neither must hit a
# running backup-docker-all (containers it stopped stay down) or
# update-docker-all. Same lock as those two; held until the script ends,
# so also through the reboot.
if command -v docker >/dev/null 2>&1; then
    exec 9>/run/lock/datacore-docker.lock
    if ! flock -w 3600 9; then
        error "Error: /run/lock/datacore-docker.lock still held by a backup/update run after 1 h. No upgrade, no reboot."
        exit 1
    fi
fi

# Start update
if ! apt-get -o DPkg::Lock::Timeout=600 update; then
    error "Error: apt-get update failed."
    exit 1
fi

# Without a <release>-security source a host only gets fixes with point
# releases, weeks late (zenoWeb01 had none since its install). Warn here
# and again at the end, so the warning is not lost in the apt output.
# Debian sid/testing has no security suite (Ubuntu also names "sid" in
# /etc/debian_version, but has one).
SECURITY_REPO_MISSING=false
if ! { grep -q '^ID=debian$' /etc/os-release && grep -q 'sid' /etc/debian_version; } 2>/dev/null &&
    ! apt-cache policy 2>/dev/null | grep -qE '[[:space:]][a-z]+-security/'; then
    SECURITY_REPO_MISSING=true
    echo "[!] Warning: no *-security repository configured, security updates are missing."
    echo "    Run 'fix-apt-sources' to see the fix, 'fix-apt-sources --apply' to apply it."
fi

# An upgrade of nftables (or iptables) restarts nftables.service, and the
# usual /etc/nftables.conf starts with "flush ruleset": Docker's NAT and
# forwarding rules are gone, containers lose all outbound connections while
# inbound traffic from a host-network proxy still works. dockerd recreates
# them only on its own restart. Count Docker's rules before the upgrade and
# compare afterwards.
docker_fw_rules() {
    { nft list ruleset 2>/dev/null || iptables-save 2>/dev/null; } | grep -ci docker
}
DOCKER_FW_BEFORE=0
DOCKER_FW_FAILED=false
if command -v docker >/dev/null 2>&1 && systemctl is-active --quiet docker; then
    DOCKER_FW_BEFORE=$(docker_fw_rules)
fi

# Install upgrades and kernel updates. Locally modified conffiles are kept
# instead of stopping at the prompt; a running apt (unattended-upgrades) is
# waited for instead of failing on the lock.
apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
    -o DPkg::Lock::Timeout=600 dist-upgrade -y
rc=$?
if [ "$rc" -ne 0 ]; then
    error "Error: apt-get dist-upgrade failed (exit $rc). No cleanup, no reboot."
    exit 1
fi

# Clean up unnecessary packages and cache
echo "Cleaning up..."
apt-get -o DPkg::Lock::Timeout=600 autoremove -y
apt-get clean -y

# Docker's firewall rules vanished during the upgrade (see above): restart
# dockerd so it recreates them. This restarts every container; the lock
# above keeps backup-docker-all and update-docker-all out of the way.
if [ "$DOCKER_FW_BEFORE" -gt 0 ] && [ "$(docker_fw_rules)" -eq 0 ]; then
    echo "[!] Docker firewall rules were removed during the upgrade (nftables restarted?). Restarting Docker..."
    if systemctl restart docker && [ "$(docker_fw_rules)" -gt 0 ]; then
        echo "[✓] Docker restarted, firewall rules restored."
    else
        error "Error: Docker firewall rules still missing, containers have no outbound network." \
            "       Check: systemctl status docker; nft list ruleset"
        DOCKER_FW_FAILED=true
    fi
fi

# Check if a reboot is required
if reboot_due; then
    if [ "$AUTO_REBOOT" = true ]; then
        echo "[✓] Reboot required: $REBOOT_REASON. Auto-confirm enabled. Rebooting now..."
        reboot_for_target
    else
        read -r -p "Reboot required: $REBOOT_REASON. Reboot now? (y/n): " answer
        if [ "$answer" = "y" ] || [ "$answer" = "Y" ]; then
            echo "[✓] Rebooting now..."
            reboot_for_target
        else
            echo "[i] Reboot skipped: $REBOOT_REASON"
        fi
    fi
fi

if [ "$SECURITY_REPO_MISSING" = true ]; then
    echo "[!] Warning: no *-security repository configured, security updates are missing."
    echo "    Fix: fix-apt-sources --apply"
fi

# Not before the reboot above: that one restores the rules as well
[ "$DOCKER_FW_FAILED" = true ] && exit 1

echo "[✓] All done."
