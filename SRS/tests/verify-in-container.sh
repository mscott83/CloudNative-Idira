#!/usr/bin/env bash
#
# Runs inside a test container (as root). Installs the requested client with
# the real installer, then checks the result the way SRS would use it.
#
# Usage: verify-in-container.sh <mode>
#   root  - run the installer directly as root
#   sudo  - run the installer as an unprivileged user with passwordless sudo,
#           exercising the self-elevation path
#
# Exit code 0 means every check passed.

set -o nounset
set -o pipefail

MODE="${1:-root}"
INSTALLER=/srs/install-srs-clients.sh
DRIVER='Oracle in instantclient_21_24'
LIB=/opt/oracle/instantclient_21_24/libsqora.so.21.1
FAILURES=0

step()  { echo; echo "######## $*"; }
pass()  { echo "PASS: $*"; }
fail()  { echo "FAIL: $*"; FAILURES=$((FAILURES + 1)); }

pkg_install_test_deps() {
    # Only what the test itself needs (not the installer): sudo for the
    # elevation test. Everything else must be pulled in by the installer.
    if command -v apt-get >/dev/null; then
        apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null
    elif command -v dnf >/dev/null; then
        dnf install -y -q "$@" >/dev/null
    elif command -v zypper >/dev/null; then
        zypper --non-interactive --quiet install "$@" >/dev/null
    fi
}

run_installer() {
    if [[ "$MODE" == 'sudo' ]]; then
        # Pipe the script in exactly as 'curl ... | bash' would, as a normal user.
        su tester -c "bash -s -- --clients oracle --yes" < "$INSTALLER"
    else
        # Pipe it in as 'curl ... | sudo bash -s -- ...' would.
        bash -s -- --clients oracle --yes < "$INSTALLER"
    fi
}

. /etc/os-release
echo "Distro: ${PRETTY_NAME}   mode: ${MODE}"

if [[ "$MODE" == 'sudo' ]]; then
    step "Preparing unprivileged user with passwordless sudo"
    pkg_install_test_deps sudo
    useradd -m tester
    echo 'tester ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/tester
    chmod 0440 /etc/sudoers.d/tester
    sudo --version 2>/dev/null | head -1
fi

step "Install (first run)"
if run_installer; then pass "installer exited 0"; else fail "installer exited non-zero"; fi

step "ODBC driver registration"
if odbcinst -q -d -n "$DRIVER" >/dev/null 2>&1; then
    pass "driver '$DRIVER' registered"
    odbcinst -q -d -n "$DRIVER"
else
    fail "driver '$DRIVER' not registered"
fi

step "Library resolution (no LD_LIBRARY_PATH, as SRS loads it)"
if [[ -f "$LIB" ]]; then
    missing="$(env -u LD_LIBRARY_PATH ldd "$LIB" 2>&1 | grep 'not found' || true)"
    if [[ -z "$missing" ]]; then pass "all dependencies of $(basename "$LIB") resolve"; else fail "unresolved: $missing"; fi
else
    fail "$LIB not present"
fi

step "Driver load through unixODBC (expect an ORA- error: no database is listening)"
out="$(echo quit | timeout 60 isql -v -k "Driver={${DRIVER}};Dbq=//127.0.0.1:1521/XE;Uid=x;Pwd=y;" 2>&1 || true)"
echo "$out" | head -5
if echo "$out" | grep -q 'ORA-'; then
    pass "driver loaded and reached the Oracle network layer"
else
    fail "driver did not load"
fi

step "Re-run (idempotency)"
if out="$(run_installer 2>&1)"; then
    echo "$out" | grep -E 'already|Done' || true
    pass "second run exited 0"
else
    echo "$out" | tail -20
    fail "second run exited non-zero"
fi

echo
if (( FAILURES == 0 )); then echo "RESULT: PASS"; else echo "RESULT: FAIL (${FAILURES} check(s))"; fi
exit $(( FAILURES > 0 ))
