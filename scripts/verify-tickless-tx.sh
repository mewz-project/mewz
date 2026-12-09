#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT=$(git -C "$(dirname "$0")/.." rev-parse --show-toplevel)
ZIG="${ZIG:-$(command -v zig)}"
RUNS="${RUNS:-5}"
DURATION="${DURATION:-2.0s}"
VHOST="${VHOST:-on}"
BASELINE_DIR="${BASELINE_DIR:-}"
BASELINE_REF="${BASELINE_REF:-66cd073}"
APP_OBJ="${APP_OBJ:-examples/hello_server/wasm.o}"

if [[ ! -f "$REPO_ROOT/$APP_OBJ" ]]; then
  echo "FAIL: missing $REPO_ROOT/$APP_OBJ" >&2
  exit 1
fi

TMP_WORKTREE=""
TMP_BENCH_DIR=""
cleanup() {
  if [[ -n "$TMP_WORKTREE" && -d "$TMP_WORKTREE" ]]; then
    git -C "$REPO_ROOT" worktree remove --force "$TMP_WORKTREE" >/dev/null 2>&1 || rm -rf "$TMP_WORKTREE"
  fi
  if [[ -n "$TMP_BENCH_DIR" && -d "$TMP_BENCH_DIR" ]]; then
    rm -rf "$TMP_BENCH_DIR"
  fi
}
trap cleanup EXIT

if [[ -z "$BASELINE_DIR" ]]; then
  if [[ -d "$REPO_ROOT/../mewz-tx-baseline" ]]; then
    BASELINE_DIR="$REPO_ROOT/../mewz-tx-baseline"
  else
    TMP_WORKTREE=$(mktemp -d /tmp/mewz-tx-baseline.XXXXXX)
    git -C "$REPO_ROOT" worktree add --detach "$TMP_WORKTREE" "$BASELINE_REF" >/dev/null
    BASELINE_DIR="$TMP_WORKTREE"
  fi
fi

mkdir -p "$REPO_ROOT/build"
LOG_FILE="$REPO_ROOT/build/verify-tickless-tx.log"
exec > >(tee "$LOG_FILE") 2>&1

echo "=== Tickless TX verification (TAP vhost=$VHOST) ==="
echo "Repo:         $REPO_ROOT"
echo "Baseline dir: $BASELINE_DIR ($(git -C "$BASELINE_DIR" rev-parse --short HEAD))"
echo "Zig:          $ZIG ($($ZIG version))"
echo "Runs/side:    $RUNS (alternating A/B, ${DURATION} per load point)"
echo "Host load:    $(uptime)"
echo "Host cores:   $(nproc)"
echo

echo "--- Step 1: Build and run tickless integration + no-stall tests ---"
(
  cd "$REPO_ROOT"
  "$ZIG" build -Dtest=true -Doptimize=ReleaseFast
  ./scripts/rewrite-kernel.sh
)

INTEGRATION_LOG="$REPO_ROOT/build/verify-integration.log"
(
  sleep 4
  curl -s --max-time 5 http://127.0.0.1:1234/ >/dev/null 2>&1 || true
) &
CURL_PID=$!

set +e
timeout 25 qemu-system-x86_64 \
  -kernel "$REPO_ROOT/zig-out/bin/mewz.qemu.elf" \
  -cpu Icelake-Server,+invtsc,vmware-cpuid-freq=on \
  -m 512 \
  -device virtio-net,netdev=net0,disable-legacy=on,disable-modern=off \
  -netdev user,id=net0,hostfwd=tcp:127.0.0.1:1234-:1234 \
  -no-reboot -nographic -serial mon:stdio -monitor none \
  -device isa-debug-exit,iobase=0x501,iosize=2 \
  -accel kvm \
  -append "ip=10.0.2.15/24 gateway=10.0.2.2 dns=10.0.2.3" >"$INTEGRATION_LOG" 2>&1
QEMU_RC=$?
set -e
wait "$CURL_PID" 2>/dev/null || true

if [[ "$QEMU_RC" -ne 1 ]] || ! grep -q "Integration test passed" "$INTEGRATION_LOG"; then
  echo "FAIL: integration and no-stall tests failed (qemu_rc=$QEMU_RC)" >&2
  cat "$INTEGRATION_LOG" >&2
  exit 1
fi
echo "PASS: integration tests passed (includes tickless timer mask, connect, accept, DNS, HTTP client, non-blocking TX, poll_oneoff TX)"
echo

