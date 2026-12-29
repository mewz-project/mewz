const builtin = @import("std").builtin;
const param = @import("param.zig");
const lwip = @import("lwip.zig");
const sync = @import("sync.zig");
const tcpip = @import("tcpip.zig");
const timer = @import("timer.zig");
const lapic = @import("lapic.zig");
const x64 = @import("x64.zig");

fn park(deadline_ns: ?u64) void {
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

// Sleep until cond.isReady() returns true.
// isReady() is called with interrupts disabled, so that a wakeup is not lost between the check
// and hlt. It must not block.
// cond.deadlineNs() returns the monotonic time to check again at, or null if there is none.
pub fn waitUntil(cond: anytype) void {
    while (true) {
        x64.cli();
        tcpip.processPending();
        if (cond.isReady()) {
            x64.sti();
            return;
        }
        park(mergeIdleDeadlineNs(cond.deadlineNs()));
    }
}

const WaiterCondition = struct {
    waiter: *volatile sync.Waiter,

    pub fn isReady(self: *const @This()) bool {
        return !@atomicLoad(bool, &self.waiter.waiting, builtin.AtomicOrder.seq_cst);
    }

    pub fn deadlineNs(_: *const @This()) ?u64 {
        return null;
    }
};

pub fn wait(waiter: *volatile sync.Waiter) void {
    waitUntil(&WaiterCondition{ .waiter = waiter });
}

fn mergeIdleDeadlineNs(wasi_deadline_ns: ?u64) ?u64 {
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
