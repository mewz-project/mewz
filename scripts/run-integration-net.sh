#!/usr/bin/env bash
# Network-heavy integration path (no virtiofs): boots test kernel and expects
# "Integration test passed" on guest serial.
set -euo pipefail
REPO_ROOT=$(git rev-parse --show-toplevel)
cd "$REPO_ROOT"

zig build -Dtest=true -Doptimize=ReleaseFast
./scripts/rewrite-kernel.sh >/dev/null

rm -f build/qemu-serial.log build/test-output.txt
pkill -f 'qemu-system-x86_64.*mewz.qemu.elf' 2>/dev/null || true
sleep 1

(
  sleep 6
  curl -sf --max-time 60 "http://127.0.0.1:1234/" >/dev/null || true
) &

set +e
timeout 120 qemu-system-x86_64 \
  -kernel zig-out/bin/mewz.qemu.elf \
  -cpu Icelake-Server \
  -m 512 \
  -device virtio-net,netdev=net0,disable-legacy=on,disable-modern=off \
  -netdev user,id=net0,hostfwd=tcp:127.0.0.1:1234-:1234 \
  -no-reboot \
  -serial file:build/qemu-serial.log \
  -nographic \
  -device isa-debug-exit,iobase=0x501,iosize=2 \
  -append 'ip=10.0.2.15/24 gateway=10.0.2.2 dns=10.0.2.3' \
  >/dev/null 2>&1
QEMU_RC=$?
set -e

cp build/qemu-serial.log build/test-output.txt
if grep -q 'Integration test passed' build/qemu-serial.log; then
  echo "PASS integration-net qemu_exit=$QEMU_RC"
  exit 0
fi
if ! grep -q '\[LOG FATAL\]:' build/qemu-serial.log; then
  echo "FAIL integration-net: no guest log"
  tail -20 build/qemu-serial.log
  exit 1
fi
echo "FAIL integration-net qemu_exit=$QEMU_RC"
tail -40 build/qemu-serial.log
exit 1