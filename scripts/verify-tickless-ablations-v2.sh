#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT=$(git rev-parse --show-toplevel)
cd "$REPO_ROOT"
NET=./scripts/run-integration-net.sh
REPORT=build/tickless-ablation-report.txt

run() {
  local name="$1"
  shift
  echo "======== $name ========"
  git checkout -- src/poll.zig src/tcpip.zig
  sed -i 's/rx_end_tx_kick_enabled: bool = false/rx_end_tx_kick_enabled: bool = true/' src/drivers/virtio/net.zig 2>/dev/null || true
  "$@"
  if $NET >>"$REPORT" 2>&1; then
    echo "RESULT $name PASS" | tee -a "$REPORT"
  else
    echo "RESULT $name FAIL" | tee -a "$REPORT"
    rg '\[LOG FATAL\]' build/qemu-serial.log | tail -1 >>"$REPORT" || true
  fi
}

: >"$REPORT"
echo "report $(date -Iseconds)" >>"$REPORT"

run baseline true

run no_plan_c sed -i 's/net.setTxDefer(true);/\/\/ plan-c off/' src/poll.zig

run no_rx_kick sed -i 's/rx_end_tx_kick_enabled: bool = true/rx_end_tx_kick_enabled: bool = false/' src/drivers/virtio/net.zig

run no_poll_idle python3 -c "
from pathlib import Path
p=Path('src/poll.zig'); t=p.read_text()
b='''        if (param.params.isNetworkEnabled()) {
            const now = timer.getMonotonicNanoSeconds();
            if (now -% last_timeout_check_ns >= 1_000_000) {
                last_timeout_check_ns = now;
                lwip.acquire().sys_check_timeouts();
                lwip.release();
                net.flush();
            }
        }

'''
p.write_text(t.replace(b,'').replace('    var last_timeout_check_ns = timer.getMonotonicNanoSeconds();\n',''))
"

run no_wait_idle python3 -c "
from pathlib import Path
p=Path('src/tcpip.zig'); t=p.read_text()
o='''    const interval_ns: u64 = 10_000_000;
    var last_check_ns = timer.getMonotonicNanoSeconds();
    while (@atomicLoad(bool, &waiter.waiting, .seq_cst)) {
        const now = timer.getMonotonicNanoSeconds();
        if (now -% last_check_ns >= interval_ns) {
            last_check_ns = now;
            lwip.acquire().sys_check_timeouts();
            lwip.release();
            net.flush();
        }
        asm volatile (\"pause\");
    }
'''
p.write_text(t.replace(o,'    waiter.wait();\n'))
"

run no_both_idle python3 - <<'PY'
from pathlib import Path
b = """        if (param.params.isNetworkEnabled()) {
            const now = timer.getMonotonicNanoSeconds();
            if (now -% last_timeout_check_ns >= 1_000_000) {
                last_timeout_check_ns = now;
                lwip.acquire().sys_check_timeouts();
                lwip.release();
                net.flush();
            }
        }

"""
o = """    const interval_ns: u64 = 10_000_000;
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
p = Path("src/poll.zig")
t = p.read_text().replace(b, "").replace("    var last_timeout_check_ns = timer.getMonotonicNanoSeconds();\n", "")
p.write_text(t)
p = Path("src/tcpip.zig")
p.write_text(p.read_text().replace(o, "    waiter.wait();\n"))
PY

run no_poll_entry_and_idle python3 -c "
from pathlib import Path
p=Path('src/poll.zig'); t=p.read_text()
t=t.replace('''    if (param.params.isNetworkEnabled()) {
        net.setTxDefer(false);
        net.flush();
    }
''','')
b='''        if (param.params.isNetworkEnabled()) {
            const now = timer.getMonotonicNanoSeconds();
            if (now -% last_timeout_check_ns >= 1_000_000) {
                last_timeout_check_ns = now;
                lwip.acquire().sys_check_timeouts();
                lwip.release();
                net.flush();
            }
        }

'''
t=t.replace(b,'').replace('    var last_timeout_check_ns = timer.getMonotonicNanoSeconds();\n','')
p.write_text(t)
"

git checkout -- src/poll.zig src/tcpip.zig
sed -i 's/rx_end_tx_kick_enabled: bool = false/rx_end_tx_kick_enabled: bool = true/' src/drivers/virtio/net.zig 2>/dev/null || true
rg '^RESULT' "$REPORT"