echo "--- Step 2: Build baseline and tickless hello_server kernels + Go TAP bench ---"
build_hello_kernel() {
  local dir=$1
  local out_elf=$2
  (
    cd "$dir"
    mkdir -p build
    ln -sf "$REPO_ROOT/$APP_OBJ" build/verify_hello_server.wasm.o
    "$ZIG" build -Dapp-obj=build/verify_hello_server.wasm.o -Doptimize=ReleaseFast
    ./scripts/rewrite-kernel.sh
    cp zig-out/bin/mewz.qemu.elf "$out_elf"
  )
}

BASELINE_ELF="$REPO_ROOT/build/verify-baseline-hello.elf"
TICKLESS_ELF="$REPO_ROOT/build/verify-tickless-hello.elf"
build_hello_kernel "$BASELINE_DIR" "$BASELINE_ELF"
build_hello_kernel "$REPO_ROOT" "$TICKLESS_ELF"

TMP_BENCH_DIR=$(mktemp -d /tmp/mewz-tap-bench.XXXXXX)
cat <<'EOF' >"$TMP_BENCH_DIR/bench.go"
package main

import (
	"bufio"
	"bytes"
	"flag"
	"fmt"
	"io"
	"net"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

var singleReq = []byte("GET / HTTP/1.1\r\nHost: 10.99.0.2\r\nConnection: keep-alive\r\n\r\n")

func setQuickAck(conn net.Conn) {
	tc, ok := conn.(*net.TCPConn)
	if !ok {
		return
	}
	rc, err := tc.SyscallConn()
	if err != nil {
		return
	}
	_ = rc.Control(func(fd uintptr) {
		_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_TCP, syscall.TCP_QUICKACK, 1)
	})
}

func readOneResp(conn net.Conn, br *bufio.Reader, quickack bool) error {
	contentLen := -1
	first := true
	for {
		line, err := br.ReadSlice('\n')
		if err != nil {
			return err
		}
		if first && quickack {
			setQuickAck(conn)
			first = false
		}
		if len(line) <= 2 && (bytes.Equal(line, []byte("\r\n")) || bytes.Equal(line, []byte("\n"))) {
			break
		}
		if bytes.HasPrefix(bytes.ToLower(line), []byte("content-length:")) {
			v := strings.TrimSpace(string(line[len("content-length:"):]))
			n, err := strconv.Atoi(v)
			if err != nil {
				return err
			}
			contentLen = n
		}
	}
	if contentLen > 0 {
		var discard [256]byte
		rem := contentLen
		for rem > 0 {
			chunk := rem
			if chunk > len(discard) {
				chunk = len(discard)
			}
			n, err := io.ReadFull(br, discard[:chunk])
			if err != nil {
				return err
			}
			rem -= n
		}
	}
	return nil
}

func rusageCPU() float64 {
	var ru syscall.Rusage
	_ = syscall.Getrusage(syscall.RUSAGE_SELF, &ru)
	u := float64(ru.Utime.Sec) + float64(ru.Utime.Usec)/1e6
	s := float64(ru.Stime.Sec) + float64(ru.Stime.Usec)/1e6
	return u + s
}

