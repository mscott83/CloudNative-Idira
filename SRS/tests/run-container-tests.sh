#!/usr/bin/env bash
#
# Runs install-srs-clients.sh end to end in fresh containers for each
# supported distro family, in parallel, and prints a summary.
#
# Requires podman (or docker: set ENGINE=docker). Run from anywhere:
#
#   SRS/tests/run-container-tests.sh            # full matrix
#   SRS/tests/run-container-tests.sh ubuntu     # only targets matching 'ubuntu'
#
# Logs are written to SRS/tests/logs/.

set -o nounset
set -o pipefail

ENGINE="${ENGINE:-podman}"
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRS_DIR="$(dirname "$TESTS_DIR")"
LOG_DIR="${TESTS_DIR}/logs"
FILTER="${1:-}"

# name | image | mode
TARGETS=(
    "ubuntu-22.04|docker.io/library/ubuntu:22.04|root"
    "ubuntu-24.04|docker.io/library/ubuntu:24.04|root"
    "ubuntu-26.04|docker.io/library/ubuntu:26.04|root"
    "ubuntu-26.04-sudo|docker.io/library/ubuntu:26.04|sudo"
    "rocky-8|quay.io/rockylinux/rockylinux:8|root"
    "rocky-9|quay.io/rockylinux/rockylinux:9|root"
    "rocky-9-sudo|quay.io/rockylinux/rockylinux:9|sudo"
    "alma-10|docker.io/library/almalinux:10|root"
    "opensuse-leap-15.6|docker.io/opensuse/leap:15.6|root"
    "opensuse-leap-16.0|docker.io/opensuse/leap:16.0|root"
)

mkdir -p "$LOG_DIR"
declare -A PIDS=()

for t in "${TARGETS[@]}"; do
    IFS='|' read -r name image mode <<< "$t"
    [[ -z "$FILTER" || "$name" == *"$FILTER"* ]] || continue
    echo "Starting ${name}"
    "$ENGINE" run --rm \
        -v "${SRS_DIR}:/srs:ro" \
        "$image" bash /srs/tests/verify-in-container.sh "$mode" \
        > "${LOG_DIR}/${name}.log" 2>&1 &
    PIDS[$name]=$!
done

overall=0
echo
printf '%-22s %s\n' 'TARGET' 'RESULT'
for name in $(printf '%s\n' "${!PIDS[@]}" | sort); do
    if wait "${PIDS[$name]}"; then
        printf '%-22s %s\n' "$name" 'PASS'
    else
        printf '%-22s %s   (see %s)\n' "$name" 'FAIL' "${LOG_DIR}/${name}.log"
        overall=1
    fi
done
exit "$overall"
