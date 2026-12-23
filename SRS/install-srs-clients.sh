#!/usr/bin/env bash
#
# install-srs-clients.sh
#
# Downloads and installs the database client components that the Idira
# Secrets Rotation Service (SRS) needs in order to rotate database
# credentials from a Linux SRS (Connector) server.
#
# Run on the SRS server itself. Can be run from a local copy or straight from
# curl. Run it as your normal user; it asks for sudo when it needs root:
#
#   # Interactive menu
#   curl -fsSL https://raw.githubusercontent.com/mscott83/CloudNative-Idira/main/SRS/install-srs-clients.sh | bash
#
#   # Non-interactive
#   curl -fsSL https://raw.githubusercontent.com/mscott83/CloudNative-Idira/main/SRS/install-srs-clients.sh | bash -s -- --clients oracle --yes
#
# Why not 'curl ... | sudo bash'? The menu would then be read through sudo's
# pseudo-terminal, and some sudo versions (notably sudo-rs, the default on
# Ubuntu 25.10+) never deliver the keystrokes, so the menu hangs. Instead the
# menu runs unprivileged and only the (non-interactive) install runs as root.
#
# Run with --help for all options.
#
# Everything is wrapped in functions and only invoked on the final line, so a
# truncated download over a pipe can never execute a partial script.

set -o errexit
set -o nounset
set -o pipefail

# All configuration and global state lives in load_config, not at the top
# level. When the script needs root it re-runs itself under sudo by piping
# its own function definitions (declare -f) to "sudo bash", so anything
# defined outside a function would be lost.
load_config() {
    SCRIPT_VERSION='1.2.3'
    SCRIPT_URL='https://raw.githubusercontent.com/mscott83/CloudNative-Idira/main/SRS/install-srs-clients.sh'

    # ---------------------------------------------------------------------------
    # Client catalogue
    #
    # To add a client: add its id to CLIENT_IDS, fill in CLIENT_NAME and
    # CLIENT_STATUS, and write an install_<id> function. Only clients with a
    # status of "available" can be selected.
    # ---------------------------------------------------------------------------
    CLIENT_IDS=(oracle mssql mysql mariadb postgresql db2 mongodb)

    declare -gA CLIENT_NAME=(
        [oracle]='Oracle Database (Instant Client + ODBC driver)'
        [mssql]='Microsoft SQL Server'
        [mysql]='MySQL'
        [mariadb]='MariaDB'
        [postgresql]='PostgreSQL'
        [db2]='IBM Db2'
        [mongodb]='MongoDB'
    )

    declare -gA CLIENT_STATUS=(
        [oracle]='available'
        [mssql]='planned'
        [mysql]='planned'
        [mariadb]='planned'
        [postgresql]='planned'
        [db2]='planned'
        [mongodb]='planned'
    )

    # ---------------------------------------------------------------------------
    # Oracle Instant Client (Linux x86-64)
    #
    # Pinned to a specific 21c release with SHA256 checksums taken from
    # https://www.oracle.com/database/technologies/instant-client/linux-x86-64-downloads.html
    # To move to a newer 21.x release, update the version, URLs and checksums.
    # ---------------------------------------------------------------------------
    ORACLE_IC_VERSION='21.24.0.0.0'
    ORACLE_IC_DIRNAME='instantclient_21_24'
    ORACLE_IC_BASE_URL='https://download.oracle.com/otn_software/linux/instantclient/2124000'
    ORACLE_IC_BASIC_ZIP='instantclient-basic-linux.x64-21.24.0.0.0dbru.zip'
    ORACLE_IC_BASIC_SHA256='e384447b08e8242b80b3f225703312e66c8fd522e1450c93f774b9545744d87e'
    ORACLE_IC_ODBC_ZIP='instantclient-odbc-linux.x64-21.24.0.0.0dbru.zip'
    ORACLE_IC_ODBC_SHA256='cd519ef276de540d652672fbe52f6edb62b8eb625e4d1755ed9a8a1e87cd98fc'
    ORACLE_IC_ODBC_LIB='libsqora.so.21.1'
    # Mirrors the name odbc_install.exe registers on Windows, so the same
    # connection string driver name can be used on Windows and Linux Connectors.
    ORACLE_ODBC_DRIVER_NAME="Oracle in ${ORACLE_IC_DIRNAME}"

    # ---------------------------------------------------------------------------
    # Defaults (overridable by flags or environment variables)
    # ---------------------------------------------------------------------------
    ORACLE_INSTALL_ROOT="${SRS_ORACLE_ROOT:-/opt/oracle}"
    SELECTED_CLIENTS="${SRS_CLIENTS:-}"
    ASSUME_YES="${SRS_ASSUME_YES:-false}"
    FORCE=false
    WORK_DIR=''
    PKG_MGR=''

    # ---------------------------------------------------------------------------
    # Output helpers
    # ---------------------------------------------------------------------------
    if [[ -t 1 ]]; then
        C_RESET=$'\e[0m'; C_BOLD=$'\e[1m'; C_RED=$'\e[31m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'; C_BLUE=$'\e[34m'
    else
        C_RESET=''; C_BOLD=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''
    fi

    # Runtime state
    PROMPT_HINT_SHOWN=false
    APT_UPDATED=false
    ELEVATED=false
    NO_SUDO=false
    APT_LOCK_TIMEOUT=900
    APT_OPTS=(-q -o "DPkg::Lock::Timeout=${APT_LOCK_TIMEOUT}")
}

