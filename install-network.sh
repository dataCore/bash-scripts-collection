#!/usr/bin/env bash
# =============================================================================
# install-network.sh — dataCore static network config (ifupdown)
# =============================================================================
# Usage: install-network.sh --address <v4-cidr> --gateway <v4> [options]
#   --iface <name>       Interface, default: the one of the IPv4 default route
#   --address <cidr>     IPv4 address with prefix, e.g. 10.42.40.20/24
#   --gateway <ip>       IPv4 gateway, must lie in the subnet of --address
#   --dns <ip,...>       Nameservers for /etc/resolv.conf (at most 3 are used
#                        by the resolver; more are dropped with a warning).
#                        Without it, /etc/resolv.conf is left alone.
#   --search <domain>    Search domain for /etc/resolv.conf
#   --address6 <cidr>    Optional static IPv6 address, e.g. 2a02:...::20/64
#   --gateway6 <ip>      IPv6 gateway (required with --address6)
#   --dry-run            Show the changes, change nothing
#   -h, --help           Show this help
#
# What this script does:
#   1. Find every stanza of the interface in /etc/network/interfaces and the
#      files it sources
#   2. Comment out the old stanzas (and the IPv6 one with --address6), take
#      the interface out of allow-hotplug/auto lines, and append one block
#      "auto <if>" + "iface <if> inet static" to /etc/network/interfaces
#   3. Check the result; on a mismatch restore the backup and stop
#   4. Purge dhcpcd-base when no interface uses DHCP any more
#   5. Write /etc/resolv.conf (with --dns), unless it is managed by
#      systemd-resolved or resolvconf
#
# It never runs ifdown/ifup: the new config takes effect at the next reboot.
# Reboot from a console, not over SSH alone — a wrong address or gateway cuts
# the connection. Why static: with "allow-hotplug" + "inet dhcp" (Debian
# installer default), ifdown at shutdown makes dhcpcd strip its nameservers
# from /etc/resolv.conf, and at boot Docker can start before the new lease is
# written — DNS then fails in every container (see install-docker).
#
# Only for ifupdown (Debian). Hosts with netplan, NetworkManager or
# systemd-networkd, cloud-init network config and containers are refused.
# Changed files are backed up to /etc/network/install-network-backup/<ts>/.
# A second run with the same values ends with "No change".
#
# Repository: https://github.com/dataCore/bash-scripts-collection
# =============================================================================

set -euo pipefail

# Output helpers, log and the ifupdown parser (lib/common.sh)
LOG_TAG="install-network"
# shellcheck source=lib/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"

# --------------- Config -------------------------------------------------------
NET_ROOT="${INSTALL_NETWORK_ROOT:-}"   # tests point this at a fixture tree
IFACES="/etc/network/interfaces"
RESOLV="/etc/resolv.conf"
BACKUP_BASE="/etc/network/install-network-backup"
MARK="install-network"

# --------------- Flags & State ------------------------------------------------
OPT_IFACE=""
OPT_ADDR=""
OPT_GW=""
OPT_DNS=""
OPT_SEARCH=""
OPT_ADDR6=""
OPT_GW6=""
OPT_DRY=false
DNS=()                  # nameservers to write
declare -A NEW=()       # file (host path) -> new content
CHANGED_FILES=()
RESOLV_NEW=""           # desired resolv.conf, empty = leave it alone
PURGE=false

usage() {
    awk 'NR==1 {next} /^#/ {started=1; sub(/^# ?/, ""); print; next} started {exit}' "$0"
    exit "${1:-0}"
}

# =============================================================================
# Validation
# =============================================================================

ip4_int() {   # dotted quad -> integer, fails on anything else
    local a b c d
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]} c=${BASH_REMATCH[3]} d=${BASH_REMATCH[4]}
    (( a <= 255 && b <= 255 && c <= 255 && d <= 255 )) || return 1
    echo $(( (a << 24) | (b << 16) | (c << 8) | d ))
}

