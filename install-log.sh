#!/usr/bin/env bash

# =============================================================================
# install-log.sh — dataCore Fluent Bit Log Agent Installation
# =============================================================================
# Usage: install-log.sh --host <openobserve-host> [options]
#        install-log.sh --update [options]
#
# What this script does:
# 1. Detect host IP and VLAN
# 2. Prompt for / accept OpenObserve credentials
# 3. Install Fluent Bit via APT
# 4. Write /etc/fluent-bit/datacore.conf + datacore.env (our own files)
# 5. Deploy relevant conf.d configs based on host type flags
# 6. Point the service at our config via a systemd drop-in
# 7. [--docker] Configure Docker fluentd logging driver
# 8. Enable & start Fluent Bit
#
# The package config /etc/fluent-bit/fluent-bit.conf is NEVER touched. It is a
# dpkg conffile: editing it makes every `apt upgrade` (e.g. via update-system)
# stop on a "modified configuration file" conflict. Instead we keep our config
# beside it and override ExecStart in a systemd drop-in, which no package can
# overwrite. An older install that still owns fluent-bit.conf is migrated back
# to the packaged version automatically.
#
# Files owned by this script:
#   /etc/fluent-bit/datacore.conf                     main config (no secrets)
#   /etc/fluent-bit/datacore.env                      credentials, chmod 600
#   /etc/fluent-bit/datacore-parsers.conf             custom parsers
#   /etc/fluent-bit/conf.d/*.conf                     inputs/outputs per source
#   /var/lib/fluent-bit/storage/                      on-disk buffer (storage.path)
#   /var/lib/fluent-bit/systemd.db                    journal cursor (linux.conf)
#   /var/lib/fluent-bit/proxmox.db                    tail offsets (proxmox.conf)
#   /etc/systemd/system/fluent-bit.service.d/datacore.conf   ExecStart override
#
# Required:
#   --host <fqdn>     OpenObserve endpoint, e.g. log.geek.ch
#                     Always the Traefik FQDN, for internal hosts too: only
#                     the ingest endpoints (POST /api/<org>/<stream>/_json)
#                     are public, UI and the rest of the API are internal-only.
#                     The container publishes no host port, and Traefik routes
#                     on Host(log.geek.ch) — so the internal name datacorelog
#                     does not work (no route, no matching TLS cert).
#
# Update an existing install:
#   --update          Re-deploy with the values of the current install: host,
#                     org and VLAN from datacore.conf, the source flags from its
#                     @INCLUDE lines, user and password from datacore.env (kept
#                     without a prompt). Options given as well override them or
#                     add a source, e.g. --update --unifi. Use it after
#                     update-scripts to roll out changed logconfs.
#
# Optional source flags:
#   --docker          Include Docker log collection (requires Docker)
#   --proxmox         Include Proxmox task log collection
#   --unifi           Include UniFi syslog receiver (UDP 5140)
#   --bmc             Include BMC/IPMI syslog receiver (UDP 5141)
#   --truenas         Include TrueNAS syslog receiver (UDP 5142)
#
# Optional overrides (otherwise prompted / auto-detected):
#   --user <email>    OpenObserve ingest user
#   --pass <secret>   OpenObserve ingest password (avoid on shared shells;
#                     better: $O2_PASSWORD in the environment). Without both,
#                     the password stored for the same user is kept, on a
#                     terminal after a prompt where Enter keeps it.
#   --ip <v4>         Host IP written to every record, instead of the current
#                     one: for a host that gets its static address at the
#                     next reboot (install-linux)
#   --vlan <id>       Override auto-detected VLAN
#   --org <name>      OpenObserve organization (default: default)
#   -h, --help        Show this help
#
# Re-running is safe and idempotent: datacore.conf is regenerated from scratch,
# so re-running with a different --host switches the target and restarts the
# service. Docker is only restarted when --docker had to change daemon.json.
#
# Examples:
#   install-log.sh --host log.geek.ch --docker
#   install-log.sh --host log.it-processing.ch --docker --proxmox
#   install-log.sh --host log.geek.ch --unifi --user o2-agent@geek.ch
#   install-log.sh --update
#
# Repository: https://github.com/dataCore/bash-scripts-collection
# =============================================================================

set -euo pipefail

# Output helpers, log and apt_update (lib/common.sh)
LOG_TAG="install-log"
# shellcheck source=lib/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"

