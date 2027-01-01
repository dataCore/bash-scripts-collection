#!/usr/bin/env bash
# =============================================================================
# install-linux.sh — dataCore setup of a new Debian/Ubuntu server
# =============================================================================
# Usage: install-linux.sh [--profile <name>]
#   --profile <name>  Site profile from profiles/<name>.conf (geek, itp);
#                     without it the site is asked
#   -h, --help        Show this help
#
# Asks everything first (site, FQDN, role, hosts, passwords), shows the plan
# and runs it after one confirmation — no further questions, except the one
# of install-ssh before it hardens sshd:
#    1. install-ssh            SSH hardening, admin user, sudo, base tools (incl. jq)
#    2. Base                   hostname + /etc/hosts, guest agent (QEMU/Hyper-V),
#                              vim defaults (/etc/vim/vimrc.local), Swiss
#                              German console keyboard
#    3. install-swap           swap file sized from RAM
#    4. install-mail           postfix satellite + test mail to root-to;
#                              skipped when the relay is answered with "-"
#                              (host without access to it, e.g. VLAN 40)
#    5. install-docker         Docker hosts only
#    6. install-dockeradminagent   Docker hosts with Komodo only
#    7. install-mon            Zabbix agent 2 (PSK repeated in the summary);
#                              after Docker, to join the docker group
#    8. install-log            Fluent Bit → OpenObserve (--docker on Docker hosts)
#    9. install-backupmount    Docker hosts with a backup share only: CIFS
#                              automount for backup-docker-all
#   10. Cron                   root crontab: update-system, on Docker hosts
#                              backup-docker-all (and update-docker-all where
#                              the profile has a schedule for it)
#   11. install-network        static IPv4 (optional IPv6) + resolv.conf,
#                              Debian/ifupdown only; active after the reboot
# Then a summary per step and the question to reboot.
#
# A failed install-ssh stops the run; any other failed step is reported and
# the rest goes on (exit code 1 at the end). Every step is idempotent: run it
# again to finish a host.
#
# Defaults come from the site profile, the answers of the last run from
# /etc/datacore-install.conf (root-only, never a password). Passwords (SMTP,
# OpenObserve, backup share) are asked on every run and given to the one script that needs
# them in its environment; Enter keeps the one already stored on the host.
# In containers (LXC) swap, network, hostname and guest agent are skipped.
#
# Interactive only: it needs a terminal.
#
# Repository: https://github.com/dataCore/bash-scripts-collection
# =============================================================================

set -euo pipefail

# Output helpers, log and the ifupdown parser (lib/common.sh)
LOG_TAG="install-linux"
DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
# shellcheck source=lib/common.sh
source "${DIR}/lib/common.sh"

# --------------- Config -------------------------------------------------------
STATE_FILE="/etc/datacore-install.conf"
PROFILE_DIR="${DIR}/profiles"
VIMRC_LOCAL="/etc/vim/vimrc.local"
KEYBOARD_FILE="/etc/default/keyboard"
CLOUD_HOSTNAME="/etc/cloud/cloud.cfg.d/99-datacore-hostname.cfg"

# --------------- Profile defaults (a profile overrides them) ------------------
P_NAME="" P_ADMIN_USER="" P_BANTIME="10m" P_DOMAIN="" P_DNS="" P_MONITOR=""
P_MAIL_RELAY="" P_MAIL_USER="" P_MAIL_DOMAIN="" P_MAIL_ROOT_TO=""
P_LOG_HOST="" P_LOG_USER="" P_LOG_ORG="default"
P_KOMODO="n" P_KOMODO_CORE_IP="" P_KOMODO_KEY="" P_BACKUP_TARGET=""
P_BACKUP_SHARE="" P_BACKUP_USER="" P_BACKUP_DOMAIN="" P_IPV6_PREFIX=""
P_CRON_UPDATE="" P_CRON_UPDATE_LOG="" P_CRON_DOCKER_UPDATE="" P_CRON_DOCKER_UPDATE_LOG=""
P_CRON_BACKUP="" P_CRON_BACKUP_LOG=""

# --------------- Answers (saved to STATE_FILE, never a password) --------------
S_PROFILE="" S_FQDN="" S_ADMIN_USER="" S_DOCKER="n" S_KOMODO="" S_KOMODO_CORE_IP=""
S_KOMODO_KEY="" S_BACKUP_TARGET="" S_BACKUP_SHARE="" S_BACKUP_USER="" S_MONITOR="" S_MAIL_RELAY="" S_MAIL_USER=""
S_MAIL_FROM="" S_MAIL_ROOT_TO="" S_LOG_HOST="" S_LOG_USER="" S_LOG_ORG=""
S_NET="" S_NET_IFACE="" S_NET_ADDR="" S_NET_GW="" S_NET_DNS="" S_NET_SEARCH=""
S_NET6="" S_NET_ADDR6="" S_NET_GW6=""
STATE_KEYS=(S_PROFILE S_FQDN S_ADMIN_USER S_DOCKER S_KOMODO S_KOMODO_CORE_IP
    S_KOMODO_KEY S_BACKUP_TARGET S_BACKUP_SHARE S_BACKUP_USER S_MONITOR S_MAIL_RELAY S_MAIL_USER S_MAIL_FROM
    S_MAIL_ROOT_TO S_LOG_HOST S_LOG_USER S_LOG_ORG S_NET S_NET_IFACE S_NET_ADDR
    S_NET_GW S_NET_DNS S_NET_SEARCH S_NET6 S_NET_ADDR6 S_NET_GW6)

