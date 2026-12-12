#!/bin/bash
# Run Mewz on Firecracker.
#
# Usage: run-firecracker.sh [options]
#   --args "<guest args>"  command-line arguments passed to the Wasm application
#   --tap <dev>            use an existing TAP device instead of creating one
#   --no-net               do not attach a network device
#   --host-ip <addr>       address of the host side of the TAP device (default: 172.16.0.1)
#   --guest-ip <addr>      address of Mewz (default: 172.16.0.2)
#   --dns <addr>           DNS server for Mewz (default: 8.8.8.8)
#   --kernel <path>        kernel image (default: zig-out/bin/mewz.elf)
#
# The firecracker binary is taken from $FIRECRACKER, or from PATH.
#
# Without --tap and --no-net, this script creates the TAP device "mewz-tap0", gives it the host
# address (/24), and deletes it on exit. This needs root, so it calls sudo.
# With --tap, the device must already be up and have the host address.
set -eu

cd "$(dirname "$0")/.."

KERNEL="zig-out/bin/mewz.elf"
GUEST_ARGS=""
TAP=""
USE_NET=true
HOST_IP="172.16.0.1"
GUEST_IP="172.16.0.2"
DNS="8.8.8.8"
GUEST_MAC="06:00:ac:10:00:02"

while [[ $# -gt 0 ]]; do
    case $1 in
        --args | --tap | --host-ip | --guest-ip | --dns | --kernel)
            if [[ $# -lt 2 ]]; then
                echo "missing argument for $1" >&2
                exit 1
            fi
            case $1 in
                --args) GUEST_ARGS="$2" ;;
                --tap) TAP="$2" ;;
                --host-ip) HOST_IP="$2" ;;
                --guest-ip) GUEST_IP="$2" ;;
                --dns) DNS="$2" ;;
                --kernel) KERNEL="$2" ;;
            esac
            shift
            ;;
        --no-net)
            USE_NET=false
            ;;
        *)
            echo "invalid option: $1" >&2
            exit 1
            ;;
    esac
    shift
done

FIRECRACKER="${FIRECRACKER:-firecracker}"
if ! command -v "$FIRECRACKER" >/dev/null 2>&1; then
    echo "firecracker was not found. Install it from https://github.com/firecracker-microvm/firecracker/releases" >&2
    echo "and put it in PATH, or set FIRECRACKER to its path." >&2
    exit 1
fi

if [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
    echo "Firecracker needs KVM, but /dev/kvm is not accessible." >&2
    exit 1
fi

if [[ ! -f "$KERNEL" ]]; then
    echo "kernel image was not found: $KERNEL" >&2
    exit 1
fi

SUDO="sudo"
if [[ $(id -u) -eq 0 ]]; then
    SUDO=""
fi

CONFIG=""
CREATED_TAP=""
FIRECRACKER_PID=""
cleanup() {
    local rc=$?
    if [[ -n "$FIRECRACKER_PID" ]]; then
        kill "$FIRECRACKER_PID" 2>/dev/null || true
        wait "$FIRECRACKER_PID" 2>/dev/null || true
    fi
    if [[ -n "$CONFIG" ]]; then
        rm -f "$CONFIG"
    fi
    if [[ -n "$CREATED_TAP" ]]; then
        $SUDO ip link del "$CREATED_TAP" 2>/dev/null || true
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Firecracker has no real-time clock, so the current time is passed on the command line.
BOOT_ARGS="epoch=$(date +%s)"

if $USE_NET; then
    if [[ -z "$TAP" ]]; then
        TAP="mewz-tap0"
        if ip link show "$TAP" >/dev/null 2>&1; then
            echo "TAP device $TAP already exists." >&2
            echo "Delete it with 'sudo ip link del $TAP', or reuse it with '--tap $TAP'." >&2
            exit 1
        fi
        $SUDO ip tuntap add dev "$TAP" mode tap user "$(id -u)"
        CREATED_TAP="$TAP"
        $SUDO ip addr add "$HOST_IP/24" dev "$TAP"
        $SUDO ip link set "$TAP" up
    fi

    BOOT_ARGS+=" ip=$GUEST_IP/24 gateway=$HOST_IP dns=$DNS"
fi

if [[ -n "$GUEST_ARGS" ]]; then
    BOOT_ARGS+=" -- $GUEST_ARGS"
fi

json_string() {
    if [[ "$1" == *[[:cntrl:]]* ]]; then
        echo "control characters are not allowed: ${1@Q}" >&2
        return 1
    fi
    local s=${1//\\/\\\\}
    s=${s//\"/\\\"}
    printf '"%s"' "$s"
}

KERNEL_JSON=$(json_string "$KERNEL")
BOOT_ARGS_JSON=$(json_string "$BOOT_ARGS")
NETWORK_INTERFACES=""
if $USE_NET; then
    # Mewz reads its MAC address from the device, so guest_mac is required.
    TAP_JSON=$(json_string "$TAP")
    NETWORK_INTERFACES="{ \"iface_id\": \"eth0\", \"guest_mac\": \"$GUEST_MAC\", \"host_dev_name\": $TAP_JSON }"
fi

CONFIG=$(mktemp "${TMPDIR:-/tmp}/mewz-firecracker.XXXXXX")
cat > "$CONFIG" <<EOF
{
  "boot-source": { "kernel_image_path": $KERNEL_JSON, "boot_args": $BOOT_ARGS_JSON },
  "drives": [],
  "machine-config": { "vcpu_count": 1, "mem_size_mib": 512 },
  "network-interfaces": [ $NETWORK_INTERFACES ]
}
EOF

# Mewz does not read the serial console. Keeping the terminal away from Firecracker leaves Ctrl-C
# working as a way to stop it.
# Firecracker runs in the background so that the traps above can stop it when this script is
# interrupted or killed.
# Firecracker exits with 0 when Mewz shuts down; the exit code of the Wasm application is not passed on.
"$FIRECRACKER" --no-api --config-file "$CONFIG" --level Error < /dev/null &
FIRECRACKER_PID=$!
wait "$FIRECRACKER_PID"
