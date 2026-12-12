#!/bin/bash
# Run the integration test (zig build -Dtest=true) on Firecracker.
#
# The test runs in a new network namespace, so it needs neither root nor any change to the host
# network: as root it uses "unshare -n", otherwise an unprivileged user namespace ("unshare -Urn").
# The namespace has no way out, so scripts/fake-internet.py stands in for the servers the test talks
# to (1.1.1.1:80, a DNS server, and the address the HTTP client test uses).
#
# virtio-fs is not available on Firecracker, so the file write test is skipped.
set -eu

SCRIPT=$(readlink -f "$0")
cd "$(dirname "$SCRIPT")/.."

if [[ -z "${MEWZ_TEST_IN_NETNS:-}" ]]; then
    export MEWZ_TEST_IN_NETNS=1
    if [[ $(id -u) -eq 0 ]]; then
        exec unshare -n "$SCRIPT" "$@"
    else
        exec unshare -Urn "$SCRIPT" "$@"
    fi
fi

# The test checks its own address against the one QEMU's user network gives it.
HOST_IP="10.0.2.2"
GUEST_IP="10.0.2.15"
OUTPUT="build/test-output-firecracker.txt"
TIMEOUT=120

mkdir -p build
rm -f "$OUTPUT"

ip link set lo up
ip addr add 1.1.1.1/32 dev lo
ip addr add 104.18.26.120/32 dev lo

python3 scripts/fake-internet.py &
FAKE_INTERNET_PID=$!
CURL_LOOP_PID=""
trap 'kill $FAKE_INTERNET_PID $CURL_LOOP_PID 2>/dev/null || true' EXIT

for _ in $(seq 1 50); do
    if curl -s -o /dev/null -m 1 http://1.1.1.1/; then
        break
    fi
    sleep 0.1
done

# The server socket test waits for one connection on port 1234.
# curl exits with 7 while Mewz is not listening yet, and with 28 on a timeout.
(
    for _ in $(seq 1 "$TIMEOUT"); do
        rc=0
        curl -s -o /dev/null -m 5 "http://$GUEST_IP:1234" || rc=$?
        if [[ $rc -ne 7 && $rc -ne 28 ]]; then
            break
        fi
        sleep 0.5
    done
) &
CURL_LOOP_PID=$!

# Mewz halts without shutting down when it panics, hence the timeout.
# --foreground lets Ctrl-C reach run-firecracker.sh, which stops Firecracker on INT and TERM.
set +e
timeout --foreground "$TIMEOUT" ./scripts/run-firecracker.sh --host-ip "$HOST_IP" --guest-ip "$GUEST_IP" --dns "$HOST_IP" "$@" \
    | tee "$OUTPUT"
FIRECRACKER_STATUS=${PIPESTATUS[0]}
set -e

if [[ $FIRECRACKER_STATUS -eq 124 ]]; then
    echo "Firecracker did not stop within $TIMEOUT seconds"
elif [[ $FIRECRACKER_STATUS -ne 0 ]]; then
    echo "Firecracker exited with $FIRECRACKER_STATUS"
fi
if [[ $FIRECRACKER_STATUS -ne 0 ]] || ! grep -aq "Integration test passed" "$OUTPUT"; then
    echo "Integration Test on Firecracker FAILED!!"
    exit 1
fi

echo -e "\nIntegration Test on Firecracker PASSED!!"
