#!/usr/bin/env bash
# =============================================================================
# install-docker.sh — dataCore Docker CE Installation
# =============================================================================
# Usage: install-docker.sh [--subnet <v4-cidr>] [--subnet6 <v6-cidr>]
#   --subnet <cidr>   IPv4 address pool (prefix /24 or shorter) instead of
#                     the default 172.16.0.0/16.
#   --subnet6 <cidr>  IPv6 fixed-cidr-v6 for docker0. Default: derived from
#                     the IPv4 pool (a.b.x.x -> fd00:a:b::/64).
#   -h, --help        Show this help
#
# What this script does:
#   1. Detect primary IP → use the standard Docker pool, or keep the
#      address pools already in daemon.json
#   2. Check the boot network config (check only, never changes it): warn
#      when Docker may start before /etc/resolv.conf has a nameserver
#   3. Install prerequisites + nfs-common
#   4. Add Docker's official apt repository
#   5. Install Docker CE, CLI, containerd, compose plugin — only what is
#      missing; package updates are left to update-system
#   6. Merge our keys into /etc/docker/daemon.json (subnets, IPv6, logging)
#   7. Enable & start Docker — restart only when daemon.json changed or
#      Docker was just installed (live-restore is off, so a restart stops
#      every container)
#   8. Verify installation
#
# Boot network check (ifupdown hosts only; netplan, NetworkManager and
# systemd-networkd hosts are skipped): on the interface of the default route,
# "iface <if> inet dhcp" and "allow-hotplug <if>" without "auto <if>" let
# dockerd start its containers before the DHCP client has written
# /etc/resolv.conf (network-online.target does not wait for hotplug
# interfaces, and dhcpcd removes its nameservers on shutdown). Docker then
# falls back to 127.0.0.1/::1 and DNS fails in every container until it is
# restarted. Also warns when /etc/resolv.conf has no usable nameserver.
# Each finding comes with the manual fix; the result never stops the install.
#
# Address pool: 172.16.0.0/16 (networks of /24) + fd00:172:16::/64 on every
# host. Container networks stay local to the host (outgoing traffic is
# masqueraded to the host IP), so the same pool everywhere is fine; it only
# must not overlap a real network. Address pools that already exist in
# daemon.json are always kept, so the networks of an existing host (older
# 172.<last octet>.0.0/16 scheme) never change.
#
# daemon.json is merged, never replaced: keys set by others (e.g. the fluentd
# log-driver from install-log.sh --docker) are kept. log-driver/log-opts are
# only set when no log-driver is configured yet.
#
# Repository: https://github.com/dataCore/bash-scripts-collection
# =============================================================================

set -euo pipefail

# Output helpers, log and apt_update (lib/common.sh)
LOG_TAG="install-docker"
# shellcheck source=lib/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"

# --------------- Config -------------------------------------------------------
DOCKER_KEYRING="/etc/apt/keyrings/docker.asc"   # ASCII-armored, no gpg needed
DOCKER_KEYRING_OLD="/etc/apt/keyrings/docker.gpg" # dearmored key of older installs
DOCKER_SOURCE="/etc/apt/sources.list.d/docker.list"
DAEMON_JSON="/etc/docker/daemon.json"
LOG_FILE="/var/log/datacore-install.log"
DOCKER_POOL_DEFAULT="172.16.0.0/16"   # same on every host
DOCKER_POOL_SIZE=24

# --------------- Flags & State ------------------------------------------------
OPT_SUBNET=""
OPT_SUBNET6=""
POOLS_EXISTING=false    # daemon.json already defines default-address-pools
APT_UPDATED=false       # apt-get update ran during this invocation
DOCKER_FRESH=false      # docker-ce was installed by this run
DAEMON_CHANGED=false    # daemon.json was written by this run

# Boot network check: result, repeated in the summary
NETCHECK_ROOT=""        # prefix for the config files (tests point it at fixtures)
NETCHECK_STATE="not run"
NETCHECK_WARN=()        # warnings
NETCHECK_INFO=()        # info lines
NETCHECK_FIX=()         # manual fix: "h:<text>" heading, "c:<command>" command

# =============================================================================
# Helpers
# =============================================================================

# Tolerate a non-writable log (e.g. an arg error hit as a normal user).



usage() {
    # Print the header comment block only: start at the first comment line
    # after the shebang, stop at the first non-comment line after that.
    awk 'NR==1 {next} /^#/ {started=1; sub(/^# ?/, ""); print; next} started {exit}' "$0"
    exit "${1:-0}"
}

# Fully installed? `dpkg -l` also succeeds for removed packages whose config
# is still on disk (state "rc"), which would skip a needed install.
pkg_installed() {
    [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null)" == "install ok installed" ]]
}

