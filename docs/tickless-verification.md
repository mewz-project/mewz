# Tickless PR verification notes (#125 / #111)

Scope for **#125**: tickless LAPIC timer removal, boundary TX kicks, Plan C (`tx_deferred`), virtio batch notify (`avail_idx_shadow`, PCI `notify_addr`, `TX_BATCH_THRESHOLD`). **`VIRTIO_F_RING_EVENT_IDX` is out of scope** and is tracked for a follow-up PR (`virtio-ring-event-idx` branch snapshot).

## Gates

| Check | Command |
|-------|---------|
| Build + kernel tests | `zig build -Dtest=true` |
| CI-style integration | `scripts/integration-test.sh` |
| Net-only integration (faster) | `scripts/run-integration-net.sh` |

## Ablation (local)

`scripts/verify-tickless-ablations-v2.sh` restores `poll.zig` / `tcpip.zig` from git between cases; patches `net.zig` / `poll.zig` only for each ablation. Report: `build/tickless-ablation-report.txt`.

Expected on user netdev SLIRP setup (2026-12-20):

| Case | Result | Interpretation |
|------|--------|----------------|
| baseline | PASS | Current tree |
| no_plan_c | FAIL | Plan C defer required |
| no_rx_kick | FAIL | RX-end TX kick required |
| no_poll_idle | PASS | 1 ms poll idle loop optional (this harness) |
| no_wait_idle | FAIL | 10 ms wait idle loop required |
| no_both_idle | PASS | Both idle loops optional (this harness) |
| no_poll_entry_and_idle | FAIL | Poll entry flush + at least one idle path required |

Throughput acceptance: **mewz-benchmark** CI on the PR branch (not duplicated here).

## Kernel self-tests

`src/wasi.zig` integration path includes virtio netdev self-tests (`net.selfTestRxEndTxKick*`), poll-entry deferred TX flush, and Plan C multi-socket defer latch. RX-end kick is not covered by a guest HTTP e2e test (poll entry would flush defer first); kernel self-tests cover that path.