# --------------- Paths --------------------------------------------------------
PKG_CONF="/etc/fluent-bit/fluent-bit.conf"      # package conffile — never edited
DC_CONF="/etc/fluent-bit/datacore.conf"
DC_ENV="/etc/fluent-bit/datacore.env"
DC_PARSERS="/etc/fluent-bit/datacore-parsers.conf"
CONFD="/etc/fluent-bit/conf.d"
PARSERS_CONF="/etc/fluent-bit/parsers.conf"
DROPIN_DIR="/etc/systemd/system/fluent-bit.service.d"
DROPIN="${DROPIN_DIR}/datacore.conf"
DAEMON_JSON="/etc/docker/daemon.json"
FB_KEYRING="/etc/apt/keyrings/fluentbit.asc"
PROXMOX_DB="/var/lib/fluent-bit/proxmox.db"
PROXMOX_DB_OLD="/var/log/fluent-bit-proxmox.db"   # location before 2026-10
STORAGE_DIR="/var/lib/fluent-bit/storage"       # filesystem buffer (storage.path)
LOG_FILE="/var/log/datacore-install.log"
# Resolve real script location even when called via symlink (e.g. from link.sh)
SOURCE="${BASH_SOURCE[0]}"
while [[ -L "$SOURCE" ]]; do
    DIR="$(cd "$(dirname "$SOURCE")" && pwd)"
    SOURCE="$(readlink "$SOURCE")"
    [[ "$SOURCE" != /* ]] && SOURCE="$DIR/$SOURCE"
done
SCRIPT_DIR="$(cd "$(dirname "$SOURCE")" && pwd)"

# --------------- Flags & Defaults ---------------------------------------------
OPT_DOCKER=false
OPT_PROXMOX=false
OPT_UNIFI=false
OPT_BMC=false
OPT_TRUENAS=false
OPT_UPDATE=false

O2_HOST=""
O2_USER=""
O2_PASSWD=""
O2_ORG=""              # empty: from datacore.conf with --update, else "default"
VLAN_OVERRIDE=""
IP_OVERRIDE=""

# Filled in by the detection steps
HOST_IP=""
VLAN=""
FB_BIN=""
REPO_ID=""
REPO_CODENAME=""
DOCKER_CHANGED=false    # daemon.json was written by this run

# =============================================================================
# Helpers
# =============================================================================
# Tolerate a non-writable log (e.g. an arg error hit as a normal user).
# The writability test has to come first: a failing >> redirect reports to the
# terminal before an inline 2>/dev/null would take effect.
usage() {
    # Print the header comment block only: start at the first comment line
    # after the shebang, stop at the first non-comment line after that.
    awk 'NR==1 {next} /^#/ {started=1; sub(/^# ?/, ""); print; next} started {exit}' "$0"
    exit "${1:-0}"
}

# Run `apt-get update` but do not abort the whole install if an unrelated
# third-party repository is broken — we verify the package we actually need
# is available before installing.

# =============================================================================
# Parse Arguments
# =============================================================================
# An option at the end of the line used to fail with bash's "shift count"
# error, and "--host --docker" silently took "--docker" as the host.
# A password may start with "--", so --pass only needs a non-empty value.
need_value() {
    [[ $# -ge 2 && -n "$2" ]] || die "$1 needs a value (use --help)"
    [[ "$1" == "--pass" || "$2" != --* ]] || die "$1 needs a value, got option $2 (use --help)"
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --host)      need_value "$@"; O2_HOST="$2"; shift 2 ;;
            --user)      need_value "$@"; O2_USER="$2"; shift 2 ;;
            --pass)      need_value "$@"; O2_PASSWD="$2"; shift 2 ;;
            --org)       need_value "$@"; O2_ORG="$2"; shift 2 ;;
            --ip)        need_value "$@"; IP_OVERRIDE="$2"; shift 2 ;;
            --vlan)      need_value "$@"; VLAN_OVERRIDE="$2"; shift 2 ;;
            --docker)    OPT_DOCKER=true; shift ;;
            --proxmox)   OPT_PROXMOX=true; shift ;;
            --unifi)     OPT_UNIFI=true; shift ;;
            --bmc)       OPT_BMC=true; shift ;;
            --truenas)   OPT_TRUENAS=true; shift ;;
            --update)    OPT_UPDATE=true; shift ;;
            -h|--help)   usage 0 ;;
            *) die "Unknown argument: $1 (use --help)" ;;
        esac
    done

    # Accept a pasted URL too: the script adds https:// itself, so
    # "https://log.geek.ch/" would otherwise become "https://https://log.geek.ch/".
    O2_HOST="${O2_HOST#*://}"
    O2_HOST="${O2_HOST%/}"
    # With --update the host may come from datacore.conf (read after the
    # root check, see load_existing_install)
    $OPT_UPDATE || [[ -n "$O2_HOST" ]] || die "Missing required --host <fqdn>. Use --help for usage."
}

# A value set with "@SET <name>=..." in datacore.conf
conf_value() {
    sed -n "s/^@SET $1=//p" "$DC_CONF" | head -1
}

# --update: take every value not given on the command line from the current
# install. Source flags are only ever added: a source given on the command
# line is enabled, one included today stays enabled.
load_existing_install() {
    $OPT_UPDATE || return 0
    print_section "Existing Install"

    [[ -r "$DC_CONF" ]] || die "--update needs an existing ${DC_CONF}. Run with --host <fqdn> [options] instead."

    [[ -n "$O2_HOST" ]] || O2_HOST=$(conf_value o2_host)
    [[ -n "$O2_HOST" ]] || die "No o2_host in ${DC_CONF}. Run with --host <fqdn> [options] instead."
    [[ -n "$O2_ORG" ]] || O2_ORG=$(conf_value o2_org)
    # The stored VLAN keeps a manual --vlan of the first run
    [[ -n "$VLAN_OVERRIDE" ]] || VLAN_OVERRIDE=$(conf_value vlan)

    local src
    for src in docker proxmox unifi bmc truenas; do
        grep -q "^@INCLUDE .*/${src}\.conf\s*$" "$DC_CONF" || continue
        case "$src" in
            docker)  OPT_DOCKER=true ;;
            proxmox) OPT_PROXMOX=true ;;
            unifi)   OPT_UNIFI=true ;;
            bmc)     OPT_BMC=true ;;
            truenas) OPT_TRUENAS=true ;;
        esac
    done

    [[ -n "$O2_USER" ]] || O2_USER=$(env_value o2_user)

    local flags=""
    $OPT_DOCKER  && flags+=" --docker"
    $OPT_PROXMOX && flags+=" --proxmox"
    $OPT_UNIFI   && flags+=" --unifi"
    $OPT_BMC     && flags+=" --bmc"
    $OPT_TRUENAS && flags+=" --truenas"
    ok "Values from ${DC_CONF}: --host ${O2_HOST} --org ${O2_ORG:-default} --vlan ${VLAN_OVERRIDE:-auto}${flags}"
    [[ -z "$O2_USER" ]] || ok "User from ${DC_ENV}: ${O2_USER}"
}

