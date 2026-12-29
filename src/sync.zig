const builtin = @import("std").builtin;
const x64 = @import("x64.zig");

var interrupt_enabled: bool = false;

pub fn SpinLock(comptime T: type) type {
    return struct {
        locked: bool,
        ptr: *anyopaque,

        const This = @This();

        pub fn new(ptr: *T) This {
            return This{ .locked = false, .ptr = @as(*anyopaque, @alignCast(@ptrCast(ptr))) };
        }

        pub fn acquire(this: *volatile This) *T {
            pushcli();
            if (this.locked) {
                @panic("deadlock");
            }

            while (@atomicRmw(bool, &this.locked, builtin.AtomicRmwOp.Xchg, true, builtin.AtomicOrder.acquire)) {}

            return @as(*T, @alignCast(@ptrCast(this.ptr)));
        }

        pub fn release(this: *volatile This) void {
            _ = @atomicRmw(bool, &this.locked, builtin.AtomicRmwOp.Xchg, false, builtin.AtomicOrder.release);

            popcli();
        }
    };
}

// Wait until isReady(args...) returns true.
// isReady must look at the actual state, with the lock that protects it.
pub fn waitUntil(comptime isReady: anytype, args: anytype) void {
    while (!@call(.auto, isReady, args)) {
        asm volatile ("pause");
    }
}

var ncli: u32 = 0;

pub fn pushcli() void {
    const eflags = x64.readeflags();
    x64.cli();

    if (ncli == 0) {
        interrupt_enabled = (eflags & x64.EFLAGS_IF) != 0;
    }

    ncli += 1;
}

pub fn popcli() void {
    ncli -= 1;

    if (ncli == 0 and interrupt_enabled) {
        x64.sti();
    }
}