info()  { echo "${C_BLUE}==>${C_RESET} $*"; }
ok()    { echo "${C_GREEN}  ✓${C_RESET} $*"; }
warn()  { echo "${C_YELLOW}  !${C_RESET} $*" >&2; }
die()   { echo "${C_RED}Error:${C_RESET} $*" >&2; exit 1; }

usage() {
    cat <<EOF
Idira SRS database client installer (Linux) v${SCRIPT_VERSION}

Usage: install-srs-clients.sh [options]

Options:
  -c, --clients LIST   Comma-separated clients to install (e.g. oracle).
                       Omit to choose from an interactive menu.
  -a, --all            Install every available client.
  -l, --list           List clients and their status, then exit.
  -y, --yes            Do not ask for confirmation.
  -f, --force          Re-download and reinstall even if already present.
      --oracle-root DIR
                       Where to install Oracle Instant Client (default: /opt/oracle).
  -V, --version        Show the script version.
      --no-sudo        Fail instead of elevating with sudo when not root.
  -h, --help           Show this help.

Environment variables (handy when piping from curl):
  SRS_CLIENTS          Same as --clients.
  SRS_ASSUME_YES=true  Same as --yes.
  SRS_ORACLE_ROOT      Same as --oracle-root.

Run as your normal user; the script elevates with sudo once you have made
your choices. It can also be run directly as root.

Examples:
  curl -fsSL <url> | bash                                  # interactive
  curl -fsSL <url> | bash -s -- --clients oracle --yes     # non-interactive
  curl -fsSL <url> | SRS_CLIENTS=oracle SRS_ASSUME_YES=true bash
EOF
}

list_clients() {
    local id
    printf '%-12s %-10s %s\n' 'ID' 'STATUS' 'DESCRIPTION'
    for id in "${CLIENT_IDS[@]}"; do
        printf '%-12s %-10s %s\n' "$id" "${CLIENT_STATUS[$id]}" "${CLIENT_NAME[$id]}"
    done
}

# ---------------------------------------------------------------------------
# Argument parsing and client selection
# ---------------------------------------------------------------------------
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -c|--clients)   [[ $# -ge 2 ]] || die "$1 needs a value"; SELECTED_CLIENTS="$2"; shift 2 ;;
            --clients=*)    SELECTED_CLIENTS="${1#*=}"; shift ;;
            -a|--all)       SELECTED_CLIENTS='all'; shift ;;
            -l|--list)      list_clients; exit 0 ;;
            -y|--yes)       ASSUME_YES=true; shift ;;
            -f|--force)     FORCE=true; shift ;;
            --oracle-root)  [[ $# -ge 2 ]] || die "$1 needs a value"; ORACLE_INSTALL_ROOT="$2"; shift 2 ;;
            --oracle-root=*) ORACLE_INSTALL_ROOT="${1#*=}"; shift ;;
            -V|--version)   echo "$SCRIPT_VERSION"; exit 0 ;;
            --no-sudo)      NO_SUDO=true; shift ;;
            --elevated)     ELEVATED=true; shift ;;   # internal: set by run_elevated
            -h|--help)      usage; exit 0 ;;
            *)              die "Unknown option: $1 (see --help)" ;;
        esac
    done
}