# =============================================================================
# Step 0 — Detect Network
# =============================================================================
step_detect_network() {
    print_section "Network Detection"

    if [[ -n "$IP_OVERRIDE" ]]; then
        [[ "$IP_OVERRIDE" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "--ip ${IP_OVERRIDE}: not an IPv4 address"
        HOST_IP="$IP_OVERRIDE"
    else
        HOST_IP=$(ip -4 addr show scope global up \
            | awk '/inet / {print $2}' \
            | head -1 | cut -d/ -f1)
    fi
    [[ -n "$HOST_IP" ]] || die "Could not detect primary IPv4 address."

    if [[ -n "$VLAN_OVERRIDE" ]]; then
        VLAN="$VLAN_OVERRIDE"
        ok "Primary IP:    ${BOLD}${HOST_IP}${NC}"
        ok "VLAN (manual): ${BOLD}${VLAN}${NC}"
    else
        VLAN=$(echo "$HOST_IP" | awk -F. '{print $3}')
        ok "Primary IP:   ${BOLD}${HOST_IP}${NC}"
        ok "VLAN (auto):  ${BOLD}${VLAN}${NC}"
        echo ""
        warn "If the VLAN is wrong, re-run with --vlan <id> or edit the config later."
    fi

    ok "Target:       ${BOLD}https://${O2_HOST}${NC} (org: ${O2_ORG})"
}

# A value from datacore.env, unescaped: the file quotes it and escapes only
# \" and \\ (see step_deploy_config), which is all systemd interprets.
env_value() {
    local line
    line=$(grep -m1 "^$1=" "$DC_ENV" 2>/dev/null) || return 0
    line="${line#*=}"
    line="${line#\"}"
    line="${line%\"}"
    printf '%s' "$line" | sed 's/\\\(.\)/\1/g'
}

# =============================================================================
# Step 1 — Credentials
# =============================================================================
step_get_credentials() {
    print_section "OpenObserve Credentials"

    if [[ -z "$O2_USER" ]]; then
        read -rp "  OpenObserve user (e.g. o2-agent@example.ch): " O2_USER
        [[ -n "$O2_USER" ]] || die "User cannot be empty."
    else
        ok "User: ${O2_USER} (from --user)"
    fi

    # Password: --pass, else $O2_PASSWORD, else the one stored for the same
    # user in datacore.env (on a terminal: Enter keeps it), else a prompt
    local stored=""
    [[ -r "$DC_ENV" && "$(env_value o2_user)" == "$O2_USER" ]] && stored=$(env_value o2_passwd)
    if [[ -n "$O2_PASSWD" ]]; then
        ok "Password: (from --pass)"
    elif [[ -n "${O2_PASSWORD:-}" ]]; then
        O2_PASSWD="$O2_PASSWORD"
        ok "Password: (from \$O2_PASSWORD)"
    elif [[ -n "$stored" ]] && { $OPT_UPDATE || [[ ! -t 0 ]]; }; then
        O2_PASSWD="$stored"
        ok "Password: stored for ${O2_USER} kept"
    elif [[ -t 0 ]]; then
        if [[ -n "$stored" ]]; then
            read -rsp "  OpenObserve password (Enter = keep stored): " O2_PASSWD
            echo ""
            [[ -n "$O2_PASSWD" ]] || { O2_PASSWD="$stored"; ok "Password: stored for ${O2_USER} kept"; }
        else
            read -rsp "  OpenObserve password: " O2_PASSWD
            echo ""
        fi
        [[ -n "$O2_PASSWD" ]] || die "Password cannot be empty."
    else
        die "No password: use \$O2_PASSWORD or --pass (no terminal to ask)."
    fi

    echo ""
    info "Verifying credentials against https://${O2_HOST}..."
    local http_status
    # Check against the ingest endpoint with an empty batch: it is the only
    # part of the API reachable from every network (the rest is internal-only,
    # a host outside those ranges would get 403 with valid credentials). An
    # empty array writes nothing and creates no stream; bad credentials -> 401.
    # Pass credentials via stdin config so they don't show up in the process
    # list. A quoted curl config value takes \" and \\ escapes, like the env
    # file below. On a connection error curl still prints "000" through -w,
    # so a fallback must not append a second one.
    local esc_creds
    esc_creds=$(printf '%s' "${O2_USER}:${O2_PASSWD}" | sed 's/[\\"]/\\&/g')
    http_status=$(curl -s -o /dev/null -w "%{http_code}" \
        --connect-timeout 10 --max-time 30 \
        --config - \
        -X POST -H "Content-Type: application/json" -d '[]' \
        "https://${O2_HOST}/api/${O2_ORG}/syslog/_json" \
        <<< "user = \"${esc_creds}\"") || true
    [[ -n "$http_status" ]] || http_status="000"

    if [[ "$http_status" == "200" ]]; then
        ok "Credentials verified successfully"
    else
        die "Credential check failed (HTTP ${http_status}). Check --host / user / password."
    fi
}

# =============================================================================
# Step 2 — Install Fluent Bit
# =============================================================================
# Resolve the upstream distro Fluent Bit actually publishes packages for and
# set REPO_ID / REPO_CODENAME. Derivatives such as Linux Mint carry their own
# codename (e.g. "zena"), which has no repo at packages.fluentbit.io — their
# os-release names the upstream base in UBUNTU_CODENAME / DEBIAN_CODENAME.
detect_os() {
    local os_release="${OS_RELEASE:-/etc/os-release}"
    [[ -f "$os_release" ]] || die "Cannot detect OS: ${os_release} not found"
    # shellcheck source=/dev/null
    source "$os_release"

    local os_id="${ID:-unknown}"
    local os_codename="${VERSION_CODENAME:-}"
    info "Detected OS: ${os_id} ${VERSION_ID:-?} (${os_codename:-?})"

    case "$os_id" in
        debian|ubuntu)
            REPO_ID="$os_id"
            REPO_CODENAME="$os_codename"
            ;;
        linuxmint|lmde)
            if [[ -n "${UBUNTU_CODENAME:-}" ]]; then
                REPO_ID="ubuntu"
                REPO_CODENAME="${UBUNTU_CODENAME}"
            elif [[ -n "${DEBIAN_CODENAME:-}" ]]; then
                REPO_ID="debian"
                REPO_CODENAME="${DEBIAN_CODENAME}"
            else
                die "Linux Mint detected but os-release names no upstream codename."
            fi
            ;;
        *)
            if [[ "${ID_LIKE:-}" == *ubuntu* ]]; then
                REPO_ID="ubuntu"
                REPO_CODENAME="${UBUNTU_CODENAME:-$os_codename}"
            elif [[ "${ID_LIKE:-}" == *debian* ]]; then
                REPO_ID="debian"
                REPO_CODENAME="${DEBIAN_CODENAME:-$os_codename}"
            else
                die "Unsupported distribution: ${os_id}"
            fi
            ;;
    esac

    [[ -n "$REPO_CODENAME" ]] || die "Could not detect OS codename."
    [[ "$os_codename" == "$REPO_CODENAME" ]] \
        || info "Derivative ${os_id} (${os_codename}) -> using ${REPO_ID}/${REPO_CODENAME} packages"
}