# Network helpers in Python (ipaddress module), called as
#   python3 -c "$NET_PY" <command> [args...]
# Commands:
#   pools <daemon.json>         print "base size" per default-address-pool
#   key <daemon.json> <key>     print a top-level string value (or nothing)
#   check4 <cidr> <size>        validate an IPv4 pool, print it normalized
#   check6 <cidr>               validate an IPv6 CIDR, print it normalized
#   derive6 <v4-cidr>           a.b.x.x/n -> fd00:a:b::/64 (dataCore scheme)
#   overlap <cidr> <routes>     print every route (ip -4 route) overlapping
#                               <cidr>, ignoring Docker's own bridges
#   example <v4> <size> <v6>    last /<size> block of the v4 pool and a
#                               sibling of the v6 range, for the Traefik hint
#   merge <daemon.json> <v4> <size> <v6>   print daemon.json with our keys
read -r -d '' NET_PY <<'PYEOF' || true
import ipaddress, json, os, sys

def load(path):
    if not os.path.exists(path):
        return {}
    with open(path) as f:
        cfg = json.load(f)
    if not isinstance(cfg, dict):
        raise ValueError("top level is not a JSON object")
    return cfg

cmd, args = sys.argv[1], sys.argv[2:]
try:
    if cmd == "pools":
        for p in load(args[0]).get("default-address-pools") or []:
            print(p["base"], p["size"])
    elif cmd == "key":
        v = load(args[0]).get(args[1])
        if isinstance(v, str):
            print(v)
    elif cmd == "check4":
        net = ipaddress.IPv4Network(args[0], strict=True)
        if net.prefixlen > int(args[1]):
            raise ValueError("prefix /%d is longer than the pool size /%s" % (net.prefixlen, args[1]))
        print(net)
        if not net.is_private:
            print("public")
    elif cmd == "check6":
        net = ipaddress.IPv6Network(args[0], strict=True)
        if net.prefixlen > 80:
            raise ValueError("prefix /%d is too long for docker0 (use /80 or shorter)" % net.prefixlen)
        print(net)
    elif cmd == "derive6":
        a, b = str(ipaddress.IPv4Network(args[0]).network_address).split(".")[:2]
        print("fd00:%s:%s::/64" % (a, b))
    elif cmd == "overlap":
        net = ipaddress.IPv4Network(args[0])
        types = {"unicast", "local", "broadcast", "blackhole", "unreachable",
                 "prohibit", "throw", "nat", "anycast", "multicast"}
        for line in args[1].splitlines():
            tok = line.split()
            if tok and tok[0] in types:
                tok = tok[1:]
            if not tok or tok[0] == "default":
                continue
            dev = tok[tok.index("dev") + 1] if "dev" in tok[:-1] else ""
            if dev == "docker0" or dev == "docker_gwbridge" or dev.startswith("br-"):
                continue
            try:
                dst = ipaddress.IPv4Network(tok[0], strict=False)
            except ValueError:
                continue
            if net.overlaps(dst):
                print(line.strip())
    elif cmd == "example":
        v4 = ipaddress.IPv4Network(args[0], strict=False)
        size = int(args[1])
        print(list(v4.subnets(new_prefix=size))[-1] if v4.prefixlen < size else "")
        v6 = ipaddress.IPv6Network(args[2], strict=False) if args[2] else None
        if v6:
            sib = ipaddress.IPv6Network((int(v6.network_address) + 0xff * v6.num_addresses, v6.prefixlen))
            print(sib)
    elif cmd == "merge":
        cfg = load(args[0])
        # Enforced: IPv6 for containers is part of the dataCore baseline
        cfg["ipv6"] = True
        cfg["ip6tables"] = True
        # Only when absent: never move the networks of an existing host and
        # never undo a log-driver set by someone else (install-log.sh --docker)
        # An empty list counts as missing: "pools" saw none and derived one
        if not cfg.get("default-address-pools"):
            cfg["default-address-pools"] = [{"base": args[1], "size": int(args[2])}]
        if not cfg.get("fixed-cidr-v6"):
            cfg["fixed-cidr-v6"] = args[3]
        cfg.setdefault("live-restore", False)
        if "log-driver" not in cfg:
            cfg["log-driver"] = "json-file"
            cfg.setdefault("log-opts", {"max-size": "100m", "max-file": "2"})
        print(json.dumps(cfg, indent=2))
    elif cmd == "norm":
        print(json.dumps(load(args[0]), sort_keys=True))
    else:
        raise ValueError("unknown command " + cmd)
except (ValueError, KeyError, TypeError, IndexError) as e:
    print(e, file=sys.stderr)
    sys.exit(1)
PYEOF

net_py() { python3 -c "$NET_PY" "$@"; }

# Run `apt-get update` but do not abort the whole install if an unrelated
# third-party repository is broken — we verify the packages we actually need
# are available before installing.