func main() {
	addr := flag.String("addr", "10.99.0.2:1234", "target address")
	conns := flag.Int("c", 1, "concurrency")
	dur := flag.Duration("d", 2*time.Second, "duration")
	warmup := flag.Duration("warmup", 400*time.Millisecond, "warmup")
	quickack := flag.Bool("quickack", true, "enable TCP_QUICKACK")
	pipeline := flag.Int("pipeline", 1, "HTTP pipelining depth")
	flag.Parse()

	batchReq := bytes.Repeat(singleReq, *pipeline)
	cs := make([]net.Conn, *conns)
	brs := make([]*bufio.Reader, *conns)
	dialErrs := 0
	for i := 0; i < *conns; i++ {
		c, err := net.DialTimeout("tcp", *addr, 3*time.Second)
		if err != nil {
			dialErrs++
			continue
		}
		if tc, ok := c.(*net.TCPConn); ok {
			_ = tc.SetNoDelay(true)
		}
		if *quickack {
			setQuickAck(c)
		}
		cs[i] = c
		brs[i] = bufio.NewReaderSize(c, 8192)
	}

	var measuring atomic.Bool
	var stop atomic.Bool
	var totalReqs atomic.Int64
	var totalErrs atomic.Int64

	lats := make([][]int64, *conns)
	var wg sync.WaitGroup
	for i := 0; i < *conns; i++ {
		if cs[i] == nil {
			continue
		}
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			conn := cs[idx]
			br := brs[idx]
			defer conn.Close()
			localLats := make([]int64, 0, 8192)
			for !stop.Load() {
				_ = conn.SetDeadline(time.Now().Add(2 * time.Second))
				if *quickack {
					setQuickAck(conn)
				}
				t0 := time.Now()
				_, err := conn.Write(batchReq)
				if err == nil {
					for p := 0; p < *pipeline; p++ {
						if err = readOneResp(conn, br, *quickack); err != nil {
							break
						}
					}
				}
				dt := time.Since(t0).Nanoseconds()
				if err != nil {
					if measuring.Load() {
						totalErrs.Add(1)
					}
					_ = conn.Close()
					c2, derr := net.DialTimeout("tcp", *addr, 2*time.Second)
					if derr != nil {
						return
					}
					if tc, ok := c2.(*net.TCPConn); ok {
						_ = tc.SetNoDelay(true)
					}
					conn = c2
					br = bufio.NewReaderSize(conn, 8192)
					continue
				}
				if measuring.Load() {
					totalReqs.Add(int64(*pipeline))
					if len(localLats) < 50000 {
						localLats = append(localLats, dt)
					}
				}
			}
			lats[idx] = localLats
		}(i)
	}

	time.Sleep(*warmup)
	cpu0 := rusageCPU()
	tStart := time.Now()
	measuring.Store(true)
	time.Sleep(*dur)
	measuring.Store(false)
	elapsed := time.Since(tStart).Seconds()
	cpu1 := rusageCPU()
	stop.Store(true)
	wg.Wait()

	allLats := make([]int64, 0, 65536)
	for _, s := range lats {
		allLats = append(allLats, s...)
	}
	sort.Slice(allLats, func(i, j int) bool { return allLats[i] < allLats[j] })

	pct := func(p float64) float64 {
		if len(allLats) == 0 {
			return 0
		}
		idx := int(float64(len(allLats)-1) * p)
		return float64(allLats[idx]) / 1e6
	}

	reqs := totalReqs.Load()
	errs := totalErrs.Load() + int64(dialErrs)
	rps := float64(reqs) / elapsed
	fmt.Printf("c=%d p=%d reqs=%d errs=%d rps=%.1f p50=%.3fms p95=%.3fms p99=%.3fms client_cpu=%.2fs\n",
		*conns, *pipeline, reqs, errs, rps, pct(0.50), pct(0.95), pct(0.99), cpu1-cpu0)
}
EOF
go build -o "$TMP_BENCH_DIR/bench" "$TMP_BENCH_DIR/bench.go"
echo

echo "--- Step 3: TAP (vhost=$VHOST) single-packet no-stall checks + alternating A/B benchmark ---"
unshare -Urn bash -c '
set -euo pipefail
ip link set lo up
ip tuntap add mode tap name tap0
ip addr add 10.99.0.1/24 dev tap0
ip link set tap0 up

python3 -u - "$1" "$2" "$3" "$4" "$5" "$6" << "PY"
import os, re, statistics, subprocess, sys, time

baseline_elf, tickless_elf, bench_bin, runs_s, duration, vhost = sys.argv[1:7]
runs = int(runs_s)
loads = [(1, 1), (16, 1), (64, 1), (64, 8)]
clk_tck = os.sysconf(os.sysconf_names["SC_CLK_TCK"])
line_re = re.compile(
    r"c=(\d+)\s+p=(\d+)\s+reqs=(\d+)\s+errs=(\d+)\s+rps=([\d.]+)\s+p50=([\d.]+)ms\s+p95=([\d.]+)ms\s+p99=([\d.]+)ms\s+client_cpu=([\d.]+)s"
)

def cpu_bd(pid):
    vc = vh = io = 0
    for tid in os.listdir(f"/proc/{pid}/task"):
        try:
            comm = open(f"/proc/{pid}/task/{tid}/comm").read().strip()
            s = open(f"/proc/{pid}/task/{tid}/stat").read()
            a = s[s.rfind(")") + 2:].split()
            t = int(a[11]) + int(a[12])
            if comm.startswith("CPU "):
                vc += t
            elif comm.startswith("vhost-"):
                vh += t
            else:
                io += t
        except Exception:
            pass
    return vc / clk_tck, vh / clk_tck, io / clk_tck