# Hand /etc/fluent-bit/fluent-bit.conf back to dpkg.
# Installs before mid-2026 generated our config into that path. Since it is a
# conffile, every package upgrade then stopped on a conflict prompt (or left a
# .dpkg-dist behind). Restoring the packaged version ends that for good — our
# config now lives in datacore.conf and the service is pointed there by a
# systemd drop-in.
restore_package_config() {
    [[ -f "$PKG_CONF" ]] || return 0
    grep -q 'Generated by install-log.sh' "$PKG_CONF" 2>/dev/null || return 0

    warn "Legacy install detected: ${PKG_CONF} was generated by this script"
    local backup
    backup="${PKG_CONF}.datacore-legacy.$(date +%Y%m%d%H%M%S)"
    install -m 600 /dev/null "$backup"
    cat "$PKG_CONF" > "$backup"
    info "Backed up to ${backup} (chmod 600 — contains the old password)"

    # A kept-back upgrade leaves the packaged version next to the conffile.
    local candidate
    for candidate in "${PKG_CONF}.dpkg-dist" "${PKG_CONF}.dpkg-new"; do
        if [[ -f "$candidate" ]]; then
            mv "$candidate" "$PKG_CONF"
            ok "Package config restored from $(basename "$candidate")"
            return 0
        fi
    done

    # Otherwise let dpkg put the conffile back: it only restores a *missing*
    # conffile, and only when told to (--force-confmiss). Pinned to the
    # installed version: this script never upgrades Fluent Bit.
    rm -f "$PKG_CONF"
    if DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --reinstall \
        -o Dpkg::Options::=--force-confmiss \
        "fluent-bit=$(dpkg-query -W -f='${Version}' fluent-bit)" &>/dev/null \
        && [[ -f "$PKG_CONF" ]]; then
        ok "Package config restored by reinstalling fluent-bit"
    else
        warn "Could not restore ${PKG_CONF} — the file stays absent."
        warn "That is harmless (nothing reads it), and dpkg will not prompt for it."
    fi
}

