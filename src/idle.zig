const interrupt = @import("interrupt.zig");
const param = @import("param.zig");
const lwip = @import("lwip.zig");
const tcpip = @import("tcpip.zig");
const sync = @import("sync.zig");
const timer = @import("timer.zig");
const lapic = @import("lapic.zig");
const x64 = @import("x64.zig");

// Must be called with interrupts disabled. Returns with interrupts enabled,
// whether or not it actually halted.
fn park(deadline_ns: ?u64) void {
    if (deadline_ns) |deadline| {
        const now = timer.getMonotonicNanoSeconds();
        if (deadline <= now) {
            x64.sti();
            return;
        }
        lapic.startOneShot(timer.IRQ_TIMER, timer.nsToLapicCounts(deadline - now));
    }
    // Experiment: wait for the next interrupt like hlt, but without giving up the CPU.
    const irq_count = @as(*volatile u64, &interrupt.irq_count);
    const seen = irq_count.*;
    x64.sti();
    while (irq_count.* == seen) asm volatile ("pause");
    lapic.stopTimer();
}

// Must be called with interrupts enabled and no SpinLock held, because it enables interrupts
// to sleep. Returns with interrupts enabled.
// isReady is called with interrupts disabled, so that a wakeup is not lost between the check
// and hlt. It must not block.
// deadline_ns is the monotonic time to check again at, even if there is no interrupt.
pub fn waitUntil(comptime isReady: anytype, args: anytype, deadline_ns: ?u64) void {
    sync.assertNoLocksHeld();
    while (true) {
        x64.cli();
        tcpip.processPending();
        if (@call(.auto, isReady, args)) {
            x64.sti();
            return;
        }
        park(mergeIdleDeadlineNs(deadline_ns));
    }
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
