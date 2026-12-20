#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT=$(git rev-parse --show-toplevel)
cd "$REPO_ROOT"
NET="$REPO_ROOT/scripts/run-integration-net.sh"
REPORT="$REPO_ROOT/build/tickless-ablation-report.txt"
mkdir -p build

if ! git diff --quiet || ! git diff --cached --quiet; then
  echo "working tree must be clean" >&2
  exit 1
fi

run_case() {
  local name="$1"
  shift
  echo "======== CASE: $name ========"
  git checkout -- src/drivers/virtio/net.zig src/poll.zig src/tcpip.zig 2>/dev/null || true
  "$@"
  if "$NET" >>"$REPORT" 2>&1; then
    echo "RESULT $name PASS" | tee -a "$REPORT"
  else
    echo "RESULT $name FAIL" | tee -a "$REPORT"
  fi
  git checkout -- src/drivers/virtio/net.zig src/poll.zig src/tcpip.zig 2>/dev/null || true
}

: >"$REPORT"
echo "tickless ablation report $(date -Iseconds)" >>"$REPORT"

run_case baseline true

run_case no_plan_c_defer sed -i 's/net.setTxDefer(true);/\/\/ ablation: no plan C/' src/poll.zig

run_case no_rx_end_tx_kick sed -i 's/pub var rx_end_tx_kick_enabled: bool = true;/pub var rx_end_tx_kick_enabled: bool = false;/' src/drivers/virtio/net.zig

run_case no_poll_idle_loop python3 - <<'PY'
from pathlib import Path
p = Path("src/poll.zig")
t = p.read_text()
block = """        if (param.params.isNetworkEnabled()) {
            const now = timer.getMonotonicNanoSeconds();
            if (now -% last_timeout_check_ns >= 1_000_000) {
                last_timeout_check_ns = now;
                lwip.acquire().sys_check_timeouts();
                lwip.release();
                net.flush();
            }
        }

"""
if block not in t:
    raise SystemExit("poll block not found")
t = t.replace(block, "        // ablation: poll idle loop removed\n\n")
t = t.replace("    var last_timeout_check_ns = timer.getMonotonicNanoSeconds();\n", "")
p.write_text(t)
PY

run_case no_wait_idle_loop python3 - <<'PY'
from pathlib import Path
p = Path("src/tcpip.zig")
t = p.read_text()
old = """    const interval_ns: u64 = 10_000_000;
    var last_check_ns = timer.getMonotonicNanoSeconds();
    while (@atomicLoad(bool, &waiter.waiting, .seq_cst)) {
        const now = timer.getMonotonicNanoSeconds();
        if (now -% last_check_ns >= interval_ns) {
            last_check_ns = now;
            lwip.acquire().sys_check_timeouts();
            lwip.release();
            net.flush();
        }
        asm volatile ("pause");
    }
"""
new = """    waiter.wait();
"""
if old not in t:
    raise SystemExit("wait block not found")
p.write_text(t.replace(old, new))
PY

run_case no_both_idle_loops python3 - <<'PY'
from pathlib import Path
# poll
p = Path("src/poll.zig")
t = p.read_text()
block = """        if (param.params.isNetworkEnabled()) {
            const now = timer.getMonotonicNanoSeconds();
            if (now -% last_timeout_check_ns >= 1_000_000) {
                last_timeout_check_ns = now;
                lwip.acquire().sys_check_timeouts();
                lwip.release();
                net.flush();
            }
        }

"""
t = t.replace(block, "        // ablation: poll idle loop removed\n\n")
p.write_text(t)
# wait
p = Path("src/tcpip.zig")
t = p.read_text()
old = """    const interval_ns: u64 = 10_000_000;
    var last_check_ns = timer.getMonotonicNanoSeconds();
    while (@atomicLoad(bool, &waiter.waiting, .seq_cst)) {
        const now = timer.getMonotonicNanoSeconds();
        if (now -% last_check_ns >= interval_ns) {
            last_check_ns = now;
            lwip.acquire().sys_check_timeouts();
            lwip.release();
            net.flush();
        }
        asm volatile ("pause");
    }
"""
t = t.replace(old, "    waiter.wait();\n")
p.write_text(t)
PY

run_case tx_batch_threshold_8 sed -i 's/TX_BATCH_THRESHOLD: u16 = 64;/TX_BATCH_THRESHOLD: u16 = 8;/' src/drivers/virtio/net.zig

run_case tx_batch_threshold_half sed -i 's/TX_BATCH_THRESHOLD: u16 = 64;/TX_BATCH_THRESHOLD: u16 = 16;/' src/drivers/virtio/net.zig

echo "done" >>"$REPORT"
cat "$REPORT" | rg '^RESULT'