# Detect the OS and resolve the upstream Docker repository base.
# Docker only publishes packages for debian and ubuntu, so derivatives such as
# Linux Mint must map to their upstream distro + codename (e.g. Mint 22 -> ubuntu
# noble), NOT the Mint-specific codename like "zena".
detect_os() {
    if [[ ! -f /etc/os-release ]]; then
        die "Cannot detect OS: /etc/os-release not found"
    fi
    # shellcheck source=/dev/null
    source /etc/os-release
    local os_id="${ID:-unknown}"
    local os_codename="${VERSION_CODENAME:-unknown}"
    info "Detected OS: ${os_id} ${VERSION_ID:-?} (${os_codename})"

    case "${os_id}" in
        debian)
            DOCKER_DISTRO="debian"
            DOCKER_CODENAME="${os_codename}"
            ;;
        ubuntu)
            DOCKER_DISTRO="ubuntu"
            DOCKER_CODENAME="${os_codename}"
            ;;
        linuxmint|lmde)
            # Mint ships the upstream codename in os-release:
            #   Ubuntu-based Mint -> UBUNTU_CODENAME=jammy|noble|...
            #   LMDE (Debian)     -> DEBIAN_CODENAME=bookworm|...
            if [[ -n "${UBUNTU_CODENAME:-}" ]]; then
                DOCKER_DISTRO="ubuntu"
                DOCKER_CODENAME="${UBUNTU_CODENAME}"
            elif [[ -n "${DEBIAN_CODENAME:-}" ]]; then
                DOCKER_DISTRO="debian"
                DOCKER_CODENAME="${DEBIAN_CODENAME}"
            elif [[ "${ID_LIKE:-}" == *debian* ]]; then
                DOCKER_DISTRO="debian"
                DOCKER_CODENAME="${os_codename}"
            else
                DOCKER_DISTRO="ubuntu"
                DOCKER_CODENAME="${os_codename}"
            fi
            info "Using ${DOCKER_DISTRO} (${DOCKER_CODENAME}) Docker repository base for ${os_id}"
            ;;
        *)
            die "Unsupported OS '${os_id}' — only Debian, Ubuntu and Linux Mint are supported"
            ;;
    esac
}

# =============================================================================
# Step 0 — Detect IP & Derive Subnets
# =============================================================================

step_detect_network() {
    print_section "Network Detection"

    ensure_python3

    # Primary non-loopback IPv4 address
    PRIMARY_IP=$(ip -4 addr show scope global up \
        | awk '/inet / {print $2}' \
        | head -1 | cut -d/ -f1)

    [[ -n "$PRIMARY_IP" ]] || die "Could not detect a primary IPv4 address. Is the network up?"
    ok "Primary IP:       ${BOLD}${PRIMARY_IP}${NC}"

    # Existing pools win: changing them would move the networks of a host
    # that already runs containers (and break anything pinned to them).
    local pools=""
    if [[ -f "$DAEMON_JSON" ]]; then
        pools=$(net_py pools "$DAEMON_JSON" 2>/dev/null) \
            || die "${DAEMON_JSON} is not valid JSON — fix or remove it, then re-run"
    fi

    local out
    if [[ -n "$pools" ]]; then
        POOLS_EXISTING=true
        read -r DOCKER_SUBNET_V4 DOCKER_POOL_SIZE <<< "$(head -1 <<< "$pools")"
        DOCKER_POOLS_ALL=$(awk '{printf "%s%s (/%s)", (NR>1 ? ", " : ""), $1, $2}' <<< "$pools")
        ok "Keeping the address pools from ${DAEMON_JSON}"
        local base size
        while read -r base size; do
            [[ "$base" == *:* ]] && continue
            out=$(net_py check4 "$base" "$size" 2>/dev/null) || continue
            grep -qx public <<< "$out" \
                && warn "Address pool ${base} is public address space, not RFC1918 — move it with: fix-dockernet --apply"
        done <<< "$pools"
        [[ -z "$OPT_SUBNET" ]] \
            || warn "--subnet ${OPT_SUBNET} ignored — ${DAEMON_JSON} already defines address pools"
    elif [[ -n "$OPT_SUBNET" ]]; then
        out=$(net_py check4 "$OPT_SUBNET" "$DOCKER_POOL_SIZE" 2>&1) \
            || die "Invalid --subnet '${OPT_SUBNET}': ${out}"
        DOCKER_SUBNET_V4=$(head -1 <<< "$out")
        grep -qx public <<< "$out" \
            && warn "--subnet ${DOCKER_SUBNET_V4} is not a private (RFC1918) range"
        DOCKER_POOLS_ALL="${DOCKER_SUBNET_V4} (/${DOCKER_POOL_SIZE})"
    else
        DOCKER_SUBNET_V4="$DOCKER_POOL_DEFAULT"
        DOCKER_POOLS_ALL="${DOCKER_SUBNET_V4} (/${DOCKER_POOL_SIZE})"
    fi

    # IPv6: keep an existing fixed-cidr-v6, else --subnet6, else derive
    local existing_v6=""
    [[ -f "$DAEMON_JSON" ]] && existing_v6=$(net_py key "$DAEMON_JSON" fixed-cidr-v6)
    if [[ -n "$existing_v6" ]]; then
        DOCKER_SUBNET_V6="$existing_v6"
        [[ -z "$OPT_SUBNET6" ]] \
            || warn "--subnet6 ${OPT_SUBNET6} ignored — ${DAEMON_JSON} already sets fixed-cidr-v6"
    elif [[ -n "$OPT_SUBNET6" ]]; then
        out=$(net_py check6 "$OPT_SUBNET6" 2>&1) \
            || die "Invalid --subnet6 '${OPT_SUBNET6}': ${out}"
        DOCKER_SUBNET_V6="$out"
    else
        DOCKER_SUBNET_V6=$(net_py derive6 "$DOCKER_SUBNET_V4")
    fi

    # A pool that overlaps a routed network makes those hosts unreachable
    # from the containers. Only checked for new pools: existing ones are in
    # use, and Docker's own bridges carry the routes for them.
    if ! $POOLS_EXISTING; then
        local overlap route
        overlap=$(net_py overlap "$DOCKER_SUBNET_V4" "$(ip -4 route show)")
        if [[ -n "$overlap" ]]; then
            err "Docker pool ${DOCKER_SUBNET_V4} overlaps these routes:"
            while IFS= read -r route; do echo "      ${route}"; done <<< "$overlap"
            die "Pick a non-overlapping pool with --subnet <v4-cidr>"
        fi
        ok "No overlap with the routing table"
    fi

    ok "Docker IPv4 pool: ${BOLD}${DOCKER_POOLS_ALL}${NC}"
    ok "Docker IPv6 pool: ${BOLD}${DOCKER_SUBNET_V6}${NC}"
}

