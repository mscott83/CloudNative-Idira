#!/usr/bin/env bash
#
# Builds and installs a current OpenSSH + OpenSSL from source on Solaris 11.4,
# replacing the IPS-packaged sshd in place.
#
# Background: Solaris 11.4's free 'release' IPS repo is frozen at the GA
# baseline (OpenSSH 7.5 / OpenSSL 1.0.2) and its packages are locked together
# by 'incorporation' packages, so no newer OpenSSH or OpenSSL can be pulled
# in via pkg without an Oracle support entitlement (SRU access). This script
# builds both from upstream source instead, entirely outside the package
# system, and overwrites the existing package-managed sshd binaries in place
# at their existing paths so no SMF manifest changes are needed.
#
# This script assumes NOTHING about what's pre-installed on the target beyond
# a base Solaris 11.4 install with pkg access to the 'release' repo. Every
# build dependency (compiler, GNU make, GNU tar, zlib headers) is detected
# and installed on demand if missing, since two "identical" fresh installs
# from the same ISO have been observed to differ in what's preloaded.
#
# Known limitations of this approach:
#   - Loses Solaris's BSM audit and Trusted Extensions integration, which
#     the Oracle-patched sshd has and upstream OpenSSH does not.
#   - pkg verify will flag network/ssh and service/network/ssh as modified.
#   - A future 'pkg update'/'pkg fix' against those packages could silently
#     revert this. Track that as known imperative-change debt.
#   - x86_64 only; will exit cleanly rather than guess on other architectures.

set -euo pipefail

OPENSSL_VERSION="3.5.7"
OPENSSH_VERSION="10.4p1"

BUILD_DIR="/tmp/openssh-solaris-build"

if [ "$(id -u)" -ne 0 ]; then
    echo "Error: this script must be run as root (sudo)." >&2
    exit 1
fi

# --- architecture check ---
arch="$(isainfo -k 2>/dev/null || uname -p)"
case "$arch" in
    amd64)
        SSL_TARGET="solaris64-x86_64-gcc"
        ;;
    *)
        echo "Error: unsupported architecture '$arch'. This script currently only supports x86_64 (amd64) Solaris." >&2
        exit 1
        ;;
esac

echo "=== Current sshd version ==="
current_ver=$(/usr/lib/ssh/sshd -V 2>&1 | grep -i '^OpenSSH' | head -1 || true)
echo "${current_ver:-could not determine current version}"
echo "Proceeding to build OpenSSL ${OPENSSL_VERSION} and OpenSSH ${OPENSSH_VERSION} in 5 seconds. Ctrl-C to abort."
sleep 5

mkdir -p "$BUILD_DIR"
cd "$BUILD_DIR"

# --- generic helpers for finding/installing pkg packages ---

