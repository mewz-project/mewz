const builtin = @import("std").builtin;
const param = @import("param.zig");
const lwip = @import("lwip.zig");
const net = @import("drivers/virtio/net.zig");
const sync = @import("sync.zig");
const timer = @import("timer.zig");
const lapic = @import("lapic.zig");
const x64 = @import("x64.zig");

pub fn drive() void {
    if (!param.params.isNetworkEnabled()) return;
    sync.pushcli();
    defer sync.popcli();
    net.drainRx();
    const locked = lwip.acquire();
    locked.sys_check_timeouts();
    lwip.release();
    net.flushPendingTx();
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

fn lwipIdleDeadlineNs() ?u64 {
    const now = timer.getMonotonicNanoSeconds();
    const ms = lwip.acquire().sys_timeouts_sleeptime();
    lwip.release();
    if (timer.sleeptimeNsFromLwipMs(ms)) |ns| {
        return now + ns;
    }
    return null;
}