# python3 drives the subnet logic and the daemon.json merge
ensure_python3() {
    command -v python3 &>/dev/null && return 0
    info "python3 — will install"
    apt_update
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3
    ok "Installed: python3"
}

# =============================================================================
# Step 0b — Boot Network Check (check only, never changes the network)
# =============================================================================

# Print what ifupdown configures for <iface>, reading
# <root>/etc/network/interfaces and every file it sources. One record a line:
#   iface <method> <file>   "iface <iface> inet <method>" (inet6 is ignored)
#   auto <file>             "auto" or "allow-auto" lists <iface>
#   hotplug <file>          "allow-hotplug" lists <iface>
# <file> is the path on the host, without <root>.
ifupdown_scan() {
    local root="$1" iface="$2"
    local -A scan_seen=()
    ifupdown_scan_file "$root" "$iface" /etc/network/interfaces
}

# One file of ifupdown_scan; its scan_seen stops source loops. "source" takes
# a path or glob, "source-directory" a directory whose file names match
# ^[a-zA-Z0-9_-]+$ (as run-parts). Relative paths start at the directory of
# the file that sources them.
ifupdown_scan_file() {
    local root="$1" iface="$2" file="$3"
    [[ -z "${scan_seen[$file]:-}" ]] || return 0
    scan_seen[$file]=1
    [[ -f "${root}${file}" && -r "${root}${file}" ]] || return 0

    local raw line="" kw target f
    local -a w matches
    while IFS= read -r raw || [[ -n "$raw" ]]; do
        # A trailing backslash continues the line
        if [[ "$raw" == *\\ ]]; then line+="${raw%\\} "; continue; fi
        line+="$raw"
        read -r -a w <<< "$line"
        line=""
        [[ ${#w[@]} -gt 0 && "${w[0]}" != \#* ]] || continue
        kw="${w[0]}"
        case "$kw" in
            auto|allow-auto|allow-hotplug)
                for f in "${w[@]:1}"; do
                    [[ "$f" == "$iface" ]] || continue
                    if [[ "$kw" == allow-hotplug ]]; then echo "hotplug ${file}"; else echo "auto ${file}"; fi
                done
                ;;
            iface)
                if [[ "${w[1]:-}" == "$iface" && "${w[2]:-}" == inet ]]; then
                    echo "iface ${w[3]:-unknown} ${file}"
                fi
                ;;
            source|source-directory)
                target="${w[1]:-}"
                [[ -n "$target" ]] || continue
                [[ "$target" == /* ]] || target="$(dirname "$file")/${target}"
                if [[ "$kw" == source ]]; then
                    # Expand the glob below <root>: $target unquoted on purpose
                    shopt -s nullglob
                    # shellcheck disable=SC2206
                    matches=( "${root}"${target} )
                    shopt -u nullglob
                    for f in "${matches[@]}"; do
                        [[ -f "$f" ]] || continue
                        ifupdown_scan_file "$root" "$iface" "${f#"$root"}"
                    done
                else
                    for f in "${root}${target}"/*; do
                        [[ -f "$f" && "$(basename "$f")" =~ ^[a-zA-Z0-9_-]+$ ]] || continue
                        ifupdown_scan_file "$root" "$iface" "${f#"$root"}"
                    done
                fi
                ;;
        esac
    done < "${root}${file}"
    return 0
}

# Findings are shown at once and repeated in the summary
netcheck_warn() { NETCHECK_WARN+=("$1"); warn "$1"; }
netcheck_info() { NETCHECK_INFO+=("$1"); info "$1"; }
netcheck_fix()  { NETCHECK_FIX+=("$1"); }

netcheck_print_fix() {
    [[ ${#NETCHECK_FIX[@]} -gt 0 ]] || return 0
    local l
    echo ""
    echo -e "  ${YELLOW}${BOLD}Manual fix — run it from a console (Proxmox/VM console), not over SSH alone:${NC}"
    echo -e "  ${YELLOW}a mistake in the network config cuts the SSH connection.${NC}"
    for l in "${NETCHECK_FIX[@]}"; do
        case "$l" in
            h:*) echo -e "  ${l#h:}" ;;
            c:*) cmd "${l#c:}" ;;
        esac
    done
    echo ""
}

step_check_boot_network() {
    print_section "Boot Network Check (DNS at boot)"
    NETCHECK_STATE="skipped"

    local route iface gw addr
    route=$(ip -4 route show default 2>/dev/null | head -1) || route=""
    iface=$(awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}' <<< "$route")
    gw=$(awk '{for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit }}' <<< "$route")
    if [[ -z "$iface" ]]; then
        netcheck_info "No IPv4 default route — boot network check skipped"
        return 0
    fi
    addr=$(ip -4 -o addr show dev "$iface" scope global 2>/dev/null | awk '{print $4; exit}') || addr=""
    ok "Primary interface: ${BOLD}${iface}${NC} (${addr:-no IPv4 address}, gateway ${gw:-none})"

    # --- ifupdown config of the primary interface
    local ifupdown=false method="" def_file="" hp_file="" has_auto=false has_hotplug=false
    if [[ -f "${NETCHECK_ROOT}/etc/network/interfaces" ]]; then
        local scan rec a b
        scan=$(ifupdown_scan "$NETCHECK_ROOT" "$iface")
        while read -r rec a b; do
            case "$rec" in
                # Several stanzas: DHCP in any of them is what counts
                iface)   if [[ -z "$method" || "$a" == dhcp ]]; then method="$a"; def_file="$b"; fi ;;
                auto)    has_auto=true ;;
                hotplug) has_hotplug=true; hp_file="$a" ;;
            esac
        done <<< "$scan"
        if [[ -n "$method" ]] || $has_auto || $has_hotplug; then
            ifupdown=true
        else
            netcheck_info "${iface} is not configured in /etc/network/interfaces (or the files it sources) — ifupdown check skipped"
        fi
    else
        local found=()
        compgen -G "${NETCHECK_ROOT}/etc/netplan/*.yaml" >/dev/null && found+=(netplan)
        systemctl is-active --quiet NetworkManager 2>/dev/null && found+=(NetworkManager)
        systemctl is-active --quiet systemd-networkd 2>/dev/null && found+=(systemd-networkd)
        local found_s=""
        [[ ${#found[@]} -eq 0 ]] || found_s=", found: $(printf '%s, ' "${found[@]}")"
        netcheck_info "No ifupdown (/etc/network/interfaces missing)${found_s%, } — ifupdown check skipped"
    fi

    local need_static=false need_auto=false need_resolv=false need_purge=false
    local resolv="${NETCHECK_ROOT}/etc/resolv.conf"
    if $ifupdown; then
        NETCHECK_STATE="ok"
        if [[ "$method" == dhcp ]]; then
            netcheck_warn "${iface} uses DHCP (iface ${iface} inet dhcp in ${def_file}) — after a reboot Docker can start its containers before the lease is written to /etc/resolv.conf"
            need_static=true
            need_resolv=true
            pkg_installed dhcpcd-base && need_purge=true
        fi
        if $has_hotplug && ! $has_auto; then
            netcheck_warn "${iface} is allow-hotplug without auto (${hp_file}) — network-online.target does not wait for it, so Docker can start before the network is up"
            need_auto=true
        fi
        if ! $need_static && ! $need_auto; then
            if $has_auto && [[ -n "$method" ]]; then
                ok "${iface}: inet ${method}, auto — up before Docker starts"
            else
                netcheck_info "${iface}: $([[ -n "$method" ]] && echo "inet ${method}" || echo "no iface stanza")$($has_auto || echo ', no auto line') — not checked further"
            fi
        fi
        # Static config, but resolv.conf still carries the dhcpcd header
        if [[ "$method" != dhcp ]] && [[ "$(head -n1 "$resolv" 2>/dev/null)" == "# Generated by dhcpcd"* ]] \
            && ! pgrep -x dhcpcd >/dev/null 2>&1; then
            netcheck_info "/etc/resolv.conf is a leftover of dhcpcd (\"# Generated by dhcpcd\"), but ${iface} is static and dhcpcd is not running — nothing rewrites it, no action needed"
        fi
    fi

    # --- resolv.conf: Docker ignores loopback nameservers (except behind
    # systemd-resolved, where it reads the upstream servers) and falls back
    # to 127.0.0.1/::1, where nothing listens
    local -a ns=() ns_usable=() search=()
    local n resolved=false
    if [[ -r "$resolv" ]]; then
        mapfile -t ns < <(awk '$1 == "nameserver" && NF > 1 {print $2}' "$resolv")
        mapfile -t search < <(awk '$1 == "search" || $1 == "domain"' "$resolv")
    fi
    for n in "${ns[@]}"; do
        [[ "$n" == 127.* || "$n" == ::1 ]] || ns_usable+=("$n")
    done
    if systemctl is-active --quiet systemd-resolved 2>/dev/null; then resolved=true; fi

    if [[ ${#ns[@]} -eq 0 ]]; then
        netcheck_warn "/etc/resolv.conf is missing or has no nameserver — Docker falls back to 127.0.0.1/::1 and DNS fails in every container"
        need_resolv=true
    elif [[ ${#ns_usable[@]} -eq 0 ]] && ! $resolved; then
        netcheck_warn "/etc/resolv.conf has only loopback nameservers (${ns[*]}) and systemd-resolved is not running — DNS fails in every container"
        need_resolv=true
    elif [[ ${#ns_usable[@]} -eq 0 ]]; then
        ok "/etc/resolv.conf: systemd-resolved (${ns[*]}) — Docker uses its upstream servers"
    else
        ok "/etc/resolv.conf nameservers: ${ns_usable[*]}"
    fi

    [[ ${#NETCHECK_WARN[@]} -eq 0 ]] || NETCHECK_STATE="warnings"

    # --- Manual fix, in the order that keeps dhcpcd from stripping the
    # hand-written resolv.conf again (it does so when it stops)
    if ! $ifupdown; then
        if $need_resolv; then
            netcheck_info "Set the DNS servers in the tool that manages ${iface}; it generates /etc/resolv.conf"
        fi
        return 0
    fi
    local s=0 nl='\\n' line lines=""
    if $need_static; then
        netcheck_fix "h:$(( ++s )). In ${def_file}, replace the stanza of ${iface} with:"
        netcheck_fix "c:auto ${iface}"
        netcheck_fix "c:iface ${iface} inet static"
        netcheck_fix "c:    address ${addr:-<address>/<prefix>}"
        netcheck_fix "c:    gateway ${gw:-<gateway>}"
        if $has_hotplug; then
            netcheck_fix "h:   and delete the line \"allow-hotplug ${iface}\" in ${hp_file}."
        fi
    elif $need_auto; then
        netcheck_fix "h:$(( ++s )). In ${hp_file}, replace \"allow-hotplug ${iface}\" with:"
        netcheck_fix "c:auto ${iface}"
    fi
    if $need_purge; then
        netcheck_fix "h:$(( ++s )). Remove the DHCP client, nothing needs it with a static config:"
        netcheck_fix "c:apt-get purge dhcpcd-base"
    fi
    if $need_static; then
        netcheck_fix "h:$(( ++s )). Reboot, so ${iface} comes up static$($need_purge && echo ' without dhcpcd'):"
        netcheck_fix "c:reboot"
    fi
    if $need_resolv; then
        for line in "${search[@]}"; do lines+=" '${line}'"; done
        if [[ ${#ns_usable[@]} -gt 0 ]]; then
            for n in "${ns_usable[@]}"; do lines+=" 'nameserver ${n}'"; done
        else
            lines+=" 'nameserver <dns-server>'"
        fi
        netcheck_fix "h:$(( ++s )). Write /etc/resolv.conf by hand:"
        netcheck_fix "c:printf '%s${nl}'${lines} > /etc/resolv.conf"
        netcheck_fix "h:$(( ++s )). Restart Docker, so the containers get the nameservers (restarts every container):"
        netcheck_fix "c:systemctl restart docker"
    fi
    netcheck_print_fix
    return 0
}

# =============================================================================
# Step 1 — Prerequisites
# =============================================================================

step_install_prerequisites() {
    print_section "Installing Prerequisites"

    local packages=(
        ca-certificates
        curl
        nfs-common             # NFS volume support for Docker
    )

    local to_install=()
    for pkg in "${packages[@]}"; do
        if pkg_installed "$pkg"; then
            ok "${pkg} already installed"
        else
            to_install+=("$pkg")
            info "${pkg} — will install"
        fi
    done

    if [[ ${#to_install[@]} -gt 0 ]]; then
        apt_update
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${to_install[@]}"
        ok "Installed: ${to_install[*]}"
    fi
}

# =============================================================================
# Step 2 — Docker Repository
# =============================================================================

step_add_docker_repo() {
    print_section "Docker APT Repository"

    local arch
    arch=$(dpkg --print-architecture)

    # Desired repository line — derived from the upstream distro/codename so
    # that derivatives like Linux Mint point at the correct Docker repo
    # (e.g. linux/ubuntu noble) instead of a non-existent one (linux/debian zena).
    local desired_line="deb [arch=${arch} signed-by=${DOCKER_KEYRING}] https://download.docker.com/linux/${DOCKER_DISTRO} ${DOCKER_CODENAME} stable"

    # Idempotent: if the existing source already matches, keep it.
    if [[ -f "$DOCKER_SOURCE" ]] && grep -qxF "$desired_line" "$DOCKER_SOURCE" \
        && [[ -s "$DOCKER_KEYRING" ]]; then
        ok "Docker repository already configured: ${DOCKER_DISTRO}/${DOCKER_CODENAME} (${arch})"
        return
    fi
    if [[ -f "$DOCKER_SOURCE" ]] && grep -qF "signed-by=${DOCKER_KEYRING_OLD}" "$DOCKER_SOURCE"; then
        info "Migrating the Docker key from ${DOCKER_KEYRING_OLD} to ${DOCKER_KEYRING}"
    elif [[ -f "$DOCKER_SOURCE" ]]; then
        warn "Existing ${DOCKER_SOURCE} differs (wrong distro/codename?) — rewriting"
    fi

    install -m 0755 -d /etc/apt/keyrings

    # Docker's key is ASCII-armored; apt reads it directly from a .asc file,
    # so no gpg --dearmor (and no gnupg package) is needed.
    if [[ ! -s "$DOCKER_KEYRING" ]]; then
        info "Fetching Docker GPG key..."
        curl -fsSL "https://download.docker.com/linux/${DOCKER_DISTRO}/gpg" -o "$DOCKER_KEYRING"
        chmod a+r "$DOCKER_KEYRING"
        ok "GPG key saved to ${DOCKER_KEYRING}"
    fi

    echo "$desired_line" > "$DOCKER_SOURCE"
    ok "Repository added: ${DOCKER_DISTRO}/${DOCKER_CODENAME} (${arch})"

    # The old dearmored key is unused once our source points at the .asc —
    # unless another source (e.g. a hand-made docker.sources) still uses it.
    if [[ -f "$DOCKER_KEYRING_OLD" ]]; then
        if grep -rqsF "$DOCKER_KEYRING_OLD" /etc/apt/sources.list /etc/apt/sources.list.d/; then
            info "Keeping ${DOCKER_KEYRING_OLD} — still referenced by another apt source"
        else
            rm -f "$DOCKER_KEYRING_OLD"
            ok "Removed old key ${DOCKER_KEYRING_OLD}"
        fi
    fi

    apt_update
    if ! apt-cache show docker-ce &>/dev/null; then
        die "docker-ce is not available — check the Docker repository for ${DOCKER_DISTRO}/${DOCKER_CODENAME}"
    fi
}

# =============================================================================
# Step 3 — Install Docker CE
# =============================================================================

step_install_docker() {
    print_section "Installing Docker CE"

    local packages=(
        docker-ce
        docker-ce-cli
        containerd.io
        docker-buildx-plugin
        docker-compose-plugin
    )

    # Install only what is missing. Upgrading here would restart dockerd (and
    # with it every container) on each re-run; package updates are the job
    # of update-system.
    local missing=()
    for pkg in "${packages[@]}"; do
        pkg_installed "$pkg" || missing+=("$pkg")
    done
    pkg_installed docker-ce || DOCKER_FRESH=true

    if [[ ${#missing[@]} -eq 0 ]]; then
        ok "Docker already installed: $(docker --version 2>/dev/null | awk '{print $3}' | tr -d ',') — updates are left to update-system"
    else
        info "Installing: ${missing[*]}"
        # The repository step skips apt-get update when the source was already
        # in place — the lists may then be stale or missing.
        $APT_UPDATED || apt_update
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}"
        ok "Docker CE installed: $(docker --version)"
    fi

    # Standalone docker-compose symlink (backwards compat). -L catches a
    # dangling link too, which -e alone reports as missing.
    local compose_link=/usr/local/bin/docker-compose
    if [[ -e "$compose_link" || -L "$compose_link" ]]; then
        ok "docker-compose symlink already exists"
    elif ln -s /usr/libexec/docker/cli-plugins/docker-compose "$compose_link" 2>/dev/null; then
        ok "Symlink created: docker-compose → docker compose plugin"
    else
        warn "Could not create ${compose_link} — use 'docker compose' instead"
    fi
}

# =============================================================================
# Step 4 — daemon.json
# =============================================================================

step_configure_daemon() {
    print_section "Docker Daemon Configuration"

    mkdir -p /etc/docker

    # Merge our keys into the existing file instead of replacing it: other
    # scripts own keys too (install-log.sh --docker sets the fluentd
    # log-driver), and existing address pools must not move.
    local merged
    merged=$(net_py merge "$DAEMON_JSON" "$DOCKER_SUBNET_V4" "$DOCKER_POOL_SIZE" "$DOCKER_SUBNET_V6") \
        || die "Could not merge ${DAEMON_JSON} — is it valid JSON?"

    # Idempotent: only write if content differs (compare JSON semantically,
    # so formatting/whitespace differences don't trigger a rewrite)
    if [[ -f "$DAEMON_JSON" ]]; then
        local merged_norm current_norm
        merged_norm=$(python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin), sort_keys=True))' <<< "$merged")
        current_norm=$(net_py norm "$DAEMON_JSON")
        if [[ "$current_norm" == "$merged_norm" ]]; then
            ok "daemon.json already up to date — no changes"
            return
        fi
        # Backup existing before overwriting
        cp "$DAEMON_JSON" "${DAEMON_JSON}.bak.$(date +%Y%m%d%H%M%S)"
        warn "Existing daemon.json differs — backed up and updating"
    fi

    # Temp file + rename: a failed write never leaves a truncated daemon.json
    echo "$merged" >"${DAEMON_JSON}.tmp"
    mv -f "${DAEMON_JSON}.tmp" "$DAEMON_JSON"
    DAEMON_CHANGED=true
    ok "daemon.json written to ${DAEMON_JSON}"

    echo ""
    echo -e "${BLUE}  Content:${NC}"
    sed 's/^/    /' "$DAEMON_JSON"
    echo ""
}

# =============================================================================
# Step 5 — Enable & Start Docker
# =============================================================================

step_enable_docker() {
    print_section "Enabling Docker Service"

    systemctl enable --quiet docker

    # live-restore is off: a restart stops and restarts every container, so
    # only restart when there is something new to load.
    if $DAEMON_CHANGED || $DOCKER_FRESH; then
        info "Restarting Docker to load ${DAEMON_JSON}..."
        systemctl restart docker
    elif ! systemctl is-active --quiet docker; then
        systemctl start docker
    else
        ok "No changes — Docker not restarted"
    fi

    if systemctl is-active --quiet docker; then
        ok "Docker service is running"
    else
        die "Docker failed to start — check: journalctl -u docker"
    fi
}

# =============================================================================
# Step 6 — Verify
# =============================================================================

step_verify() {
    print_section "Verification"

    ok "Docker:         $(docker --version)"
    ok "Docker Compose: $(docker compose version)"
    ok "containerd:     $(containerd --version 2>/dev/null | head -1)"

    echo ""
    info "Docker info summary:"
    docker info 2>/dev/null | grep -E \
        'Server Version|Storage Driver|Logging Driver|Cgroup|IPv6|Default Address|Base:' \
        | sed 's/^/    /'
}

# =============================================================================
# Summary
# =============================================================================

netcheck_summary() {
    case "$NETCHECK_STATE" in
        warnings) echo "${#NETCHECK_WARN[@]} warning(s) — fix below" ;;
        *)        echo "$NETCHECK_STATE" ;;
    esac
}

step_summary() {
    print_section "Summary"
    echo ""
    echo -e "  ${GREEN}${BOLD}✓ Docker CE installation complete!${NC}"
    echo ""

    local log_driver
    log_driver=$(net_py key "$DAEMON_JSON" log-driver)
    [[ "$log_driver" == "fluentd" ]] && log_driver+="  (Fluent Bit, install-log.sh --docker)"

    printf "  ${BOLD}%-28s${NC} %s\n" "Primary IP:"       "${PRIMARY_IP}"
    printf "  ${BOLD}%-28s${NC} %s\n" "IPv4 pool:"        "${DOCKER_POOLS_ALL}"
    printf "  ${BOLD}%-28s${NC} %s\n" "IPv6 pool:"        "${DOCKER_SUBNET_V6}"
    printf "  ${BOLD}%-28s${NC} %s\n" "Log driver:"       "${log_driver:-json-file}"
    printf "  ${BOLD}%-28s${NC} %s\n" "daemon.json:"      "${DAEMON_JSON}"
    printf "  ${BOLD}%-28s${NC} %s\n" "nfs-common:"       "installed (NFS volume support)"
    printf "  ${BOLD}%-28s${NC} %s\n" "docker-compose:"   "/usr/local/bin/docker-compose → plugin"
    printf "  ${BOLD}%-28s${NC} %s\n" "Log:"              "${LOG_FILE}"
    printf "  ${BOLD}%-28s${NC} %s\n" "Boot network check:" "$(netcheck_summary)"
    echo ""

    # Repeat the boot network findings: the early output scrolled away
    local l
    for l in "${NETCHECK_WARN[@]}"; do warn "$l"; done
    for l in "${NETCHECK_INFO[@]}"; do info "$l"; done
    netcheck_print_fix
    [[ ${#NETCHECK_WARN[@]} -eq 0 && ${#NETCHECK_INFO[@]} -eq 0 ]] || echo ""

    # Example subnets from this host's own ranges: the last network of the
    # IPv4 pool (Docker skips subnets already in use when it allocates) and
    # a sibling of fixed-cidr-v6, so neither collides with docker0.
    local example ex_v4 ex_v6
    example=$(net_py example "$DOCKER_SUBNET_V4" "$DOCKER_POOL_SIZE" "$DOCKER_SUBNET_V6" 2>/dev/null) || example=""
    ex_v4=$(sed -n 1p <<< "$example")
    ex_v6=$(sed -n 2p <<< "$example")
    info "Create the traefik_proxy network when setting up Traefik:"
    echo -e "     ${CYAN}docker network create --driver=bridge --ipv6 \\"
    [[ -n "$ex_v4" ]] && echo -e "       --subnet=${ex_v4} \\"
    [[ -n "$ex_v6" ]] && echo -e "       --subnet=${ex_v6} \\"
    echo -e "       traefik_proxy${NC}"
    echo ""
}

# =============================================================================
# Parse Arguments
# =============================================================================

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --subnet|--subnet6)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || die "$1 needs a value (use --help)"
                if [[ "$1" == "--subnet" ]]; then OPT_SUBNET="$2"; else OPT_SUBNET6="$2"; fi
                shift 2 ;;
            -h|--help)  usage 0 ;;
            *) die "Unknown argument: $1 (use --help)" ;;
        esac
    done
}

# =============================================================================
# Main
# =============================================================================

main() {
    # Parsed before the root check so --help works as a normal user
    parse_args "$@"

    [[ "$EUID" -eq 0 ]] || die "This script must be run as root."

    log_init

    print_header "dataCore — Docker CE Installation"
    detect_os
    step_detect_network
    # Check only: whatever happens in it, the installation goes on
    step_check_boot_network \
        || { NETCHECK_STATE="failed"; warn "Boot network check failed — skipped"; }
    step_install_prerequisites
    step_add_docker_repo
    step_install_docker
    step_configure_daemon
    step_enable_docker
    step_verify
    step_summary
}

# Not run when sourced (tests load the functions)
[[ "${BASH_SOURCE[0]}" != "$0" ]] || main "$@"