# Prompts read from stdin when it is a terminal (running a local copy). When
# the script itself arrives on stdin ('curl ... | bash'), they read from the
# controlling terminal instead.
have_tty() { [[ -t 0 ]] || { [[ -r /dev/tty ]] && { : < /dev/tty; } 2>/dev/null; }; }

prompt() {
    local message="$1" reply='' rest='' rc=0
    printf '%s' "$message" > /dev/tty
    if [[ -t 0 ]]; then
        IFS= read -r reply || reply=''
    else
        IFS= read -r -t 30 reply < /dev/tty || rc=$?
        if (( rc > 128 )); then
            # Timed out. Under 'curl | sudo bash' some sudo versions never relay
            # keystrokes to /dev/tty, so say how to work around it, then keep waiting.
            if [[ "$PROMPT_HINT_SHOWN" != 'true' ]]; then
                PROMPT_HINT_SHOWN=true
                {
                    echo
                    echo "${C_YELLOW}  No input received yet.${C_RESET} If you typed a choice and pressed Enter, your"
                    echo "  keystrokes are not reaching the script. This happens with 'curl | sudo bash'"
                    echo "  on some sudo versions (e.g. sudo-rs on Ubuntu 25.10+). Press Ctrl+Z, run"
                    echo "  'kill %1', then run the script WITHOUT sudo (it elevates itself):"
                    echo
                    echo "    curl -fsSL ${SCRIPT_URL} | bash"
                    echo
                    printf '%s' "$message"
                } > /dev/tty
            fi
            IFS= read -r rest < /dev/tty || rest=''
            reply+="$rest"
        fi
    fi
    printf '%s' "$reply"
}