# The Debian/Ubuntu package installs into /opt; some builds add a symlink.
detect_fluent_bit_bin() {
    local candidate
    for candidate in /opt/fluent-bit/bin/fluent-bit "$(command -v fluent-bit || true)"; do
        if [[ -n "$candidate" && -x "$candidate" ]]; then
            FB_BIN="$candidate"
            return 0
        fi
    done
    die "Could not locate the fluent-bit binary after installation."
}

step_install_fluent_bit() {
    print_section "Installing Fluent Bit"

    # The package binary lives in /opt and is not on PATH, so the version is
    # read from $FB_BIN. Updates are left to update-system, as in install-docker.
    if command -v fluent-bit &>/dev/null || [[ -x /opt/fluent-bit/bin/fluent-bit ]]; then
        restore_package_config
        detect_fluent_bit_bin
        ok "Fluent Bit already installed: $("$FB_BIN" --version 2>/dev/null | head -1) — updates are left to update-system"
        return
    fi

    info "Adding Fluent Bit APT repository..."
    # The key is ASCII-armored: apt reads it from a .asc file directly, so
    # no gpg --dearmor (gnupg is not installed on a minimal Debian).
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://packages.fluentbit.io/fluentbit.key -o "$FB_KEYRING"
    chmod a+r "$FB_KEYRING"

    detect_os

    echo "deb [signed-by=${FB_KEYRING}] \
https://packages.fluentbit.io/${REPO_ID}/${REPO_CODENAME} ${REPO_CODENAME} main" \
        | tee /etc/apt/sources.list.d/fluent-bit.list > /dev/null
    rm -f /usr/share/keyrings/fluentbit-keyring.gpg   # dearmored key of older installs
    ok "Repository added: ${REPO_ID}/${REPO_CODENAME}"

    apt_update
    apt-cache show fluent-bit &>/dev/null \
        || die "fluent-bit is not available — check the Fluent Bit repository above"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq fluent-bit
    detect_fluent_bit_bin
    ok "Fluent Bit installed: $("$FB_BIN" --version 2>/dev/null | head -1)"
}