# --------------- Run state ----------------------------------------------------
OPT_PROFILE=""
STATE_PROFILE=""        # profile of the saved answers
IN_CONTAINER=false
OS_ID=""
NET_POSSIBLE=false      # Debian with ifupdown, not a container
KOMODO_CONFIGURED=false # periphery config exists: the agent is only updated
SMTP_PW=""              # secrets: only ever in these variables
O2_PW=""
SMB_PW=""
STEP_NAMES=()
STEP_RESULTS=()
FAILED=0

usage() {
    awk 'NR==1 {next} /^#/ {started=1; sub(/^# ?/, ""); print; next} started {exit}' "$0"
    exit "${1:-0}"
}

# =============================================================================
# Prompts
# =============================================================================

# ask <var> <question> <default>: Enter takes the default, "-" clears it
ask() {
    local __answer=""
    read -r -p "  $2${3:+ [$3]}: " __answer || die "Input closed — aborted"
    [[ -n "$__answer" ]] || __answer="$3"
    [[ "$__answer" != "-" ]] || __answer=""
    printf -v "$1" '%s' "$__answer"
}

# ask_req: like ask, but an empty answer is asked again
ask_req() {
    while true; do
        ask "$@"
        [[ -n "${!1}" ]] && return 0
        warn "A value is needed"
    done
}

# yesno <var> <question> <default y|n>: stores y or n
yesno() {
    local __answer="" __hint="[y/N]"
    [[ "$3" == y ]] && __hint="[Y/n]"
    read -r -p "  $2 ${__hint}: " __answer || die "Input closed — aborted"
    [[ -n "$__answer" ]] || __answer="$3"
    if [[ "$__answer" =~ ^[yYjJ] ]]; then printf -v "$1" y; else printf -v "$1" n; fi
}

# ask_secret <var> <question> <stored true|false>: never echoed, never logged.
# Asked once: these are existing passwords, and the steps test them.
ask_secret() {
    local __pw=""
    while true; do
        read -r -s -p "  $2$($3 && echo " (Enter = keep stored)"): " __pw || die "Input closed — aborted"
        echo ""
        [[ -z "$__pw" ]] || break
        ! $3 || break
        warn "A password is needed"
    done
    printf -v "$1" '%s' "$__pw"
}

# =============================================================================
# Detection
# =============================================================================

detect_system() {
    [[ -f /etc/os-release ]] || die "Cannot detect the OS: /etc/os-release not found"
    # shellcheck source=/dev/null
    OS_ID=$(. /etc/os-release && echo "${ID:-unknown}")
    local like
    like=$(. /etc/os-release && echo "${ID_LIKE:-}")
    case "$OS_ID" in
        debian|ubuntu) ;;
        *) [[ "$like" == *debian* ]] || die "Unsupported OS '${OS_ID}' — Debian and Ubuntu only" ;;
    esac
    systemd-detect-virt -cq 2>/dev/null && IN_CONTAINER=true
    if ! $IN_CONTAINER && [[ "$OS_ID" != ubuntu && -f /etc/network/interfaces ]] && pkg_installed ifupdown; then
        NET_POSSIBLE=true
    fi
    [[ -f /etc/komodo/periphery.config.toml ]] && KOMODO_CONFIGURED=true
    return 0
}

load_profile() {
    local f="${PROFILE_DIR}/$1.conf"
    [[ -f "$f" ]] || die "No profile '$1' (${f})"
    # shellcheck source=/dev/null
    source "$f"
}

load_state() {
    [[ -r "$STATE_FILE" ]] || return 0
    local line key value
    # Only our keys, read as data — the file is never executed
    while IFS= read -r line; do
        key="${line%%=*}"
        value="${line#*=}"
        [[ "$line" == *=* && " ${STATE_KEYS[*]} " == *" ${key} "* ]] || continue
        printf -v "$key" '%s' "$(printf '%s' "$value" | sed 's/\\\(.\)/\1/g')"
    done < "$STATE_FILE"
    STATE_PROFILE="$S_PROFILE"
}

save_state() {
    local key tmp
    tmp=$(mktemp "${STATE_FILE}.XXXXXX")
    chmod 600 "$tmp"
    {
        echo "# install-linux answers of $(date '+%Y-%m-%d %H:%M:%S') — no passwords"
        for key in "${STATE_KEYS[@]}"; do
            printf '%s=%s\n' "$key" "$(printf '%s' "${!key}" | sed 's/[\\]/\\&/g')"
        done
    } > "$tmp"
    mv -f "$tmp" "$STATE_FILE"
}

# Stored secrets, so Enter can keep them
mail_pw_stored() {
    local cred
    [[ -r /etc/postfix/sasl_passwd ]] || return 1
    read -r _ cred < <(grep -vE '^[[:space:]]*(#|$)' /etc/postfix/sasl_passwd | head -1) || return 1
    [[ "${cred%%:*}" == "$S_MAIL_USER" && -n "${cred#*:}" ]]
}

smb_pw_stored() {
    grep -qxF "username=${S_BACKUP_USER}" /root/.smbBackupCredentials 2>/dev/null \
        && grep -qE '^password=.+' /root/.smbBackupCredentials
}