interactive_select() {
    # Under 'curl ... | sudo bash' the menu would have to be read through sudo's
    # pseudo-terminal, which hangs with some sudo versions (e.g. sudo-rs, the
    # default on Ubuntu 25.10+). Refuse up front rather than hang.
    if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" && ! -t 0 ]]; then
        die "The interactive menu can't be used with 'curl ... | sudo bash'. Either run it
without sudo (it will ask for your password when needed):

    curl -fsSL ${SCRIPT_URL} | bash

or keep sudo and choose the clients up front:

    curl -fsSL ${SCRIPT_URL} | sudo bash -s -- --clients oracle"
    fi
    have_tty || die "No terminal available for the interactive menu. Pass --clients (or SRS_CLIENTS) instead."

    local available=() id i reply choice
    for id in "${CLIENT_IDS[@]}"; do
        if [[ "${CLIENT_STATUS[$id]}" == 'available' ]]; then available+=("$id"); fi
    done
    [[ ${#available[@]} -gt 0 ]] || die "No clients are currently available."

    {
        echo
        echo "${C_BOLD}Which database clients would you like to install?${C_RESET}"
        echo
        i=1
        for id in "${available[@]}"; do
            printf '  %d) %s\n' "$i" "${CLIENT_NAME[$id]}"
            i=$((i + 1))
        done
        echo '  a) All of the above'
        echo
        echo '  Not yet available:'
        for id in "${CLIENT_IDS[@]}"; do
            [[ "${CLIENT_STATUS[$id]}" == 'available' ]] || printf '     - %s\n' "${CLIENT_NAME[$id]}"
        done
        echo
    } > /dev/tty

    reply=$(prompt 'Enter numbers separated by spaces or commas (or "a" for all, "q" to quit): ')
    reply="${reply//,/ }"

    SELECTED_CLIENTS=''
    for choice in $reply; do
        case "$choice" in
            a|A) SELECTED_CLIENTS='all'; return ;;
            q|Q) echo 'Nothing selected, exiting.'; exit 0 ;;
            *[!0-9]*|'') die "Invalid choice: $choice" ;;
            *)
                choice=$((10#$choice))
                (( choice >= 1 && choice <= ${#available[@]} )) || die "Invalid choice: $choice"
                SELECTED_CLIENTS+="${available[$((choice - 1))]},"
                ;;
        esac
    done
    SELECTED_CLIENTS="${SELECTED_CLIENTS%,}"
    [[ -n "$SELECTED_CLIENTS" ]] || { echo 'Nothing selected, exiting.'; exit 0; }
}

# Normalises SELECTED_CLIENTS into the RESOLVED_CLIENTS array, validating each id.
resolve_clients() {
    RESOLVED_CLIENTS=()
    local id
    SELECTED_CLIENTS="${SELECTED_CLIENTS,,}"
    if [[ "$SELECTED_CLIENTS" == 'all' ]]; then
        for id in "${CLIENT_IDS[@]}"; do
            if [[ "${CLIENT_STATUS[$id]}" == 'available' ]]; then RESOLVED_CLIENTS+=("$id"); fi
        done
        return
    fi

    local requested
    IFS=', ' read -r -a requested <<< "$SELECTED_CLIENTS"
    for id in "${requested[@]}"; do
        [[ -n "$id" ]] || continue
        [[ -n "${CLIENT_STATUS[$id]+x}" ]] || die "Unknown client '$id'. Run with --list to see valid ids."
        [[ "${CLIENT_STATUS[$id]}" == 'available' ]] || die "Client '$id' (${CLIENT_NAME[$id]}) is not yet supported by this script."
        [[ " ${RESOLVED_CLIENTS[*]-} " == *" $id "* ]] || RESOLVED_CLIENTS+=("$id")
    done
    [[ ${#RESOLVED_CLIENTS[@]} -gt 0 ]] || die "No clients selected."
}

confirm() {
    [[ "$ASSUME_YES" == 'true' ]] && return 0
    have_tty || return 0   # Non-interactive with explicit selection: proceed.
    local reply
    reply=$(prompt "Proceed? [Y/n] ")
    [[ -z "$reply" || "$reply" =~ ^[Yy] ]] || { echo 'Aborted.'; exit 0; }
}

# ---------------------------------------------------------------------------
# System helpers
# ---------------------------------------------------------------------------
# Re-runs the install phase as root. All choices are passed as flags so the
# root process never needs keyboard input. The script may have arrived on a
# pipe, so there is no file to re-execute: rebuild it from the loaded
# function definitions instead (all state is created by load_config).
run_elevated() {
    [[ "$ELEVATED" != 'true' ]] || die "Still not root after elevating with sudo."
    [[ "$NO_SUDO" != 'true' ]] || die "This script must be run as root (--no-sudo was given)."
    command -v sudo >/dev/null 2>&1 || die "Not running as root and sudo is not installed. Re-run as root."

    local clients args rc=0
    clients="$(IFS=,; echo "${RESOLVED_CLIENTS[*]}")"
    args=(--elevated --yes --clients "$clients" --oracle-root "$ORACLE_INSTALL_ROOT")
    if [[ "$FORCE" == 'true' ]]; then args+=(--force); fi

    echo
    info "Switching to root with sudo to install (you may be asked for your password)"
    {
        echo 'set -o errexit -o nounset -o pipefail'
        declare -f
        echo 'main "$@"'
    } | sudo bash -s -- "${args[@]}" || rc=$?
    exit "$rc"
}

detect_platform() {
    [[ "$(uname -s)" == 'Linux' ]] || die "This script is for Linux SRS servers. Use Install-SrsClients.ps1 on Windows."

    local arch
    arch="$(uname -m)"
    [[ "$arch" == 'x86_64' ]] || die "Unsupported architecture '$arch'. Only x86_64 is supported."

    if command -v apt-get >/dev/null 2>&1; then
        PKG_MGR='apt'
    elif command -v dnf >/dev/null 2>&1; then
        PKG_MGR='dnf'
    elif command -v yum >/dev/null 2>&1; then
        PKG_MGR='yum'
    elif command -v zypper >/dev/null 2>&1; then
        PKG_MGR='zypper'
    else
        die "No supported package manager found (apt, dnf, yum or zypper)."
    fi

    local pretty='unknown'
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        pretty="$(. /etc/os-release && echo "${PRETTY_NAME:-$ID}")"
    fi
    info "Detected ${pretty} (${arch}), package manager: ${PKG_MGR}"
}

# On a freshly booted VM, unattended-upgrades / cloud-init often hold the apt
# lock for several minutes. apt-get waits for the dpkg lock itself (and says
# who holds it) when given DPkg::Lock::Timeout; apt-get update needs a retry
# loop for the package lists lock. Process-name checks are deliberately
# avoided: Ubuntu always runs an idle 'unattended-upgrade-shutdown' daemon.

apt_update() {
    local waited=0 log
    log="$(mktemp)"
    until DEBIAN_FRONTEND=noninteractive apt-get "${APT_OPTS[@]}" update 2>&1 | tee "$log"; do
        if ! grep -q 'Could not get lock' "$log"; then
            rm -f "$log"
            die "apt-get update failed."
        fi
        (( waited < APT_LOCK_TIMEOUT )) || { rm -f "$log"; die "Timed out after ${APT_LOCK_TIMEOUT}s waiting for the apt lock."; }
        echo "  ... another package manager process holds the apt lock, retrying (${waited}s elapsed)"
        sleep 10
        waited=$((waited + 10))
    done
    rm -f "$log"
}

pkg_installed() {
    case "$PKG_MGR" in
        apt) dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep 'install ok installed' >/dev/null ;;
        *)   rpm -q "$1" >/dev/null 2>&1 ;;
    esac
}

pkg_refresh() {
    if [[ "$PKG_MGR" == 'apt' && "$APT_UPDATED" != 'true' ]]; then
        info "Updating package lists (apt-get update)"
        apt_update
        APT_UPDATED=true
    fi
}

pkg_install() {
    local pkg missing=()
    for pkg in "$@"; do
        pkg_installed "$pkg" || missing+=("$pkg")
    done
    if [[ ${#missing[@]} -eq 0 ]]; then
        ok "Already installed: $*"
        return 0
    fi

    pkg_refresh
    info "Installing packages: ${missing[*]}"
    case "$PKG_MGR" in
        apt)
            DEBIAN_FRONTEND=noninteractive apt-get "${APT_OPTS[@]}" install -y "${missing[@]}"
            ;;
        dnf)    dnf install -y "${missing[@]}" ;;
        yum)    yum install -y "${missing[@]}" ;;
        zypper) zypper --non-interactive install "${missing[@]}" ;;
    esac
}

# Returns 0 if the named package is installable from the configured repos.
pkg_available() {
    case "$PKG_MGR" in
        # 'apt-cache show' succeeds for packages that are only referenced by
        # others (e.g. libaio1 on Ubuntu 24.04+), so require a real candidate.
        apt)    [[ "$(apt-cache policy "$1" 2>/dev/null | awk '/Candidate:/ {print $2}')" =~ ^[^\(] ]] ;;
        dnf)    dnf info -q "$1" >/dev/null 2>&1 ;;
        yum)    yum info -q "$1" >/dev/null 2>&1 ;;
        zypper) zypper --non-interactive info "$1" 2>/dev/null | grep -q '^Name' ;;
    esac
}

ensure_base_tools() {
    local missing=()
    command -v curl      >/dev/null 2>&1 || missing+=(curl)
    command -v unzip     >/dev/null 2>&1 || missing+=(unzip)
    command -v sha256sum >/dev/null 2>&1 || missing+=(coreutils)
    if [[ ${#missing[@]} -gt 0 ]]; then
        info "Installing prerequisites: ${missing[*]}"
        pkg_install "${missing[@]}"
    fi
}

make_work_dir() {
    WORK_DIR="$(mktemp -d -t srs-clients.XXXXXX)"
    trap 'rm -rf "$WORK_DIR"' EXIT
}

# download <url> <dest> <sha256>
download() {
    local url="$1" dest="$2" sha="$3"
    info "Downloading $(basename "$dest")"
    curl -fSL --retry 3 --connect-timeout 30 --progress-bar -o "$dest" "$url" \
        || die "Download failed: $url"
    echo "${sha}  ${dest}" | sha256sum --check --status \
        || die "Checksum mismatch for $(basename "$dest"). Refusing to install."
    ok "Checksum verified"
}

# ---------------------------------------------------------------------------
# Oracle
# ---------------------------------------------------------------------------
oracle_install_os_deps() {
    info "Installing Oracle prerequisites (unixODBC, libaio)"
    case "$PKG_MGR" in
        apt)
            # Ubuntu 24.04+ / Debian 13+ renamed libaio1 to libaio1t64.
            local aio='libaio1'
            if ! pkg_installed libaio1 && ! pkg_installed libaio1t64; then
                pkg_refresh   # apt-cache needs current package lists
                pkg_available libaio1 || aio='libaio1t64'
            elif pkg_installed libaio1t64; then
                aio='libaio1t64'
            fi
            # The odbcinst CLI is a separate package from unixodbc on Debian/Ubuntu.
            pkg_install unixodbc odbcinst "$aio"
            ;;
        dnf|yum)
            pkg_install unixODBC libaio
            ;;
        zypper)
            pkg_install unixODBC libaio1
            ;;
    esac
    command -v odbcinst >/dev/null 2>&1 || die "odbcinst not found after installing unixODBC."
    ok "Prerequisites installed"
}

# Instant Client links against libaio.so.1. Distros that moved to the 64-bit
# time_t ABI (Ubuntu 24.04+, Debian 13+) only ship libaio.so.1t64. Following
# Oracle's guidance, add a libaio.so.1 link next to it in the system library
# directory. It must live there: the ldconfig cache is keyed by SONAME, so a
# link in the Instant Client directory is never found, but the loader always
# searches the system library directories.
oracle_fix_libaio() {
    # Avoid grep -q / awk exit here: with pipefail, an early-exiting reader
    # can SIGPIPE ldconfig and make the pipeline report failure.
    if ldconfig -p | grep 'libaio\.so\.1 ' >/dev/null; then
        return 0
    fi
    local t64 link
    t64="$(ldconfig -p | awk '/libaio\.so\.1t64 / && !found {print $NF; found=1}')"
    if [[ -z "$t64" ]]; then
        warn "Neither libaio.so.1 nor libaio.so.1t64 found; the Oracle client may fail to load."
        return 0
    fi
    link="$(dirname "$t64")/libaio.so.1"
    if [[ -e "$link" ]]; then
        ok "libaio.so.1 compatibility link already present (${link})"
    else
        ln -s "$(basename "$t64")" "$link"
        ok "Linked ${link} -> $(basename "$t64") (libaio t64 compatibility)"
    fi
}

oracle_register_ldconfig() {
    local ic_dir="$1"
    echo "$ic_dir" > /etc/ld.so.conf.d/oracle-instantclient.conf
    ldconfig
    ok "Added ${ic_dir} to the dynamic linker path"
}

oracle_register_odbc() {
    local ic_dir="$1" tmp_ini
    if odbcinst -q -d -n "$ORACLE_ODBC_DRIVER_NAME" >/dev/null 2>&1; then
        # Remove the old entry so the driver path is always correct after --force
        # or a change of --oracle-root.
        odbcinst -u -d -n "$ORACLE_ODBC_DRIVER_NAME" >/dev/null 2>&1 || true
    fi
    tmp_ini="${WORK_DIR}/oracle-odbcinst.ini"
    cat > "$tmp_ini" <<EOF
[${ORACLE_ODBC_DRIVER_NAME}]
Description = Oracle ODBC driver for Oracle 21 (Instant Client ${ORACLE_IC_VERSION})
Driver      = ${ic_dir}/${ORACLE_IC_ODBC_LIB}
Setup       =
FileUsage   =
CPTimeout   =
CPReuse     =
EOF
    odbcinst -i -d -f "$tmp_ini" >/dev/null
    odbcinst -q -d -n "$ORACLE_ODBC_DRIVER_NAME" >/dev/null 2>&1 \
        || die "Failed to register ODBC driver '${ORACLE_ODBC_DRIVER_NAME}'."
    ok "Registered ODBC driver '${ORACLE_ODBC_DRIVER_NAME}' ($(odbcinst -j | awk -F': ' '/DRIVERS/ {print $2}'))"
}

oracle_verify() {
    local ic_dir="$1" missing
    missing="$(ldd "${ic_dir}/${ORACLE_IC_ODBC_LIB}" 2>&1 | grep 'not found' || true)"
    if [[ -n "$missing" ]]; then
        warn "Unresolved libraries for ${ORACLE_IC_ODBC_LIB}:"
        echo "$missing" >&2
        die "Oracle ODBC driver installed but cannot load all of its dependencies."
    fi
    ok "All ODBC driver library dependencies resolve"
}

install_oracle() {
    local ic_dir="${ORACLE_INSTALL_ROOT}/${ORACLE_IC_DIRNAME}"
    info "${C_BOLD}Oracle Instant Client ${ORACLE_IC_VERSION} (Basic + ODBC)${C_RESET} -> ${ic_dir}"

    oracle_install_os_deps

    if [[ -f "${ic_dir}/${ORACLE_IC_ODBC_LIB}" && -f "${ic_dir}/libclntsh.so.21.1" && "$FORCE" != 'true' ]]; then
        ok "Instant Client already present at ${ic_dir} (use --force to reinstall)"
    else
        local basic="${WORK_DIR}/${ORACLE_IC_BASIC_ZIP}" odbc="${WORK_DIR}/${ORACLE_IC_ODBC_ZIP}"
        download "${ORACLE_IC_BASE_URL}/${ORACLE_IC_BASIC_ZIP}" "$basic" "$ORACLE_IC_BASIC_SHA256"
        download "${ORACLE_IC_BASE_URL}/${ORACLE_IC_ODBC_ZIP}"  "$odbc"  "$ORACLE_IC_ODBC_SHA256"

        info "Extracting to ${ORACLE_INSTALL_ROOT} (this can take a minute)"
        mkdir -p "$ORACLE_INSTALL_ROOT"
        # Only extract the instantclient_* tree; skip the META-INF signing files.
        unzip -q -o "$basic" "${ORACLE_IC_DIRNAME}/*" -d "$ORACLE_INSTALL_ROOT"
        unzip -q -o "$odbc"  "${ORACLE_IC_DIRNAME}/*" -d "$ORACLE_INSTALL_ROOT"
        [[ -f "${ic_dir}/${ORACLE_IC_ODBC_LIB}" ]] || die "Extraction did not produce ${ic_dir}/${ORACLE_IC_ODBC_LIB}"
        ok "Extracted"
    fi

    oracle_fix_libaio
    oracle_register_ldconfig "$ic_dir"
    oracle_register_odbc "$ic_dir"
    oracle_verify "$ic_dir"

    cat <<EOF

  Oracle client ready. In the Idira Oracle platform, set ConnectionCommandLinux, e.g.:
    Driver={${ORACLE_ODBC_DRIVER_NAME}};Dbq=//%ADDRESS%:%PORT%/%DATABASE%;Uid=%USER%;Pwd=%LOGONPASSWORD%;
  (ConnectionCommandLinux requires Database Credentials Management Framework 20.4.0 or later.)
  If you use tnsnames.ora, place it in ${ic_dir}/network/admin.

EOF
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    load_config
    parse_args "$@"

    local id
    if [[ "$ELEVATED" == 'true' ]]; then
        echo "${C_BOLD}Running installation as root${C_RESET}"
        detect_platform
        resolve_clients
    else
        echo "${C_BOLD}Idira SRS database client installer (Linux) v${SCRIPT_VERSION}${C_RESET}"
        detect_platform

        [[ -n "$SELECTED_CLIENTS" ]] || interactive_select
        resolve_clients
        ok "Selected: ${RESOLVED_CLIENTS[*]}"

        echo
        info "The following clients will be installed:"
        for id in "${RESOLVED_CLIENTS[@]}"; do
            echo "     - ${CLIENT_NAME[$id]}"
        done
        echo "  By continuing you accept the licence terms of each vendor's client software."
        confirm

        [[ $EUID -eq 0 ]] || run_elevated
    fi

    ensure_base_tools
    make_work_dir

    for id in "${RESOLVED_CLIENTS[@]}"; do
        echo
        "install_${id}"
    done

    echo
    ok "${C_BOLD}Done.${C_RESET} Restart the SRS service so it picks up the new drivers."
}

main "$@"