check_v4() {
    local ip="${OPT_ADDR%/*}" prefix="${OPT_ADDR#*/}" ipn gwn mask
    if [[ "$OPT_ADDR" != */* || ! "$prefix" =~ ^[0-9]+$ ]] || (( prefix < 8 || prefix > 30 )); then
        die "--address ${OPT_ADDR}: expected <ip>/<prefix> with a prefix of /8 to /30"
    fi
    ipn=$(ip4_int "$ip") || die "--address ${OPT_ADDR}: not an IPv4 address"
    gwn=$(ip4_int "$OPT_GW") || die "--gateway ${OPT_GW}: not an IPv4 address"
    mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
    (( (ipn & mask) == (gwn & mask) )) || die "--gateway ${OPT_GW} is not in the subnet of ${OPT_ADDR}"
    (( ipn != gwn )) || die "--address and --gateway are the same"
    (( (ipn & ~mask & 0xFFFFFFFF) != 0 && ((ipn | ~mask) & 0xFFFFFFFF) != 0xFFFFFFFF )) \
        || die "--address ${OPT_ADDR} is the network or broadcast address"
}

# IPv6: checked with python3 where it is installed, else by shape only
check_v6() {
    [[ -n "$OPT_GW6" ]] || die "--address6 needs --gateway6"
    [[ "$OPT_ADDR6" == */* ]] || die "--address6 ${OPT_ADDR6}: expected <ip>/<prefix>"
    if command -v python3 &>/dev/null; then
        local out
        out=$(python3 - "$OPT_ADDR6" "$OPT_GW6" <<'PY' 2>&1
import ipaddress, sys
iface = ipaddress.IPv6Interface(sys.argv[1])
gw = ipaddress.IPv6Address(sys.argv[2])
if not gw.is_link_local and gw not in iface.network:
    sys.exit("gateway %s is neither link-local nor in %s" % (gw, iface.network))
PY
        ) || die "IPv6: ${out##*$'\n'}"
    else
        [[ "$OPT_ADDR6" =~ ^[0-9a-fA-F:]+/[0-9]{1,3}$ && "$OPT_GW6" =~ ^[0-9a-fA-F:]+$ ]] \
            || die "IPv6 address or gateway malformed"
        warn "python3 missing — IPv6 address/gateway checked by shape only"
    fi
}