log_pw_stored() {
    [[ -r /etc/fluent-bit/datacore.env ]] || return 1
    grep -qxF "o2_user=\"${S_LOG_USER}\"" /etc/fluent-bit/datacore.env \
        && grep -qE '^o2_passwd=".+"$' /etc/fluent-bit/datacore.env
}

# =============================================================================
# Questions
# =============================================================================

ask_all() {
    print_section "Site"
    local profiles=() p
    for p in "${PROFILE_DIR}"/*.conf; do profiles+=("$(basename "$p" .conf)"); done
    [[ ${#profiles[@]} -gt 0 ]] || die "No profiles in ${PROFILE_DIR}"
    if [[ -n "$OPT_PROFILE" ]]; then
        S_PROFILE="$OPT_PROFILE"
    else
        info "Profiles: ${profiles[*]}"
        ask_req S_PROFILE "Site profile" "${S_PROFILE:-${profiles[0]}}"
    fi
    load_profile "$S_PROFILE"
    ok "Profile: ${S_PROFILE} — ${P_NAME}"
    # Saved answers of another site are no defaults for this one
    if [[ -n "$STATE_PROFILE" && "$STATE_PROFILE" != "$S_PROFILE" ]]; then
        local key
        for key in "${STATE_KEYS[@]}"; do
            [[ "$key" == S_PROFILE || "$key" == S_FQDN ]] || printf -v "$key" '%s' ""
        done
        STATE_PROFILE=""
        info "Saved answers are for another site — using the ${S_PROFILE} defaults"
    fi

    print_section "Host"
    local short fqdn_now
    short=$(hostname -s)
    fqdn_now=$(hostname -f 2>/dev/null || true)
    [[ "$fqdn_now" == *.* ]] || fqdn_now="${short}${P_DOMAIN:+.${P_DOMAIN}}"
    # A cloned VM carries the answers of its template: they win on Enter
    if [[ -n "$S_FQDN" && "${S_FQDN%%.*}" != "$short" ]]; then
        warn "Saved answers are for ${S_FQDN}, this host is ${short} — check name and address before you press Enter"
    fi
    while true; do
        ask_req S_FQDN "FQDN" "${S_FQDN:-$fqdn_now}"
        [[ "$S_FQDN" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)+$ ]] && break
        warn "Not a valid FQDN (host.domain)"
    done
    while true; do
        ask_req S_ADMIN_USER "Admin user (SSH key from pubkeys/)" "${S_ADMIN_USER:-$P_ADMIN_USER}"
        if [[ ! -s "${DIR}/pubkeys/${S_ADMIN_USER}.pub" ]]; then
            warn "No ${DIR}/pubkeys/${S_ADMIN_USER}.pub — install-ssh needs it"
        elif ! id "$S_ADMIN_USER" &>/dev/null; then
            warn "No user ${S_ADMIN_USER} on this host — create it on another console first: adduser ${S_ADMIN_USER}"
        else
            break
        fi
    done

    print_section "Role"
    yesno S_DOCKER "Docker host?" "${S_DOCKER:-n}"
    if [[ "$S_DOCKER" == y ]]; then
        if $KOMODO_CONFIGURED; then
            S_KOMODO=y
            ok "Komodo agent already configured — it is only updated"
        else
            yesno S_KOMODO "Komodo agent (install-dockeradminagent)?" "${S_KOMODO:-$P_KOMODO}"
            if [[ "$S_KOMODO" == y ]]; then
                ask_req S_KOMODO_CORE_IP "Komodo Core address(es)" "${S_KOMODO_CORE_IP:-$P_KOMODO_CORE_IP}"
                ask_req S_KOMODO_KEY "Komodo Core public key (Komodo → Settings)" "${S_KOMODO_KEY:-$P_KOMODO_KEY}"
            fi
        fi
        if [[ -n "$P_CRON_BACKUP" ]]; then
            ask S_BACKUP_TARGET "Backup target for backup-docker-all (- = no backup job)" "${S_BACKUP_TARGET:-$P_BACKUP_TARGET}"
        fi
        ask_backup_share
    fi

    print_section "Monitoring, Mail, Logs"
    ask_req S_MONITOR "Zabbix server/proxy" "${S_MONITOR:-$P_MONITOR}"
    # "-" = no mail: for a host that must not reach the relay (VLAN 40).
    # An earlier run of this profile without relay keeps that as default.
    local relay_default="${S_MAIL_RELAY:-$P_MAIL_RELAY}"
    if [[ -n "$STATE_PROFILE" && -z "$S_MAIL_RELAY" ]]; then
        relay_default="-"
    fi
    ask S_MAIL_RELAY "Mail relay host:port (- = no mail, install-mail is skipped)" "$relay_default"
    if [[ -n "$S_MAIL_RELAY" ]]; then
        # Empty is a valid answer (relay without login): saved answers win
        # only when they belong to this profile
        local login_default="$P_MAIL_USER"
        [[ -z "$STATE_PROFILE" ]] || login_default="$S_MAIL_USER"
        ask S_MAIL_USER "Relay login (- = none)" "$login_default"
        # Sender: <short hostname>@<domain>, unless an earlier run chose another
        local from_default=""
        [[ -z "$P_MAIL_DOMAIN" ]] || from_default="${S_FQDN%%.*}@${P_MAIL_DOMAIN}"
        if [[ -n "$S_MAIL_FROM" && "$S_MAIL_FROM" != "${short}@${P_MAIL_DOMAIN}" ]]; then
            from_default="$S_MAIL_FROM"
        fi
        ask_req S_MAIL_FROM "Sender address" "$from_default"
        ask_req S_MAIL_ROOT_TO "Mail for root to (also gets the test mail)" "${S_MAIL_ROOT_TO:-$P_MAIL_ROOT_TO}"
    else
        S_MAIL_USER="" S_MAIL_FROM="" S_MAIL_ROOT_TO=""
        info "No mail relay: cron discards the output of its jobs, errors are not mailed"
    fi
    ask_req S_LOG_HOST "OpenObserve host" "${S_LOG_HOST:-$P_LOG_HOST}"
    ask_req S_LOG_USER "OpenObserve user" "${S_LOG_USER:-$P_LOG_USER}"
    ask_req S_LOG_ORG "OpenObserve organization" "${S_LOG_ORG:-$P_LOG_ORG}"

    print_section "Network"
    if $IN_CONTAINER; then
        info "Container — network is set on the host, skipped"
        S_NET=n
    elif ! $NET_POSSIBLE; then
        info "No ifupdown (${OS_ID}: netplan/NetworkManager) — set a static address there by hand"
        S_NET=n
    else
        ask_network
    fi

    print_section "Passwords"
    if [[ -z "$S_MAIL_RELAY" ]]; then
        ok "No mail relay — no SMTP password"
    elif [[ -n "$S_MAIL_USER" ]]; then
        ask_secret SMTP_PW "SMTP password for ${S_MAIL_USER}" "$(mail_pw_stored && echo true || echo false)"
    else
        ok "Mail relay without login — no SMTP password"
    fi
    ask_secret O2_PW "OpenObserve password for ${S_LOG_USER}" "$(log_pw_stored && echo true || echo false)"
    if [[ -n "$S_BACKUP_SHARE" ]]; then
        ask_secret SMB_PW "SMB password for ${S_BACKUP_USER}" "$(smb_pw_stored && echo true || echo false)"
    fi
}

# The CIFS share behind the backup target. %H in the profile is the hostname
# without its generation (dataCoreWeb01 -> dataCoreWeb), so a successor host
# keeps the folder.
ask_backup_share() {
    if [[ -z "$S_BACKUP_TARGET" || -z "${S_BACKUP_SHARE}${P_BACKUP_SHARE}" ]] || $IN_CONTAINER; then
        S_BACKUP_SHARE="" S_BACKUP_USER=""
        return 0
    fi
    local role share_default
    role=$(sed -E 's/[0-9]+[ab]?$//' <<< "${S_FQDN%%.*}")
    share_default="${S_BACKUP_SHARE:-${P_BACKUP_SHARE//%H/$role}}"
    # An earlier run of this profile without share keeps that as default
    if [[ -n "$STATE_PROFILE" && -z "$S_BACKUP_SHARE" ]]; then
        share_default="-"
    fi
    info "The folder must exist on the file server"
    ask S_BACKUP_SHARE "CIFS share for ${S_BACKUP_TARGET} (- = do not mount one)" "$share_default"
    if [[ -n "$S_BACKUP_SHARE" ]]; then
        ask_req S_BACKUP_USER "SMB account" "${S_BACKUP_USER:-$P_BACKUP_USER}"
    else
        S_BACKUP_USER=""
        warn "Nothing will be mounted on ${S_BACKUP_TARGET} — unless you do it, backups land on the local disk"
    fi
}

ask_network() {
    local route iface addr gw addr6 gw6
    route=$(ip -4 route show default 2>/dev/null | head -1) || true
    iface=$(awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}' <<< "$route")
    gw=$(awk '{for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit }}' <<< "$route")
    if [[ -z "$iface" ]]; then
        warn "No IPv4 default route — static address skipped"
        S_NET=n
        return 0
    fi
    addr=$(ip -4 -o addr show dev "$iface" scope global 2>/dev/null | awk '{print $4; exit}') || true
    local method=""
    method=$(ifupdown_scan "" "$iface" | awk '$1 == "iface" {print $2; exit}') || true
    info "Now: ${iface} ${addr:-no address} via ${gw:-none} (ifupdown: inet ${method:-not configured})"

    yesno S_NET "Static IPv4 address (install-network)?" "${S_NET:-y}"
    [[ "$S_NET" == y ]] || return 0
    S_NET_IFACE="$iface"
    # A run before the reboot still sees the DHCP address: the saved one wins
    ask_req S_NET_ADDR "Address/prefix" "${S_NET_ADDR:-$addr}"
    ask_req S_NET_GW "Gateway" "${S_NET_GW:-$gw}"
    ask_req S_NET_DNS "DNS servers (comma, max. 3)" "${S_NET_DNS:-$P_DNS}"
    ask S_NET_SEARCH "Search domain" "${S_NET_SEARCH:-${P_DOMAIN}}"

    addr6=$(ip -6 -o addr show dev "$iface" scope global -temporary 2>/dev/null \
        | awk '!/deprecated/ {print $4; exit}') || true
    gw6=$(ip -6 route show default 2>/dev/null \
        | awk '{for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit }}') || true
    # Server VLANs have neither SLAAC nor DHCPv6, so there is usually nothing
    # to detect: derive it from the IPv4 address, <prefix>:<vlan>::<host>
    local net6_default=n
    if [[ -n "$P_IPV6_PREFIX" && "$S_NET_ADDR" =~ ^[0-9]+\.[0-9]+\.([0-9]+)\.([0-9]+)/ ]]; then
        net6_default=y
        addr6="${P_IPV6_PREFIX}:${BASH_REMATCH[1]}::${BASH_REMATCH[2]}/64"
        gw6="${P_IPV6_PREFIX}:${BASH_REMATCH[1]}::1"
    fi
    yesno S_NET6 "Static IPv6 address too?" "${S_NET6:-$net6_default}"
    if [[ "$S_NET6" == y ]]; then
        ask_req S_NET_ADDR6 "IPv6 address/prefix" "${S_NET_ADDR6:-$addr6}"
        ask_req S_NET_GW6 "IPv6 gateway" "${S_NET_GW6:-$gw6}"
    fi
}

# =============================================================================
# Plan
# =============================================================================

# The steps as "<name>|<command or internal function>" — commands as shown
PLAN=()

build_plan() {
    local ip_flag=""
    PLAN=("ssh|install-ssh ${S_ADMIN_USER} --bantime ${P_BANTIME}")
    PLAN+=("base|hostname ${S_FQDN}, guest agent, vim, keyboard ch")
    PLAN+=("swap|install-swap")
    if [[ -z "$S_MAIL_RELAY" ]]; then
        PLAN+=("mail|skipped — no mail relay")
    elif [[ -n "$S_MAIL_USER" ]]; then
        PLAN+=("mail|install-mail --relay ${S_MAIL_RELAY} --user ${S_MAIL_USER} --from ${S_MAIL_FROM} --root-to ${S_MAIL_ROOT_TO} --test ${S_MAIL_ROOT_TO}")
    else
        PLAN+=("mail|install-mail --relay ${S_MAIL_RELAY} --no-auth --from ${S_MAIL_FROM} --root-to ${S_MAIL_ROOT_TO} --test ${S_MAIL_ROOT_TO}")
    fi
    if [[ "$S_DOCKER" == y ]]; then
        PLAN+=("docker|install-docker")
        if [[ "$S_KOMODO" == y ]]; then
            if $KOMODO_CONFIGURED; then
                PLAN+=("komodo|install-dockeradminagent   (update only, config exists)")
            else
                PLAN+=("komodo|install-dockeradminagent --core-ip ${S_KOMODO_CORE_IP} --core-public-key <key>")
            fi
        fi
    fi
    [[ "$S_NET" != y ]] || ip_flag=" --ip ${S_NET_ADDR%/*}"
    PLAN+=("mon|install-mon ${S_MONITOR}${ip_flag}")
    # No $(... && ...) in assignments: a false test there trips set -e
    local docker_flag="" v6_args=""
    [[ "$S_DOCKER" != y ]] || docker_flag=" --docker"
    [[ "$S_NET6" != y ]] || v6_args=" --address6 ${S_NET_ADDR6} --gateway6 ${S_NET_GW6}"
    PLAN+=("log|install-log --host ${S_LOG_HOST} --user ${S_LOG_USER} --org ${S_LOG_ORG}${ip_flag}${docker_flag}")
    [[ -z "$S_BACKUP_SHARE" ]] || PLAN+=("backup|install-backupmount --share ${S_BACKUP_SHARE} --user ${S_BACKUP_USER}${P_BACKUP_DOMAIN:+ --domain ${P_BACKUP_DOMAIN}} --mountpoint ${S_BACKUP_TARGET}")
    PLAN+=("cron|root crontab: $(cron_summary)")
    if [[ "$S_NET" == y ]]; then
        PLAN+=("network|install-network --iface ${S_NET_IFACE} --address ${S_NET_ADDR} --gateway ${S_NET_GW} --dns ${S_NET_DNS}${S_NET_SEARCH:+ --search ${S_NET_SEARCH}}${v6_args}")
    fi
}

show_plan() {
    print_section "Plan"
    local i=0 entry
    for entry in "${PLAN[@]}"; do
        i=$(( i + 1 ))
        printf "  ${BOLD}%2d %-8s${NC} %s\n" "$i" "${entry%%|*}" "${entry#*|}"
    done
    echo ""
    [[ -z "$SMTP_PW" ]] || info "SMTP password: given (not shown)"
    [[ -z "$O2_PW" ]] || info "OpenObserve password: given (not shown)"
    [[ -z "$SMB_PW" ]] || info "SMB password: given (not shown)"
    if [[ "$S_NET" == y ]]; then
        warn "The static address takes effect at the reboot at the end — be at a console for it"
    fi
}

# =============================================================================
# Internal steps (explicit failure returns: they run with set -e in a subshell,
# return 99 means "skipped")
# =============================================================================

SKIP=99

base_hostname() {
    local short="${S_FQDN%%.*}" tmp
    if $IN_CONTAINER; then
        info "Container — set the hostname on the host (Proxmox CT options)"
        return 0
    fi
    if [[ "$(hostname)" != "$short" ]]; then
        hostnamectl set-hostname "$short"
        ok "Hostname set: ${short}"
    else
        ok "Hostname already ${short}"
    fi
    # 127.0.1.1 <fqdn> <short> as the Debian installer writes it
    local want
    want=$(printf '127.0.1.1\t%s %s' "$S_FQDN" "$short")
    if grep -qxF "$want" /etc/hosts; then
        ok "/etc/hosts already has ${S_FQDN}"
    else
        tmp=$(mktemp /etc/hosts.XXXXXX)
        if grep -q '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
            awk -v w="$want" '/^127\.0\.1\.1[[:space:]]/ { if (!done) print w; done = 1; next } { print }' /etc/hosts > "$tmp"
        else
            awk -v w="$want" '{ print } /^127\.0\.0\.1[[:space:]]/ && !done { print w; done = 1 }' /etc/hosts > "$tmp"
            grep -qxF "$want" "$tmp" || echo "$want" >> "$tmp"
        fi
        # Written in place (same inode): /etc/hosts can be a bind mount
        cat "$tmp" > /etc/hosts
        rm -f "$tmp"
        ok "/etc/hosts: ${S_FQDN} ${short}"
    fi
    # cloud-init would set its own name again at the next boot
    if [[ -d /etc/cloud/cloud.cfg.d ]] && ! grep -qs '^preserve_hostname: true' "$CLOUD_HOSTNAME"; then
        echo "preserve_hostname: true" > "$CLOUD_HOSTNAME"
        ok "cloud-init: ${CLOUD_HOSTNAME} (preserve_hostname)"
    fi
}

base_guest_agent() {
    local virt pkg=""
    virt=$(systemd-detect-virt 2>/dev/null) || virt="none"
    case "$virt" in
        kvm|qemu)  pkg=qemu-guest-agent ;;
        microsoft) pkg=hyperv-daemons ;;
        *)         ok "Guest agent: not needed (${virt})"; return 0 ;;
    esac
    if pkg_installed "$pkg"; then
        ok "${pkg} already installed"
    else
        apt_update
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$pkg" >/dev/null
        ok "Installed: ${pkg}"
    fi
    if [[ "$pkg" == qemu-guest-agent ]] && ! systemctl is-active --quiet qemu-guest-agent; then
        # The unit needs the virtio port, which exists only with the option in
        # Proxmox (VM → Options → QEMU Guest Agent) after a VM restart.
        # Without it a start would wait for the device until it times out.
        if [[ -e /dev/virtio-ports/org.qemu.guest_agent.0 ]]; then
            systemctl start qemu-guest-agent || warn "qemu-guest-agent did not start — see journalctl -u qemu-guest-agent"
        else
            warn "qemu-guest-agent installed, not running — enable \"QEMU Guest Agent\" in the Proxmox VM options, then restart the VM"
        fi
    fi
    return 0
}

base_vim() {
    local want='" dataCore defaults (install-linux); a ~/.vimrc still wins
colorscheme desert
set number
syntax on'
    if [[ -f "$VIMRC_LOCAL" && "$(cat "$VIMRC_LOCAL")" == "$want" ]]; then
        ok "${VIMRC_LOCAL} already set"
        return 0
    fi
    mkdir -p "$(dirname "$VIMRC_LOCAL")"
    [[ ! -f "$VIMRC_LOCAL" ]] || cp -p "$VIMRC_LOCAL" "${VIMRC_LOCAL}.bak.$(date +%Y%m%d%H%M%S)"
    printf '%s\n' "$want" > "$VIMRC_LOCAL"
    ok "Written: ${VIMRC_LOCAL} (desert, line numbers, syntax)"
}

base_keyboard() {
    if $IN_CONTAINER; then
        info "Container — no console keyboard"
        return 0
    fi
    local want='# Swiss German, no dead keys (install-linux)
XKBMODEL="pc105"
XKBLAYOUT="ch"
XKBVARIANT="de_nodeadkeys"
XKBOPTIONS=""
BACKSPACE="guess"'
    if [[ -f "$KEYBOARD_FILE" && "$(cat "$KEYBOARD_FILE")" == "$want" ]]; then
        ok "Keyboard already Swiss German"
        return 0
    fi
    if ! pkg_installed keyboard-configuration || ! pkg_installed console-setup; then
        apt_update
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq keyboard-configuration console-setup >/dev/null
    fi
    [[ ! -f "$KEYBOARD_FILE" ]] || cp -p "$KEYBOARD_FILE" "${KEYBOARD_FILE}.bak.$(date +%Y%m%d%H%M%S)"
    printf '%s\n' "$want" > "$KEYBOARD_FILE"
    # Apply to the console now; a reboot applies it anyway
    setupcon -k --force >/dev/null 2>&1 || true
    ok "Keyboard: Swiss German (de_nodeadkeys) — console, from the next login/boot"
}

step_base() {
    base_hostname
    base_guest_agent
    base_vim
    base_keyboard
}

cron_minute() {   # a stable minute per hostname, spreads hosts over the hour
    printf '%02d' "$(( $(printf '%s' "${S_FQDN%%.*}" | cksum | awk '{print $1}') % 60 ))"
}

# The lines we want: "<schedule> <command>"
cron_lines() {
    local m
    m=$(cron_minute)
    [[ -z "$P_CRON_UPDATE" ]] || echo "${P_CRON_UPDATE//%M/$m} update-system -y > ${P_CRON_UPDATE_LOG}"
    if [[ "$S_DOCKER" == y ]]; then
        [[ -z "$P_CRON_DOCKER_UPDATE" ]] || echo "${P_CRON_DOCKER_UPDATE//%M/$m} update-docker-all > ${P_CRON_DOCKER_UPDATE_LOG}"
        if [[ -n "$P_CRON_BACKUP" && -n "$S_BACKUP_TARGET" ]]; then
            echo "${P_CRON_BACKUP//%M/$m} backup-docker-all '${S_BACKUP_TARGET}' 0 > ${P_CRON_BACKUP_LOG} 2>&1"
        fi
    fi
}

cron_summary() {
    local s="" l
    while IFS= read -r l; do
        [[ -n "$l" ]] && s+="${s:+; }$(awk '{print $6, "(" $1, $2, $3, $4, $5 ")"}' <<< "$l")"
    done < <(cron_lines)
    echo "${s:-nothing for this site}"
}

step_cron() {
    local cur line cmd added=0 tmp
    cur=$(crontab -l 2>/dev/null) || cur=""
    tmp=$(mktemp)
    [[ -z "$cur" ]] || printf '%s\n' "$cur" > "$tmp"
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        cmd=$(awk '{print $6}' <<< "$line")
        # Any active line with the same script counts, whatever its schedule
        if awk -v c="$cmd" '!/^[[:space:]]*#/ { for (i = 1; i <= NF; i++) if ($i == c) f = 1 } END { exit !f }' <<< "$cur"; then
            ok "cron: ${cmd} already in the root crontab — kept as it is"
        else
            echo "$line" >> "$tmp"
            ok "cron: ${line}"
            added=$(( added + 1 ))
        fi
    done < <(cron_lines)
    if [[ "$S_DOCKER" == y && -z "$P_CRON_DOCKER_UPDATE$P_CRON_BACKUP" ]]; then
        info "cron: the ${S_PROFILE} profile has no Docker update/backup schedule — add them by hand"
    fi
    if (( added > 0 )); then
        crontab "$tmp"
    fi
    rm -f "$tmp"
}

# =============================================================================
# Running the steps
# =============================================================================

# record <name> <rc>
record() {
    STEP_NAMES+=("$1")
    case "$2" in
        0)     STEP_RESULTS+=("ok") ;;
        "$SKIP") STEP_RESULTS+=("skipped") ;;
        *)     STEP_RESULTS+=("FAILED (exit $2)"); FAILED=$(( FAILED + 1 )) ;;
    esac
}

# run <name> <command...>: stdin from /dev/null, so nothing can prompt
run() {
    local name="$1" rc
    shift
    print_section "Step: ${name}"
    set +e
    ( set -e; "$@" ) < /dev/null
    rc=$?
    set -e
    record "$name" "$rc"
    return 0
}

skip() {
    print_section "Step: $1"
    info "Skipped: $2"
    STEP_NAMES+=("$1")
    STEP_RESULTS+=("skipped — $2")
}

# with_env <name> <value> <command...>: a secret only for this one command
with_env() {
    local name="$1" value="$2"
    shift 2
    if [[ -n "$value" ]]; then export "${name}=${value}"; fi
    "$@"
}

run_all() {
    local s="$DIR" log_flags=() ip_flags=()
    # The host still has its DHCP address while the steps run; print and log
    # the one it gets with the reboot
    [[ "$S_NET" != y ]] || ip_flags=(--ip "${S_NET_ADDR%/*}")

    # 1 — install-ssh asks before it hardens sshd: it keeps the terminal
    print_section "Step: ssh"
    set +e
    "${s}/install-ssh.sh" "$S_ADMIN_USER" --bantime "$P_BANTIME"
    local rc=$?
    set -e
    record ssh "$rc"
    if [[ "$rc" -ne 0 ]]; then
        err "install-ssh failed or was declined — stopping here (the base of everything else)"
        summary
        exit 1
    fi

    run base step_base
    if $IN_CONTAINER; then
        skip swap "container — swap comes from the host (pct set <ctid> -swap <MB>)"
    else
        run swap "${s}/install-swap.sh"
    fi

    if [[ -z "$S_MAIL_RELAY" ]]; then
        skip mail "no mail relay chosen"
    elif [[ -n "$S_MAIL_USER" ]]; then
        run mail with_env SMTP_PASSWORD "$SMTP_PW" "${s}/install-mail.sh" --relay "$S_MAIL_RELAY" \
            --user "$S_MAIL_USER" --from "$S_MAIL_FROM" --root-to "$S_MAIL_ROOT_TO" --test "$S_MAIL_ROOT_TO"
    else
        run mail "${s}/install-mail.sh" --relay "$S_MAIL_RELAY" --no-auth \
            --from "$S_MAIL_FROM" --root-to "$S_MAIL_ROOT_TO" --test "$S_MAIL_ROOT_TO"
    fi

    if [[ "$S_DOCKER" == y ]]; then
        # Its advice to set a static address is what the last step does
        [[ "$S_NET" != y ]] || export DATACORE_NET_PLANNED=1
        run docker "${s}/install-docker.sh"
        if [[ "$S_KOMODO" == y ]]; then
            if $KOMODO_CONFIGURED; then
                run komodo "${s}/install-dockeradminagent.sh"
            else
                run komodo "${s}/install-dockeradminagent.sh" --core-ip "$S_KOMODO_CORE_IP" --core-public-key "$S_KOMODO_KEY"
            fi
        fi
        log_flags=(--docker)
    fi
    # After Docker: install-mon adds zabbix to the docker group
    run mon "${s}/install-mon.sh" "$S_MONITOR" "${ip_flags[@]}"

    run log with_env O2_PASSWORD "$O2_PW" "${s}/install-log.sh" --host "$S_LOG_HOST" \
        --user "$S_LOG_USER" --org "$S_LOG_ORG" "${ip_flags[@]}" "${log_flags[@]}"

    if [[ -n "$S_BACKUP_SHARE" ]]; then
        local mnt=("${s}/install-backupmount.sh" --share "$S_BACKUP_SHARE" --user "$S_BACKUP_USER"
            --mountpoint "$S_BACKUP_TARGET")
        [[ -z "$P_BACKUP_DOMAIN" ]] || mnt+=(--domain "$P_BACKUP_DOMAIN")
        run backup with_env SMB_PASSWORD "$SMB_PW" "${mnt[@]}"
    fi

    run cron step_cron

    if [[ "$S_NET" == y ]]; then
        local net=("${s}/install-network.sh" --iface "$S_NET_IFACE" --address "$S_NET_ADDR"
            --gateway "$S_NET_GW" --dns "$S_NET_DNS")
        [[ -z "$S_NET_SEARCH" ]] || net+=(--search "$S_NET_SEARCH")
        [[ "$S_NET6" != y ]] || net+=(--address6 "$S_NET_ADDR6" --gateway6 "$S_NET_GW6")
        run network "${net[@]}"
    elif $IN_CONTAINER; then
        skip network "container — the network is set on the host"
    elif ! $NET_POSSIBLE; then
        skip network "no ifupdown (${OS_ID}) — set a static address in netplan by hand"
    else
        skip network "static address not chosen"
    fi
}

# =============================================================================
# Summary
# =============================================================================

summary() {
    print_section "Summary"
    local i color
    for i in "${!STEP_NAMES[@]}"; do
        case "${STEP_RESULTS[$i]}" in
            ok)        color="$GREEN" ;;
            skipped*)  color="$CYAN" ;;
            *)       color="$RED" ;;
        esac
        printf "  ${BOLD}%-10s${NC} ${color}%s${NC}\n" "${STEP_NAMES[$i]}" "${STEP_RESULTS[$i]}"
    done
    echo ""

    # Zabbix: the PSK scrolled away — repeat it for the frontend. Plain echo:
    # the helpers would write it to the install log.
    if [[ -s /etc/zabbix/key.psk ]] && [[ " ${STEP_NAMES[*]} " == *" mon "* ]]; then
        echo -e "  ${BOLD}Zabbix frontend (host $(hostname -s)):${NC}"
        echo -e "    Server:        ${S_MONITOR}"
        [[ "$S_NET" != y ]] || echo -e "    Interface:     ${S_NET_ADDR%/*}  port 10050"
        echo -e "    Encryption:    PSK"
        echo -e "    PSK identity:  $(hostname -s)"
        echo -e "    PSK:           ${GREEN}$(cat /etc/zabbix/key.psk)${NC}"
        echo ""
    fi

    info "Details of every step: ${LOG_FILE}"
    if (( FAILED > 0 )); then
        warn "${FAILED} step(s) failed — fix the cause and run install-linux again (every step is idempotent)"
    fi
    echo ""
}

# net_pending [<path>...]: true if the ifupdown config is newer than the boot,
# so it is not active yet. A repeated run changes nothing and needs no reboot.
net_pending() {
    local btime path mtime
    [[ $# -gt 0 ]] || set -- /etc/network/interfaces /etc/network/interfaces.d /etc/network/interfaces.d/*
    btime=$(awk '$1 == "btime" {print $2}' /proc/stat)
    for path in "$@"; do
        mtime=$(stat -c %Y "$path" 2>/dev/null) || continue
        (( mtime <= btime )) || return 0
    done
    return 1
}

ask_reboot() {
    local answer default=n
    if [[ "$S_NET" == y && " ${STEP_NAMES[*]} " == *" network "* ]] && net_pending; then
        default=y
    fi
    if [[ "$default" == y ]]; then
        warn "The static network config takes effect with the reboot — run it from a console"
    fi
    yesno answer "Reboot now?" "$default"
    if [[ "$answer" == y ]]; then
        info "Rebooting..."
        systemctl reboot
    fi
}

# =============================================================================
# Main
# =============================================================================

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --profile)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || die "--profile needs a value (use --help)"
                OPT_PROFILE="$2"
                shift 2 ;;
            -h|--help) usage 0 ;;
            *) die "Unknown argument: $1 (use --help)" ;;
        esac
    done
}

main() {
    parse_args "$@"
    [[ "$EUID" -eq 0 ]] || die "This script must be run as root."
    [[ -t 0 && -t 1 ]] || die "install-linux is interactive — run it on a terminal"
    [[ -z "$OPT_PROFILE" || -f "${PROFILE_DIR}/${OPT_PROFILE}.conf" ]] || die "No profile '${OPT_PROFILE}' in ${PROFILE_DIR}"

    log_init
    export DATACORE_NO_CLEAR=1
    print_header "dataCore — Linux Server Setup"
    detect_system
    load_state
    ask_all
    build_plan
    show_plan

    local go
    yesno go "Run this plan?" n
    [[ "$go" == y ]] || die "Aborted — nothing changed"
    save_state
    ok "Answers saved to ${STATE_FILE} (no passwords)"

    run_all
    summary
    ask_reboot
    (( FAILED == 0 ))
}

[[ "${BASH_SOURCE[0]}" != "$0" ]] || main "$@"
