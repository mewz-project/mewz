#!/bin/bash
set -euo pipefail

REPO=$(git rev-parse --show-toplevel)
cd "$REPO"

ZIG="${ZIG:-zig}"
OUT="${OUT:-$REPO/build/event-idx-fallback}"
mkdir -p "$OUT"

if [[ ! -f examples/static_file_server/wasm.o ]]; then
    echo "missing examples/static_file_server/wasm.o" >&2
    exit 1
fi

"$ZIG" build -Dapp-obj=examples/static_file_server/wasm.o -Doptimize=ReleaseFast -Ddir=examples/static_file_server/files
cp zig-out/bin/mewz.elf "$OUT/mewz.elf"
./scripts/rewrite-kernel.sh
cp zig-out/bin/mewz.qemu.elf "$OUT/mewz.qemu.elf"

probe_qemu() {
    local name="$1" extra_dev="$2"
    local serial="$OUT/${name}-serial.txt"
    : > "$serial"
    qemu-system-x86_64 -kernel "$OUT/mewz.qemu.elf" -cpu Icelake-Server,+invtsc -m 512 -accel kvm \
        -device "virtio-net,netdev=net0,disable-legacy=on,disable-modern=off${extra_dev}" \
        -netdev user,id=net0,hostfwd=tcp:127.0.0.1:18080-:1234 \
        -no-reboot -serial "file:$serial" -nographic -display none \
        -device isa-debug-exit,iobase=0x501,iosize=2 \
        -append "ip=10.0.2.15/24 gateway=10.0.2.2" >/dev/null 2>&1 &
    local qpid=$!
    local ok=0
    for _ in $(seq 1 40); do
        if curl -fsS -m 1 http://127.0.0.1:18080/ | grep -q "Hello, Mewz"; then
            ok=1
            break
        fi
        if ! kill -0 "$qpid" 2>/dev/null; then
            break
        fi
        sleep 0.15
    done
    kill "$qpid" 2>/dev/null || true
    wait "$qpid" 2>/dev/null || true
    if grep -q "virtio device does not support required features" "$serial"; then
        echo "QEMU $name panic=required-features http=$ok"
        return 1
    fi
    echo "QEMU $name http=$ok"
    [[ "$ok" -eq 1 ]]
}

probe_firecracker() {
    unshare -Urn bash -lc '
set -euo pipefail
OUT="'"$OUT"'"
HOST_IP=172.16.0.1
GUEST_IP=172.16.0.2
ip link set lo up
ip tuntap add dev tap0 mode tap
ip addr add $HOST_IP/24 dev tap0
ip link set tap0 up
cat > /tmp/fc-event-idx-fallback.json <<EOF
{
  "boot-source": { "kernel_image_path": "'"$OUT"'/mewz.elf", "boot_args": "epoch=$(date +%s) ip=$GUEST_IP/24 gateway=$HOST_IP dns=$HOST_IP" },
  "drives": [],
  "machine-config": { "vcpu_count": 1, "mem_size_mib": 512 },
  "network-interfaces": [ { "iface_id": "eth0", "guest_mac": "06:00:ac:10:00:02", "host_dev_name": "tap0" } ]
}
EOF
firecracker --no-api --config-file /tmp/fc-event-idx-fallback.json --level Error < /dev/null > "$OUT/fc-serial.txt" 2>&1 &
fpid=$!
ok=0
for _ in $(seq 1 40); do
    if curl -fsS -m 1 http://$GUEST_IP:1234/ | grep -q "Hello, Mewz"; then
        ok=1
        break
    fi
    if ! kill -0 "$fpid" 2>/dev/null; then
        break
    fi
    sleep 0.15
done
kill "$fpid" 2>/dev/null || true
wait "$fpid" 2>/dev/null || true
echo "FC http=$ok"
[[ "$ok" -eq 1 ]]
'
}

probe_qemu qemu-default ""
probe_qemu qemu-event-idx-off ",event_idx=off"
probe_firecracker
echo "event-idx fallback verify passed"