def start_qemu(elf):
    p = subprocess.Popen(
        [
            "qemu-system-x86_64",
            "-kernel", elf,
            "-cpu", "Icelake-Server,+invtsc,vmware-cpuid-freq=on",
            "-m", "512",
            "-device", "virtio-net,netdev=net0,disable-legacy=on,disable-modern=off",
            "-netdev", f"tap,id=net0,ifname=tap0,script=no,downscript=no,vhost={vhost}",
            "-no-reboot", "-nographic", "-serial", "file:/dev/null", "-monitor", "none",
            "-accel", "kvm",
            "-append", "ip=10.99.0.2/24 gateway=10.99.0.1 dns=10.99.0.1",
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    for _ in range(50):
        r = subprocess.run(
            ["curl", "-sS", "--max-time", "0.5", "http://10.99.0.2:1234/"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        if r.returncode == 0 and b"Hello" in r.stdout:
            return p
        time.sleep(0.05)
    p.kill()
    p.wait()
    raise RuntimeError(f"QEMU failed to respond for {elf}")

# Single-packet keep-alive and Connection: close no-stall check
p = start_qemu(tickless_elf)
try:
    for mode in ("keep-alive", "close"):
        for _ in range(10):
            r = subprocess.run(
                ["curl", "-sS", "--max-time", "1", "-H", f"Connection: {mode}", "http://10.99.0.2:1234/"],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            if r.returncode != 0 or b"Hello World!" not in r.stdout:
                raise RuntimeError(f"Single-packet {mode} check failed: rc={r.returncode}")
    print("PASS: single-packet keep-alive and Connection: close no-stall checks (10x each)")
finally:
    p.terminate()
    p.wait()
    time.sleep(0.1)

results = {"baseline": {lp: [] for lp in loads}, "tickless": {lp: [] for lp in loads}}
for run in range(runs):
    order = [("baseline", baseline_elf), ("tickless", tickless_elf)] if run % 2 == 0 else [("tickless", tickless_elf), ("baseline", baseline_elf)]
    for label, elf in order:
        p = start_qemu(elf)
        try:
            parts = []
            for c, pipe in loads:
                a0 = cpu_bd(p.pid)
                out = subprocess.check_output(
                    [bench_bin, "-addr", "10.99.0.2:1234", "-c", str(c), "-pipeline", str(pipe), "-d", duration, "-warmup", "400ms", "-quickack=true"],
                    text=True,
                ).strip()
                a1 = cpu_bd(p.pid)
                m = line_re.search(out)
                if not m:
                    raise RuntimeError(f"Unexpected bench output: {out}")
                d = {
                    "errs": int(m.group(4)),
                    "rps": float(m.group(5)),
                    "p50": float(m.group(6)),
                    "p99": float(m.group(8)),
                    "client_cpu": float(m.group(9)),
                    "vh": a1[1] - a0[1],
                    "io": a1[2] - a0[2],
                }
                results[label][(c, pipe)].append(d)
                rps, p50, p99, vh, io, errs = d["rps"], d["p50"], d["p99"], d["vh"], d["io"], d["errs"]
                parts.append(f"c={c}p{pipe}:{rps:.0f}rps(p50={p50:.2f}ms,p99={p99:.2f}ms,vh={vh:.2f}s,io={io:.2f}s,err={errs})")
            print(f"[run {run+1}/{runs}] {label:8s} | " + " | ".join(parts), flush=True)
        finally:
            p.terminate()
            p.wait()
            time.sleep(0.1)

print("\n=== Summary (TAP vhost=" + vhost + ", median across " + str(runs) + " alternating runs) ===")
for lp in loads:
    c, pipe = lp
    b = results["baseline"][lp]
    t = results["tickless"][lp]
    b_rps = [x["rps"] for x in b]
    t_rps = [x["rps"] for x in t]
    b_med = statistics.median(b_rps)
    t_med = statistics.median(t_rps)
    delta = (t_med - b_med) / b_med * 100.0
    b_p50 = statistics.median([x["p50"] for x in b])
    b_p99 = statistics.median([x["p99"] for x in b])
    b_errs = sum(x["errs"] for x in b)
    t_p50 = statistics.median([x["p50"] for x in t])
    t_p99 = statistics.median([x["p99"] for x in t])
    t_errs = sum(x["errs"] for x in t)
    print(
        f"c={c:2d} p={pipe} | "
        f"baseline med={b_med:8.1f} rps (range {min(b_rps):7.1f}-{max(b_rps):7.1f}, p50={b_p50:.3f}ms, p99={b_p99:.3f}ms, errs={b_errs}) | "
        f"tickless med={t_med:8.1f} rps (range {min(t_rps):7.1f}-{max(t_rps):7.1f}, p50={t_p50:.3f}ms, p99={t_p99:.3f}ms, errs={t_errs}) | "
        f"delta={delta:+6.1f}%"
    )
PY
' _ "$BASELINE_ELF" "$TICKLESS_ELF" "$TMP_BENCH_DIR/bench" "$RUNS" "$DURATION" "$VHOST"
