# shellcheck shell=bash
# =============================================================================
# Shared helpers of the install-* scripts — sourced, not executed.
#
# The caller sets LOG_TAG (and LOG_FILE, if not the default) before sourcing,
# and calls log_init once it runs as root. The scripts are called through
# symlinks in /usr/bin, so they source this file by their resolved path:
#   source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"
# =============================================================================

# shellcheck disable=SC2034  # colors are used by the sourcing scripts
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
# shellcheck disable=SC2034
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

# "su" without "-" keeps a user PATH without the admin tools
case ":${PATH}:" in
    *:/usr/sbin:*) ;;
    *) export PATH="${PATH}:/usr/local/sbin:/usr/sbin:/sbin" ;;
esac

LOG_FILE="${LOG_FILE:-/var/log/datacore-install.log}"
LOG_TAG="${LOG_TAG:-$(basename "$0" .sh)}"

# Root-only: the log holds what the scripts report, which can be sensitive.
# Also tightens a log that earlier versions created world-readable.
log_init() {
    mkdir -p "$(dirname "$LOG_FILE")"
    [[ -e "$LOG_FILE" ]] || install -m 600 /dev/null "$LOG_FILE"
    chmod 600 "$LOG_FILE"
    echo "=== ${LOG_TAG}.sh === $(date)" >>"$LOG_FILE"
}

# Silently skipped where the log cannot be written (no root yet, --help)
log() {
    [[ -w "$LOG_FILE" || ( ! -e "$LOG_FILE" && -w "$(dirname "$LOG_FILE")" ) ]] || return 0
    echo "$(date '+%Y-%m-%d %H:%M:%S') [${LOG_TAG}] $*" >>"$LOG_FILE"
}

ok()   { echo -e "  ${GREEN}✓${NC}  $1"; log "[OK]   $1"; }
info() { echo -e "  ${CYAN}ℹ${NC}  $1"; log "[INFO] $1"; }
warn() { echo -e "  ${YELLOW}⚠${NC}  $1"; log "[WARN] $1"; }
err()  { echo -e "  ${RED}✗${NC}  $1"; log "[ERR]  $1"; }
die()  { err "$1"; echo ""; exit 1; }
cmd()  { echo -e "    ${CYAN}$1${NC}"; }

# Boxed title, e.g. print_header "dataCore — SSH Setup & Hardening"
print_header() {
    local width=58 title="$1" pad left
    pad=$(( width - ${#title} ))
    (( pad < 0 )) && pad=0
    left=$(( pad / 2 ))
    # install-linux runs several scripts in a row and keeps their output
    [[ "${DATACORE_NO_CLEAR:-}" == 1 ]] || clear 2>/dev/null || true
    echo -e "${CYAN}${BOLD}"
    echo "  ╔$(printf '═%.0s' $(seq 1 "$width"))╗"
    printf '  ║%*s%s%*s║\n' "$left" "" "$title" "$(( pad - left ))" ""
    echo "  ╚$(printf '═%.0s' $(seq 1 "$width"))╝"
    echo -e "${NC}"
}

print_section() {
    echo ""
    echo -e "${BLUE}${BOLD}▶ $1${NC}"
    echo -e "${BLUE}$(printf '─%.0s' {1..60})${NC}"
}

# Fully installed? `dpkg -l` also succeeds for removed packages whose config
# is still on disk (state "rc"), which would skip a needed install.
pkg_installed() {
    [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null)" == "install ok installed" ]]
}

# apt-get update that only warns: a broken third-party repository must not
# stop an installation that does not need it.
apt_update() {
    local errfile
    errfile=$(mktemp)
    # shellcheck disable=SC2034  # read by install-docker
    APT_UPDATED=true
    # An unreachable mirror is only a warning for apt-get (exit code 0)
    if apt-get update -qq 2>"$errfile" \
        && ! grep -qE '^W:.*(https?|cdrom|file|mirror)[+:]' "$errfile"; then
        rm -f "$errfile"
        return 0
    fi
    warn "apt-get update reported errors — a broken third-party repo, or no network/DNS:"
    grep -E '^(E|W):' "$errfile" | sed 's/^/      /' || sed 's/^/      /' "$errfile"
    rm -f "$errfile"
    return 0
}

# =============================================================================
# ifupdown config parser (install-docker, install-network, install-linux)
# =============================================================================

# Print what ifupdown configures for <iface>, reading
# <root>/etc/network/interfaces and every file it sources. One record a line:
#   file <file>             every file read, also those without <iface>
#   iface <method> <file>   "iface <iface> inet <method>"
#   iface6 <method> <file>  "iface <iface> inet6 <method>"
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
    echo "file ${file}"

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
                elif [[ "${w[1]:-}" == "$iface" && "${w[2]:-}" == inet6 ]]; then
                    echo "iface6 ${w[3]:-unknown} ${file}"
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