# =============================================================================
# Step 3 — Deploy dataCore Config
# =============================================================================
step_deploy_config() {
    print_section "Deploying dataCore Config"

    mkdir -p "$CONFD"
    # Also creates the parent /var/lib/fluent-bit, home of the systemd cursor DB
    install -d -m 750 "$STORAGE_DIR"

    # Credentials live in an env file read by systemd, not in the config:
    # that keeps datacore.conf readable for debugging and the secret in one
    # place. Fluent Bit resolves ${o2_user} / ${o2_passwd} from its environment
    # exactly like the @SET variables below.
    # systemd strips the quotes and processes \" and \\ inside them — it does
    # not expand $, backticks or anything else, so escaping those two is enough.
    local esc_user esc_passwd
    esc_user=$(printf '%s' "$O2_USER"   | sed 's/[\\"]/\\&/g')
    esc_passwd=$(printf '%s' "$O2_PASSWD" | sed 's/[\\"]/\\&/g')

    install -m 600 /dev/null "$DC_ENV"
    cat > "$DC_ENV" <<EOF
# OpenObserve ingest credentials for Fluent Bit
# Generated by install-log.sh on $(date '+%Y-%m-%d %H:%M:%S')
# Read by systemd (EnvironmentFile=) — see ${DROPIN}
o2_user="${esc_user}"
o2_passwd="${esc_passwd}"
EOF
    ok "Credentials written to ${DC_ENV} (chmod 600)"

    local includes=""
    includes+="@INCLUDE ${CONFD}/linux.conf\n"
    $OPT_DOCKER  && includes+="@INCLUDE ${CONFD}/docker.conf\n"
    $OPT_PROXMOX && includes+="@INCLUDE ${CONFD}/proxmox.conf\n"
    $OPT_UNIFI   && includes+="@INCLUDE ${CONFD}/unifi.conf\n"
    $OPT_BMC     && includes+="@INCLUDE ${CONFD}/bmc.conf\n"
    $OPT_TRUENAS && includes+="@INCLUDE ${CONFD}/truenas.conf\n"

    cat > "$DC_CONF" <<EOF
# =============================================================================
# Fluent Bit - dataCore Main Config
# Generated by install-log.sh on $(date '+%Y-%m-%d %H:%M:%S')
# Host: $(hostname) (${HOST_IP})
# Target: https://${O2_HOST} (org: ${O2_ORG})
#
# Do not edit — re-run install-log.sh instead. The packaged config
# ${PKG_CONF} is deliberately left untouched so package
# upgrades never conflict; the service is pointed here by ${DROPIN}.
# Credentials come from ${DC_ENV}.
# =============================================================================

[SERVICE]
    Flush           5
    Daemon          Off
    Log_Level       warn
    HTTP_Server     Off
    Parsers_File    ${PARSERS_CONF}
    Parsers_File    ${DC_PARSERS}
    # Buffer chunks on disk so a log server outage does not lose records.
    # Inputs opt in via "storage.type filesystem", outputs cap their backlog
    # with "storage.total_limit_size" (oldest chunks are dropped first).
    storage.path              ${STORAGE_DIR}
    storage.sync              normal
    storage.max_chunks_up     128
    storage.backlog.mem_limit 16M
    # A chunk cut off by a hard stop fails the format check at every start
    # and is never sent; drop it instead of logging the same error forever.
    storage.delete_irrecoverable_chunks on

# =============================================================================
# Host-specific settings
# =============================================================================
@SET o2_host=${O2_HOST}
@SET o2_org=${O2_ORG}
@SET host_ip=${HOST_IP}
@SET vlan=${VLAN}

# =============================================================================
# Load configs
# =============================================================================
$(echo -e "$includes")
EOF

    chmod 644 "$DC_CONF"
    ok "Main config written to ${DC_CONF}"
    ok "Package config ${PKG_CONF} left untouched"
}

# =============================================================================
# Step 4 — Deploy conf.d Configs
# =============================================================================
step_deploy_confd() {
    print_section "Deploying conf.d Configs"

    local confd_source="${SCRIPT_DIR}/logconfs"
    [[ -d "$confd_source" ]] || die "logconfs directory not found at ${confd_source}."

    cp "${confd_source}/datacore-parsers.conf" "$DC_PARSERS"
    ok "Deployed: datacore-parsers.conf"

    cp "${confd_source}/linux.conf" "${CONFD}/linux.conf"
    ok "Deployed: linux.conf"

    if $OPT_DOCKER; then
        cp "${confd_source}/docker.conf" "${CONFD}/docker.conf"
        ok "Deployed: docker.conf"
    fi
    if $OPT_PROXMOX; then
        cp "${confd_source}/proxmox.conf" "${CONFD}/proxmox.conf"
        ok "Deployed: proxmox.conf"
    fi
    if $OPT_UNIFI; then
        cp "${confd_source}/unifi.conf" "${CONFD}/unifi.conf"
        ok "Deployed: unifi.conf"
    fi
    if $OPT_BMC; then
        cp "${confd_source}/bmc.conf" "${CONFD}/bmc.conf"
        ok "Deployed: bmc.conf"
    fi
    if $OPT_TRUENAS; then
        cp "${confd_source}/truenas.conf" "${CONFD}/truenas.conf"
        ok "Deployed: truenas.conf"
    fi
}

# The files steps 3 and 4 overwrite. They are saved before and put back
# when the new config fails validation, so a rejected config never reaches
# the next service restart or reboot.
CONFIG_SNAPSHOT=""
snapshot_config() {
    CONFIG_SNAPSHOT=$(mktemp -d)
    local f
    # mkdir + cp instead of "cp --parents": an older coreutils on
    # dataCoreCode02 failed with "cp: 'etc/fluent-bit': No such file or
    # directory" there.
    for f in "$DC_ENV" "$DC_CONF" "$DC_PARSERS" "$CONFD"; do
        [[ -e "$f" ]] || continue
        mkdir -p "${CONFIG_SNAPSHOT}$(dirname "$f")"
        cp -a "$f" "${CONFIG_SNAPSHOT}${f}"
    done
    return 0
}

restore_config() {
    local f
    for f in "$DC_ENV" "$DC_CONF" "$DC_PARSERS" "$CONFD"; do
        rm -rf "$f"
        if [[ -e "${CONFIG_SNAPSHOT}${f}" ]]; then
            cp -a "${CONFIG_SNAPSHOT}${f}" "$f"
        fi
    done
}