# Returns the highest-numbered top-level package matching a glob, e.g.
# find_highest_versioned_pkg 'developer/gcc-*' 'developer/gcc-'
# skips sub-packages like developer/gcc-4/gcc-c-47 (anything with a further '/').
# skips sub-packages like developer/gcc-4/gcc-c-47 (anything with a further '/'),
# and skips obsolete packages (IFO column contains 'o'). Compares by the real
# major version number reported in the VERSION column, NOT digits parsed from
# the package name - names like 'gcc-49' (GCC 4.9) vs 'gcc-15' (GCC 15) would
# otherwise compare backwards if treated as plain integers.
find_highest_versioned_pkg() {
    pattern="$1"
    prefix="$2"
    best=""
    bestmajor=-1
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        name=$(echo "$line" | awk '{print $1}')
        version=$(echo "$line" | awk '{print $2}')
        ifo=$(echo "$line" | awk '{print $3}')
        case "$name" in
            "${prefix}"*) ;;
            *) continue ;;
        esac
        case "${name#$prefix}" in
            */*) continue ;;
        esac
        case "$ifo" in
            *o*) continue ;;
        esac
        major="${version%%.*}"
        case "$major" in
            ''|*[!0-9]*) continue ;;
        esac
        if [ "$major" -gt "$bestmajor" ] 2>/dev/null; then
            bestmajor="$major"
            best="$name"
        fi
    done <<PKGLIST
$(pkg list -a -H "$pattern" 2>/dev/null)
PKGLIST
    echo "$best"
}

# Returns the first package matching any of several glob patterns, tried in order.
find_first_available_pkg() {
    for pat in "$@"; do
        name=$(pkg list -a -H "$pat" 2>/dev/null | awk '{print $1}' | head -1)
        if [ -n "$name" ]; then
            echo "$name"
            return
        fi
    done
    echo ""
}

fetch() {
    # Downloads $1 into the current directory, preserving the remote filename.
    if command -v curl >/dev/null 2>&1; then
        curl -LO "$1"
    elif command -v wget >/dev/null 2>&1; then
        wget "$1"
    else
        echo "Error: neither curl nor wget is available to download $1" >&2
        exit 1
    fi
}

verify_tarball() {
    # $1 = tar.gz path, $2 = the GNU tar binary to check with
    if ! "$2" tzf "$1" >/dev/null 2>&1; then
        echo "Error: '$1' does not look like a valid tar.gz - the download may be incomplete or corrupted. Try re-running." >&2
        exit 1
    fi
}

# --- find a compiler, installing one via pkg if none is present ---
if [ -n "${CC:-}" ] && command -v "$CC" >/dev/null 2>&1; then
    : # use existing $CC from environment
else
    if ! command -v gcc >/dev/null 2>&1; then
        echo "No gcc found. Installing developer/gcc via pkg..."
        if ! pkg install --accept developer/gcc; then
            echo "Error: automatic install of developer/gcc failed." >&2
            exit 1
        fi
    fi
    
    CC="$(command -v gcc)"
    if [ -z "$CC" ]; then
        echo "Error: installed developer/gcc but still can't find a gcc binary." >&2
        exit 1
    fi
    export CC
fi

echo "Using compiler: $CC ($($CC --version | head -1))"

# --- find GNU make ---
if ! command -v gmake >/dev/null 2>&1; then
    gmake_pkg="$(find_first_available_pkg 'developer/build/gnu-make' '*gnu-make*' '*gmake*')"
    if [ -z "$gmake_pkg" ]; then
        gmake_pkg="developer/build/gnu-make"
        echo "Could not find a gmake package via search; falling back to $gmake_pkg"
    fi
    echo "gmake not found. Installing $gmake_pkg via pkg..."
    if ! pkg install --accept "$gmake_pkg"; then
        echo "Error: automatic install of $gmake_pkg failed." >&2
        echo "Check what's available with: pkg list -a '*gmake*' '*gnu-make*'" >&2
        exit 1
    fi
fi
if command -v gmake >/dev/null 2>&1; then
    MAKE=gmake
else
    echo "Warning: gmake still not found after install attempt, falling back to make (Sun dmake). This may not work for OpenSSL/OpenSSH's makefiles."
    MAKE=make
fi

# --- find GNU tar (Solaris's native tar errors on PAX extended headers, e.g. typeflag 'g', which the official OpenSSL tarball uses) ---
find_gnu_tar() {
    if command -v gtar >/dev/null 2>&1; then
        command -v gtar
    elif [ -x /usr/gnu/bin/tar ]; then
        echo /usr/gnu/bin/tar
    else
        echo ""
    fi
}

TAR="$(find_gnu_tar)"
if [ -z "$TAR" ]; then
    tar_pkg="$(find_first_available_pkg 'archiver/gnu-tar' '*gnu-tar*' '*gtar*')"
    if [ -z "$tar_pkg" ]; then
        tar_pkg="archiver/gnu-tar"
        echo "Could not find a GNU tar package via search; falling back to $tar_pkg"
    fi
    echo "GNU tar not found. Installing $tar_pkg via pkg..."
    pkg install --accept "$tar_pkg" || true
    TAR="$(find_gnu_tar)"
fi
if [ -z "$TAR" ]; then
    echo "Error: could not find or install GNU tar." >&2
    echo "Check availability with: pkg list -a '*gtar*' '*gnu-tar*'" >&2
    exit 1
fi
echo "Using tar: $TAR"

# --- ensure zlib headers are present (needed for --with-zlib against system zlib) ---
if [ ! -f /usr/include/zlib.h ]; then
    echo "zlib.h not found. Installing system/header via pkg..."
    pkg install --accept system/header || true
fi
if [ ! -f /usr/include/zlib.h ]; then
    echo "Error: zlib.h still missing after installing system/header." >&2
    echo "Check availability with: pkg list -a '*zlib*'" >&2
    exit 1
fi

# --- build OpenSSL ---
OPENSSL_PREFIX="/opt/openssl-${OPENSSL_VERSION}"

openssl_already_built() {
    for candidate in "${OPENSSL_PREFIX}/lib/64" "${OPENSSL_PREFIX}/lib64" "${OPENSSL_PREFIX}/lib"; do
        if [ -f "${candidate}/libssl.so.3" ]; then
            return 0
        fi
    done
    return 1
}

if ! openssl_already_built; then
    echo "=== Building OpenSSL ${OPENSSL_VERSION} ==="
    fetch "https://www.openssl.org/source/openssl-${OPENSSL_VERSION}.tar.gz"
    verify_tarball "openssl-${OPENSSL_VERSION}.tar.gz" "$TAR"
    "$TAR" zxf "openssl-${OPENSSL_VERSION}.tar.gz"
    cd "openssl-${OPENSSL_VERSION}"
    ./Configure "$SSL_TARGET" --prefix="$OPENSSL_PREFIX" --openssldir="${OPENSSL_PREFIX}/ssl" shared
    "$MAKE"
    "$MAKE" install_sw
    cd "$BUILD_DIR"
else
    echo "OpenSSL ${OPENSSL_VERSION} already built at ${OPENSSL_PREFIX}, skipping."
fi

# find where the libs actually landed (lib vs lib/64 vs lib64 - varies by target)
OPENSSL_LIBDIR=""
for candidate in "${OPENSSL_PREFIX}/lib/64" "${OPENSSL_PREFIX}/lib64" "${OPENSSL_PREFIX}/lib"; do
    if [ -f "${candidate}/libssl.so.3" ]; then
        OPENSSL_LIBDIR="$candidate"
        break
    fi
done
if [ -z "$OPENSSL_LIBDIR" ]; then
    echo "Error: could not locate libssl.so.3 under ${OPENSSL_PREFIX}. Check the OpenSSL build output above." >&2
    exit 1
fi
echo "OpenSSL libraries found at: $OPENSSL_LIBDIR"

# create bare .so symlinks for the linker if missing
for lib in ssl crypto; do
    if [ ! -e "${OPENSSL_LIBDIR}/lib${lib}.so" ]; then
        ln -sf "${OPENSSL_LIBDIR}/lib${lib}.so.3" "${OPENSSL_LIBDIR}/lib${lib}.so"
        echo "Created symlink: ${OPENSSL_LIBDIR}/lib${lib}.so -> lib${lib}.so.3"
    fi
done

# same defensive check for system zlib, which we link against directly
for dir in /lib/64 /usr/lib/64; do
    if [ -d "$dir" ] && ! ls "$dir"/libz.so >/dev/null 2>&1; then
        target=$(ls "$dir"/libz.so.* 2>/dev/null | tail -1 || true)
        if [ -n "$target" ]; then
            ln -sf "$target" "$dir/libz.so"
            echo "Created symlink: $dir/libz.so -> $target"
        fi
    fi
done

# --- build OpenSSH ---
echo "=== Building OpenSSH ${OPENSSH_VERSION} ==="
cd "$BUILD_DIR"
fetch "https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-${OPENSSH_VERSION}.tar.gz"
verify_tarball "openssh-${OPENSSH_VERSION}.tar.gz" "$TAR"
"$TAR" zxf "openssh-${OPENSSH_VERSION}.tar.gz"
cd "openssh-${OPENSSH_VERSION}"

./configure \
    --prefix=/usr \
    --sysconfdir=/etc/ssh \
    --sbindir=/usr/lib/ssh \
    --libexecdir=/usr/lib/ssh \
    --with-privsep-path=/var/empty \
    --with-pam \
    --with-kerberos5=/usr \
    --with-zlib \
    --with-ssl-dir="$OPENSSL_PREFIX" \
    CFLAGS="-m64 -I${OPENSSL_PREFIX}/include" \
    LDFLAGS="-m64 -L${OPENSSL_LIBDIR} -R${OPENSSL_LIBDIR} -R/usr/lib/64 -R/lib/64"

"$MAKE"

echo "=== Installing (existing sshd_config/ssh_config/moduli are preserved, not overwritten) ==="
"$MAKE" install

# --- ensure CASignatureAlgorithms explicitly includes legacy ssh-rsa ---
# OpenSSH >=8.2 dropped ssh-rsa (SHA-1) from the default accepted CA signature
# algorithms. Some certificate-signing services (e.g. CyberArk SIA) may still
# sign with it, so widen this explicitly rather than rely on the version
# default, which could silently reject valid certificates.
SSHD_CONFIG="/etc/ssh/sshd_config"
CASIG_LINE="CASignatureAlgorithms ssh-ed25519,ecdsa-sha2-nistp256,ecdsa-sha2-nistp384,ecdsa-sha2-nistp521,rsa-sha2-512,rsa-sha2-256,ssh-rsa"
if ! grep -q '^CASignatureAlgorithms' "$SSHD_CONFIG" 2>/dev/null; then
    echo "$CASIG_LINE" >> "$SSHD_CONFIG"
    echo "Added to sshd_config: $CASIG_LINE"
else
    echo "CASignatureAlgorithms already set in sshd_config, leaving as-is:"
    grep '^CASignatureAlgorithms' "$SSHD_CONFIG"
fi

echo "=== Validating config ==="
/usr/lib/ssh/sshd -t

echo "=== Restarting sshd ==="
svcadm restart svc:/network/ssh:default
sleep 1
svcs svc:/network/ssh:default

echo "=== Final verification ==="
new_ver="$(/usr/lib/ssh/sshd -V 2>&1 | head -1)"
echo "$new_ver"
expected_openssh_major="${OPENSSH_VERSION%p*}"
if ! echo "$new_ver" | grep -q "OpenSSH_${expected_openssh_major}"; then
    echo "WARNING: sshd -V does not report OpenSSH_${expected_openssh_major} as expected. Verify manually." >&2
fi
if ! echo "$new_ver" | grep -qi "OpenSSL ${OPENSSL_VERSION}"; then
    echo "WARNING: sshd -V does not show linkage against OpenSSL ${OPENSSL_VERSION} - it may still be linked against the old system OpenSSL. Check with: ldd /usr/lib/ssh/sshd" >&2
fi

echo ""
echo "=== Done ==="
echo "IMPORTANT: keep your current session open until you've confirmed a fresh SSH connection works."
echo "Note: this build lives outside IPS packaging. 'pkg verify network/ssh' will show it as modified,"
echo "and a future 'pkg update'/'pkg fix' against that package could revert it."