check_dns() {
    local d n
    [[ -n "$OPT_DNS" ]] || return 0
    IFS=', ' read -r -a d <<< "$OPT_DNS"
    for n in "${d[@]}"; do
        [[ -n "$n" ]] || continue
        if ip4_int "$n" >/dev/null || [[ "$n" =~ ^[0-9a-fA-F:]+$ && "$n" == *:* ]]; then
            DNS+=("$n")
        else
            die "--dns: '${n}' is not an IP address"
        fi
    done
    [[ ${#DNS[@]} -gt 0 ]] || die "--dns is empty"
    if [[ ${#DNS[@]} -gt 3 ]]; then
        warn "The resolver uses at most 3 nameservers — dropped: ${DNS[*]:3}"
        DNS=("${DNS[@]:0:3}")
    fi
}

# =============================================================================
# Step 1 — Preconditions
# =============================================================================

step_preconditions() {
    print_section "Preconditions"

    if [[ -z "$NET_ROOT" ]] && systemd-detect-virt -cq 2>/dev/null; then
        die "This is a container — its network is set on the host (e.g. pct set <ctid> -net0 ...)"
    fi
    [[ -f "${NET_ROOT}${IFACES}" ]] \
        || die "No ${IFACES}: this host does not use ifupdown (netplan/NetworkManager?) — not supported"
    if [[ -z "$NET_ROOT" ]] && ! pkg_installed ifupdown; then
        die "ifupdown is not installed — the network is managed by something else"
    fi

    if [[ -z "$OPT_IFACE" ]]; then
        OPT_IFACE=$(ip -4 route show default 2>/dev/null \
            | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}') || true
        [[ -n "$OPT_IFACE" ]] || die "No IPv4 default route — pass --iface"
    fi
    if [[ -z "$NET_ROOT" ]]; then
        ip link show dev "$OPT_IFACE" &>/dev/null || die "Interface ${OPT_IFACE} does not exist"
    fi
    ok "Interface: ${BOLD}${OPT_IFACE}${NC}"
}

# =============================================================================
# Step 2 — Build the new config
# =============================================================================

# New content of one file: our old block removed, foreign stanzas of the
# interface commented out, the interface taken out of auto/allow-* lines.
# $3 = 1: also comment out its inet6 stanzas; $4 = 1: append our block.
transform() {
    local file="$1" block="$2" v6="$3" append="$4"
    awk -v ifc="$OPT_IFACE" -v v6="$v6" -v mark="$MARK" '
        function kw(w) { return w ~ /^(iface|mapping|auto|allow-[a-z]+|source|source-directory|rename|no-auto-down|no-scripts)$/ }
        index($0 " ", "# BEGIN " mark " " ifc " ") == 1 { skip = 1; next }
        skip && $0 == "# END " mark " " ifc { skip = 0; next }
        skip { next }
        {
            n = split($0, w, /[ \t]+/); first = (w[1] == "" ? w[2] : w[1])
            if (first ~ /^#/ || first == "") { if (!in_st) { print; next } }
            if (kw(first)) in_st = 0
            if (first == "iface") {
                split($0, t, /[ \t]+/); j = (t[1] == "" ? 2 : 1)
                if (t[j+1] == ifc && (t[j+2] == "inet" || (v6 && t[j+2] == "inet6"))) in_st = 1
            }
            if (in_st) { if (first == "" || first ~ /^#/) print; else print "#" mark "# " $0; next }
            if (first ~ /^(auto|allow-[a-z]+)$/) {
                out = ""; hit = 0
                m = split($0, t, /[ \t]+/)
                for (i = 1; i <= m; i++) {
                    if (t[i] == "") continue
                    if (t[i] == ifc && t[i] != first) { hit = 1; continue }
                    out = out (out == "" ? "" : " ") t[i]
                }
                if (!hit) { print; next }
                if (out == first) print "#" mark "# " $0; else print out
                next
            }
            print
        }
    ' "${NET_ROOT}${file}"
    if [[ "$append" == 1 ]]; then
        printf '%s\n' "$block"
    fi
}

# Option lines of the stanzas we replace that the new block would not carry
# over (mtu, routes in post-up, bridge-/bond-/vlan- settings, a second
# address, ...): print them as "<file>: <line>". Addressing, DHCP/RA and
# dns-* options (resolv.conf is written separately) may go.
lost_options() {
    local f="$1" v6="$2"
    awk -v ifc="$OPT_IFACE" -v v6="$v6" -v mark="$MARK" -v file="$f" '
        function kw(w) { return w ~ /^(iface|mapping|auto|allow-[a-z]+|source|source-directory|rename|no-auto-down|no-scripts)$/ }
        index($0 " ", "# BEGIN " mark " " ifc " ") == 1 { skip = 1; next }
        skip && $0 == "# END " mark " " ifc { skip = 0; next }
        skip { next }
        {
            split($0, t, /[ \t]+/); j = (t[1] == "" ? 2 : 1); first = t[j]
            if (first == "" || first ~ /^#/) next
            if (kw(first)) in_st = 0
            if (first == "iface") {
                if (t[j+1] == ifc && (t[j+2] == "inet" || (v6 && t[j+2] == "inet6"))) in_st = 1
                next
            }
            if (in_st && first !~ /^(address|netmask|broadcast|network|gateway|hostname|metric|dns-[a-z]+|accept_ra|autoconf|privext|dhcp|request_prefix|leasetime|client|vendor)$/)
                print file ": " $0
        }
    ' "${NET_ROOT}${f}"
}

step_build() {
    print_section "New Configuration"

    local scan rec a b f
    scan=$(ifupdown_scan "$NET_ROOT" "$OPT_IFACE")
    while read -r rec a b; do
        case "$rec" in
            # Network config written by cloud-init is regenerated at boot
            iface|iface6|auto|hotplug)
                [[ "$b$a" != *cloud-init* ]] \
                    || die "${OPT_IFACE} is configured by cloud-init (${b:-$a}) — change it there, not here" ;;
        esac
    done <<< "$scan"

    local block
    block="# BEGIN ${MARK} ${OPT_IFACE} — written by install-network, change it with install-network
auto ${OPT_IFACE}
iface ${OPT_IFACE} inet static
    address ${OPT_ADDR}
    gateway ${OPT_GW}"
    [[ -z "$OPT_ADDR6" ]] || block+="
iface ${OPT_IFACE} inet6 static
    address ${OPT_ADDR6}
    gateway ${OPT_GW6}"
    block+="
# END ${MARK} ${OPT_IFACE}"

    local v6=0 content lost=""
    [[ -z "$OPT_ADDR6" ]] || v6=1
    while read -r rec a _; do
        [[ "$rec" == file ]] && lost+="$(lost_options "$a" "$v6")"$'\n'
    done <<< "$scan"
    if [[ -n "${lost//$'\n'/}" ]]; then
        err "The stanza of ${OPT_IFACE} has settings the new config would drop:"
        while IFS= read -r a; do [[ -z "$a" ]] || echo "      ${a}"; done <<< "$lost"
        die "Not changed — move these into the new config by hand (bridges, bonds, VLANs and routes are not handled)"
    fi
    while read -r rec a _; do
        [[ "$rec" == file ]] || continue
        f="$a"
        if [[ "$f" == "$IFACES" ]]; then
            content=$(transform "$f" "$block" "$v6" 1)
        else
            content=$(transform "$f" "" "$v6" 0)
        fi
        # $(...) drops trailing newlines: compare and write with exactly one
        if [[ "$content" != "$(cat "${NET_ROOT}${f}")" ]]; then
            NEW["$f"]="$content"
            CHANGED_FILES+=("$f")
        fi
    done <<< "$scan"

    if [[ ${#CHANGED_FILES[@]} -eq 0 ]]; then
        ok "${IFACES}: already static (${OPT_ADDR}, gateway ${OPT_GW}$([[ -n "$OPT_ADDR6" ]] && echo ", ${OPT_ADDR6}"))"
    else
        for f in "${CHANGED_FILES[@]}"; do info "Will change ${f}"; done
    fi

    # resolv.conf
    if [[ ${#DNS[@]} -gt 0 ]]; then
        local r="${NET_ROOT}${RESOLV}" n
        if [[ -L "$r" ]]; then
            warn "${RESOLV} is a link ($(readlink "$r")) — managed by systemd-resolved/resolvconf, left alone"
        elif [[ -z "$NET_ROOT" ]] && { pkg_installed resolvconf || systemctl is-active --quiet systemd-resolved 2>/dev/null; }; then
            warn "${RESOLV} is managed by resolvconf/systemd-resolved — left alone"
        else
            RESOLV_NEW="# Written by install-network — static, no DHCP client manages this file"
            [[ -z "$OPT_SEARCH" ]] || RESOLV_NEW+=$'\n'"search ${OPT_SEARCH}"
            for n in "${DNS[@]}"; do RESOLV_NEW+=$'\n'"nameserver ${n}"; done
            if [[ -f "$r" && "$(cat "$r")" == "$RESOLV_NEW" ]]; then
                ok "${RESOLV}: already up to date"
                RESOLV_NEW=""
            else
                info "Will write ${RESOLV}: ${DNS[*]}${OPT_SEARCH:+, search ${OPT_SEARCH}}"
            fi
        fi
    fi

    # dhcpcd-base: only when no interface uses DHCP after the change
    if [[ -z "$NET_ROOT" ]] && pkg_installed dhcpcd-base; then
        if dhcp_left; then
            info "dhcpcd-base stays — another stanza still uses DHCP"
        else
            PURGE=true
            info "Will purge dhcpcd-base (no interface uses DHCP any more)"
        fi
    fi
}

# Does any stanza (any interface, inet or inet6) use dhcp after the change?
dhcp_left() {
    local rec a f content
    while read -r rec a _; do
        [[ "$rec" == file ]] || continue
        f="$a"
        if [[ -n "${NEW[$f]+x}" ]]; then content="${NEW[$f]}"; else content=$(cat "${NET_ROOT}${f}"); fi
        grep -qE '^[[:space:]]*iface[[:space:]]+[^[:space:]]+[[:space:]]+inet6?[[:space:]]+dhcp' <<< "$content" && return 0
    done < <(ifupdown_scan "$NET_ROOT" "$OPT_IFACE")
    return 1
}

# =============================================================================
# Step 3 — Show (dry run) or apply
# =============================================================================

step_show() {
    print_section "Changes (dry run)"
    local f
    for f in "${CHANGED_FILES[@]}"; do
        echo -e "  ${BOLD}${f}${NC}"
        diff -u "${NET_ROOT}${f}" <(printf '%s\n' "${NEW[$f]}") | tail -n +3 | sed 's/^/    /' || true
    done
    if [[ -n "$RESOLV_NEW" ]]; then
        echo -e "  ${BOLD}${RESOLV}${NC}"
        printf '%s\n' "$RESOLV_NEW" | sed 's/^/    /'
    fi
    $PURGE && echo -e "  ${BOLD}apt-get purge dhcpcd-base${NC}"
    echo ""
    info "Dry run — nothing changed"
}

# Temp file + rename in the same directory: never a half-written file
write_file() {
    local dst="$1" content="$2" tmp
    tmp=$(mktemp "${dst}.${MARK}.XXXXXX")
    printf '%s\n' "$content" >"$tmp"
    chmod 644 "$tmp"
    mv -f "$tmp" "$dst"
}

step_apply() {
    print_section "Applying"

    local backup f
    backup="${NET_ROOT}${BACKUP_BASE}/$(date +%Y%m%d-%H%M%S)"
    install -d -m 700 "$backup"
    for f in "${CHANGED_FILES[@]}"; do
        install -d "${backup}$(dirname "$f")"
        cp -p "${NET_ROOT}${f}" "${backup}${f}"
    done
    if [[ -n "$RESOLV_NEW" && -e "${NET_ROOT}${RESOLV}" ]]; then
        install -d "${backup}/etc"
        cp -p "${NET_ROOT}${RESOLV}" "${backup}${RESOLV}"
    fi
    ok "Backup: ${backup#"$NET_ROOT"}"

    for f in "${CHANGED_FILES[@]}"; do
        write_file "${NET_ROOT}${f}" "${NEW[$f]}"
        ok "Written: ${f}"
    done

    # The result must be exactly what we meant, else back to the old files
    local scan n_inet n_dhcp auto hotplug
    scan=$(ifupdown_scan "$NET_ROOT" "$OPT_IFACE")
    n_inet=$(grep -c '^iface ' <<< "$scan" || true)
    n_dhcp=$(grep -c '^iface dhcp ' <<< "$scan" || true)
    auto=$(grep -c '^auto ' <<< "$scan" || true)
    hotplug=$(grep -c '^hotplug ' <<< "$scan" || true)
    if [[ "$n_inet" != 1 || "$n_dhcp" != 0 || "$auto" -lt 1 || "$hotplug" != 0 ]] \
        || ! grep -q '^iface static ' <<< "$scan"; then
        for f in "${CHANGED_FILES[@]}"; do cp -p "${backup}${f}" "${NET_ROOT}${f}"; done
        err "Check failed (inet stanzas: ${n_inet}, dhcp: ${n_dhcp}, auto: ${auto}, allow-hotplug: ${hotplug})"
        die "Restored the old files from ${backup#"$NET_ROOT"} — nothing changed"
    fi
    ok "Checked: ${OPT_IFACE} is auto + inet static, no DHCP"

    # Before resolv.conf: dhcpcd must not be the one writing it any more.
    # A dhcpcd that still runs keeps going until the reboot; it only strips
    # resolv.conf on ifdown of a dhcp stanza, and there is none left.
    if $PURGE; then
        DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq dhcpcd-base >/dev/null
        ok "Purged dhcpcd-base"
    fi

    if [[ -n "$RESOLV_NEW" ]]; then
        write_file "${NET_ROOT}${RESOLV}" "$RESOLV_NEW"
        ok "Written: ${RESOLV} (${DNS[*]})"
    fi
}

step_summary() {
    print_section "Summary"
    printf "  ${BOLD}%-14s${NC} %s\n" "Interface:" "${OPT_IFACE} (auto, static)"
    printf "  ${BOLD}%-14s${NC} %s\n" "IPv4:"      "${OPT_ADDR} via ${OPT_GW}"
    [[ -z "$OPT_ADDR6" ]] || printf "  ${BOLD}%-14s${NC} %s\n" "IPv6:" "${OPT_ADDR6} via ${OPT_GW6}"
    [[ ${#DNS[@]} -eq 0 ]] || printf "  ${BOLD}%-14s${NC} %s\n" "DNS:" "${DNS[*]}${OPT_SEARCH:+ (search ${OPT_SEARCH})}"
    echo ""
    warn "Takes effect at the next reboot — reboot from a console, not over SSH alone:"
    cmd "reboot"
    echo ""
}

# =============================================================================
# Main
# =============================================================================

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --iface|--address|--gateway|--dns|--search|--address6|--gateway6)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || die "$1 needs a value (use --help)"
                case "$1" in
                    --iface)    OPT_IFACE="$2" ;;
                    --address)  OPT_ADDR="$2" ;;
                    --gateway)  OPT_GW="$2" ;;
                    --dns)      OPT_DNS="$2" ;;
                    --search)   OPT_SEARCH="$2" ;;
                    --address6) OPT_ADDR6="$2" ;;
                    --gateway6) OPT_GW6="$2" ;;
                esac
                shift 2 ;;
            --dry-run) OPT_DRY=true; shift ;;
            -h|--help) usage 0 ;;
            *) die "Unknown argument: $1 (use --help)" ;;
        esac
    done
    [[ -n "$OPT_ADDR" && -n "$OPT_GW" ]] || die "--address and --gateway are required (use --help)"
    [[ -z "$OPT_GW6" || -n "$OPT_ADDR6" ]] || die "--gateway6 needs --address6"
}

main() {
    parse_args "$@"
    [[ "$EUID" -eq 0 || -n "$NET_ROOT" ]] || die "This script must be run as root."
    [[ -n "$NET_ROOT" ]] || log_init

    print_header "dataCore — Static Network (ifupdown)"
    check_v4
    [[ -z "$OPT_ADDR6" ]] || check_v6
    check_dns
    step_preconditions
    step_build

    if [[ ${#CHANGED_FILES[@]} -eq 0 && -z "$RESOLV_NEW" ]] && ! $PURGE; then
        echo ""
        ok "No change"
        echo ""
        return 0
    fi
    if $OPT_DRY; then
        step_show
        return 0
    fi
    step_apply
    step_summary
}

[[ "${BASH_SOURCE[0]}" != "$0" ]] || main "$@"