# Runs before the drop-in, daemon.json and the service are touched.
step_validate_config() {
    print_section "Validating Config"

    # Same environment systemd will provide, so the dry-run sees real values
    if o2_user="$O2_USER" o2_passwd="$O2_PASSWD" \
        "$FB_BIN" -c "$DC_CONF" --dry-run &>/dev/null; then
        ok "Configuration validated successfully"
        rm -rf "$CONFIG_SNAPSHOT"
    else
        restore_config
        rm -rf "$CONFIG_SNAPSHOT"
        die "Configuration validation failed — previous config restored. Test: ${FB_BIN} -c ${DC_CONF} --dry-run"
    fi
}

# proxmox.conf kept its tail DB in /var/log until 2026-10; it belongs in
# /var/lib/fluent-bit with the other state. Copy the old DB over so the
# offsets survive and task lines already shipped are not sent again.
# Fluent Bit is stopped first: the DB is SQLite in WAL mode, and a copy
# taken while it writes can be inconsistent. Called from step 7 right before
# the restart, after the last check that can abort — a die() in between
# would otherwise leave the agent stopped.
migrate_proxmox_db() {
    [[ -f "$PROXMOX_DB_OLD" && ! -e "$PROXMOX_DB" ]] || return 0
    if systemctl is-active --quiet fluent-bit; then
        systemctl stop fluent-bit
    fi
    local suffix
    for suffix in "" -wal -shm; do
        [[ -f "${PROXMOX_DB_OLD}${suffix}" ]] || continue
        # A failed copy must not abort here: the service is stopped and the
        # restart below would never run. Fluent Bit then starts without
        # offsets (Read_from_Head Off), which only skips old task lines.
        if ! cp -p "${PROXMOX_DB_OLD}${suffix}" "${PROXMOX_DB}${suffix}"; then
            rm -f "$PROXMOX_DB" "${PROXMOX_DB}-wal" "${PROXMOX_DB}-shm"
            warn "Could not copy ${PROXMOX_DB_OLD}${suffix} — starting with a fresh tail DB"
            return 0
        fi
    done
    ok "Proxmox tail DB copied: ${PROXMOX_DB_OLD} -> ${PROXMOX_DB}"
    info "The old file is no longer used and can be removed: rm ${PROXMOX_DB_OLD}*"
}

# =============================================================================
# Step 5 — Systemd Drop-in
# =============================================================================
# The drop-in lives in /etc/systemd/system and survives every package upgrade,
# so the service keeps reading our config instead of the packaged one.
step_service_override() {
    print_section "Pointing the Service at Our Config"

    mkdir -p "$DROPIN_DIR"
    cat > "$DROPIN" <<EOF
# Fluent Bit — dataCore service override
# Generated by install-log.sh on $(date '+%Y-%m-%d %H:%M:%S')
# Runs Fluent Bit with our config instead of the packaged ${PKG_CONF}.
# The empty ExecStart= clears the unit's own command before setting ours.
# LimitNOFILE raises the soft limit from systemd's default of 1024, which
# tail inputs with many files can exhaust.
[Service]
LimitNOFILE=65536:524288
EnvironmentFile=${DC_ENV}
ExecStart=
ExecStart=${FB_BIN} -c ${DC_CONF}
EOF
    chmod 644 "$DROPIN"
    ok "Drop-in written to ${DROPIN}"

    systemctl daemon-reload
    ok "systemd configuration reloaded"
}

# =============================================================================
# Step 6 — Configure Docker Logging Driver (optional)
# =============================================================================
docker_uses_fluentd() {
    [[ -f "$DAEMON_JSON" ]] || return 1
    python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("log-driver") == "fluentd" else 1)' \
        "$DAEMON_JSON" 2>/dev/null
}

step_configure_docker() {
    if ! $OPT_DOCKER; then
        # Without --docker nothing listens on localhost:24224 any more. A
        # fluentd log-driver left over from an earlier --docker run then fills
        # its 1 MB async buffer and dockerd logs "Buffer full" for every
        # container line (seen on dataCoreLog03, 2026-09-28).
        if docker_uses_fluentd; then
            warn "${DAEMON_JSON} still uses the fluentd log-driver, but --docker is not set"
            warn "Nothing listens on localhost:24224 - container logs are dropped and dockerd floods the journal"
            warn "Either re-run with --docker, or set \"log-driver\": \"local\" (remove log-opts), restart Docker and recreate the containers"
        fi
        return 0
    fi
    print_section "Configuring Docker Logging Driver"

    command -v docker &>/dev/null || die "Docker is not installed. Run install-docker.sh first."

    if docker_uses_fluentd; then
        ok "Docker already configured with fluentd logging driver"
        return
    fi

    if [[ -f "$DAEMON_JSON" ]]; then
        cp "$DAEMON_JSON" "${DAEMON_JSON}.bak.$(date +%Y%m%d%H%M%S)"
        warn "Existing daemon.json backed up"
        python3 - <<PYEOF
import json, os
with open('${DAEMON_JSON}') as f:
    cfg = json.load(f)
cfg['log-driver'] = 'fluentd'
cfg['log-opts'] = {
    'fluentd-address': 'localhost:24224',
    'tag': 'docker.{{.Name}}',
    'fluentd-async': 'true'
}
# Temp file + rename: a failed write never leaves a truncated daemon.json
with open('${DAEMON_JSON}.tmp', 'w') as f:
    json.dump(cfg, f, indent=2)
os.replace('${DAEMON_JSON}.tmp', '${DAEMON_JSON}')
PYEOF
    else
        cat > "$DAEMON_JSON" <<EOF
{
  "log-driver": "fluentd",
  "log-opts": {
    "fluentd-address": "localhost:24224",
    "tag": "docker.{{.Name}}",
    "fluentd-async": "true"
  }
}
EOF
    fi
    DOCKER_CHANGED=true
    ok "Docker daemon.json configured with fluentd logging driver"
}

