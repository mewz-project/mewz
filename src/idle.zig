const builtin = @import("std").builtin;
const options = @import("options");
const param = @import("param.zig");
const lwip = @import("lwip.zig");
const net = @import("drivers/virtio/net.zig");
const sync = @import("sync.zig");
const timer = @import("timer.zig");
const lapic = @import("lapic.zig");
const x64 = @import("x64.zig");
const log = @import("log.zig");
const common = @import("drivers/virtio/common.zig");

pub var drive_count: u64 = 0;
var last_diag_ns: u64 = 0;

pub fn drive() void {
    if (!param.params.isNetworkEnabled()) return;
    _ = @atomicRmw(u64, &drive_count, .Add, 1, .monotonic);
    sync.pushcli();
    defer sync.popcli();
    net.drainRx();
    const locked = lwip.acquire();
    locked.sys_check_timeouts();
    lwip.release();
    net.flushPendingTx();
    if (comptime options.notify_diag) printDiag();
}

fn printDiag() void {
    const now = timer.getMonotonicNanoSeconds();
    if (now -% last_diag_ns < 1_000_000_000) return;
    last_diag_ns = now;
    const snap = net.snapshot() orelse return;
    log.fatal.printf(
        "DIAG t_ms={d} drive={d} rx_kick={d} rx_skip={d} tx_kick={d} tx_skip={d} rx_last={d} rx_used={d} rx_avail={d} rx_pend={d} rx_ue={d} rx_ae={d} rx_ln={d} tx_last={d} tx_used={d} tx_avail={d} tx_pend={d} tx_free={d} tx_ue={d} tx_ae={d} tx_ln={d}\n",
        .{
            now / 1_000_000,
            drive_count,
            common.notify_stats.kicks[0],
            common.notify_stats.skips[0],
            common.notify_stats.kicks[1],
            common.notify_stats.skips[1],
            snap.rx_last_used,
            snap.rx_used,
            snap.rx_avail,
            snap.rx_pending,
            snap.rx_used_event,
            snap.rx_avail_event,
            snap.rx_last_notified,
            snap.tx_last_used,
            snap.tx_used,
            snap.tx_avail,
            snap.tx_pending,
            snap.tx_free,
            snap.tx_used_event,
            snap.tx_avail_event,
            snap.tx_last_notified,
        },
    );
}

pub fn park(deadline_ns: ?u64) void {
    if (deadline_ns) |deadline| {
        const now = timer.getMonotonicNanoSeconds();
        if (deadline <= now) {
            x64.sti();
            return;
        }
        lapic.startOneShot(timer.IRQ_TIMER, timer.nsToLapicCounts(deadline - now));
    }
    x64.stiHlt();
    lapic.stopTimer();
}

pub fn wait(waiter: *volatile sync.Waiter) void {
    while (true) {
        drive();
        if (!@atomicLoad(bool, &waiter.waiting, builtin.AtomicOrder.seq_cst)) break;
        x64.cli();
        drive();
        if (!@atomicLoad(bool, &waiter.waiting, builtin.AtomicOrder.seq_cst)) {
            x64.sti();
            break;
        }
        park(lwipIdleDeadlineNs());
    }
}

pub fn mergeIdleDeadlineNs(wasi_deadline_ns: ?u64) ?u64 {
    var deadline = wasi_deadline_ns;
    if (param.params.isNetworkEnabled()) {
        if (lwipIdleDeadlineNs()) |lwip_deadline| {
            deadline = if (deadline) |d| @min(d, lwip_deadline) else lwip_deadline;
        }
    }
    return deadline;
}

pub fn printStats() void {
    log.fatal.printf(
        "TXSTATS drive={d} rx_kick={d} rx_skip={d} tx_kick={d} tx_skip={d}\n",
        .{
            drive_count,
            common.notify_stats.kicks[0],
            common.notify_stats.skips[0],
            common.notify_stats.kicks[1],
            common.notify_stats.skips[1],
        },
    );
}

fn lwipIdleDeadlineNs() ?u64 {
    const now = timer.getMonotonicNanoSeconds();
    const ms = lwip.acquire().sys_timeouts_sleeptime();
    lwip.release();
    if (timer.sleeptimeNsFromLwipMs(ms)) |ns| {
        return now + ns;
    }
    return null;
}