# =============================================================================
# Step 7 — Enable & Start Fluent Bit
# =============================================================================
step_enable_fluent_bit() {
    print_section "Enabling Fluent Bit Service"

    if $OPT_PROXMOX; then
        migrate_proxmox_db
    fi

    systemctl enable --quiet fluent-bit
    systemctl restart fluent-bit
    sleep 2

    if systemctl is-active --quiet fluent-bit; then
        ok "Fluent Bit service is running"
    else
        die "Fluent Bit failed to start — check: journalctl -u fluent-bit"
    fi

    # Confirm the running process actually uses our config, not the packaged one
    if systemctl show -p ExecStart --value fluent-bit | grep -q -- "$DC_CONF"; then
        ok "Service is running with ${DC_CONF}"
    else
        warn "Service does not seem to use ${DC_CONF} — check ${DROPIN}"
    fi

    # Only after a daemon.json change: with live-restore off a restart stops
    # every container, which a re-run on a configured host must not do.
    if $DOCKER_CHANGED; then
        info "Restarting Docker to activate fluentd logging driver..."
        systemctl restart docker
        ok "Docker restarted"
        warn "Restart your containers to activate the new logging driver:"
        cmd "cd /etc/docker-compose/<stack> && docker compose up -d"
    fi
}

# =============================================================================
# Summary
# =============================================================================
step_summary() {
    print_section "Summary"

    local active_configs="linux"
    $OPT_DOCKER  && active_configs+=", docker"
    $OPT_PROXMOX && active_configs+=", proxmox"
    $OPT_UNIFI   && active_configs+=", unifi"
    $OPT_BMC     && active_configs+=", bmc"
    $OPT_TRUENAS && active_configs+=", truenas"

    echo ""
    echo -e "  ${GREEN}${BOLD}✓ Fluent Bit installation complete!${NC}"
    echo ""
    printf "  ${BOLD}%-28s${NC} %s\n" "Host IP:"        "${HOST_IP}"
    printf "  ${BOLD}%-28s${NC} %s\n" "VLAN:"           "${VLAN}"
    printf "  ${BOLD}%-28s${NC} %s\n" "OpenObserve:"    "https://${O2_HOST} (org: ${O2_ORG})"
    printf "  ${BOLD}%-28s${NC} %s\n" "Active configs:" "${active_configs}"
    printf "  ${BOLD}%-28s${NC} %s\n" "Main config:"    "${DC_CONF}"
    printf "  ${BOLD}%-28s${NC} %s\n" "Credentials:"    "${DC_ENV}"
    printf "  ${BOLD}%-28s${NC} %s\n" "conf.d:"         "${CONFD}"
    printf "  ${BOLD}%-28s${NC} %s\n" "Service drop-in:" "${DROPIN}"
    printf "  ${BOLD}%-28s${NC} %s\n" "Log:"            "${LOG_FILE}"
    echo ""
    info "The packaged ${PKG_CONF} is untouched, so"
    info "update-system / apt upgrade will not stop on a config conflict."
    echo ""
    info "Verify locally — at Log_Level warn the journal stays quiet unless"
    info "something is wrong, so no output means the agent is healthy:"
    cmd "journalctl -u fluent-bit -f"
    cmd "logger 'install-log test'   # then confirm it in OpenObserve below"
    echo ""
    info "Verify in OpenObserve (from an admin host with UI access):"
    cmd "https://${O2_HOST} -> Logs -> syslog -> host = '$(hostname)'"
    echo ""
    info "Service commands:"
    cmd "systemctl status fluent-bit"
    echo ""
}

# =============================================================================
# Main
# =============================================================================
main() {
    # Parsed before the root check so --help works as a normal user
    parse_args "$@"

    [[ "$EUID" -eq 0 ]] || die "This script must be run as root."

    log_init

    print_header "dataCore — Fluent Bit Log Agent Installation"
    load_existing_install
    O2_ORG="${O2_ORG:-default}"
    step_detect_network
    step_get_credentials
    step_install_fluent_bit
    snapshot_config
    step_deploy_config
    step_deploy_confd
    step_validate_config
    step_service_override
    step_configure_docker
    step_enable_fluent_bit
    step_summary
}

main "$@"
