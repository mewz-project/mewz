const std = @import("std");
const heap = @import("heap.zig");
const log = @import("log.zig");
const lwip = @import("lwip.zig");
const net = @import("drivers/virtio/net.zig");
const param = @import("param.zig");
const stream = @import("stream.zig");
const timer = @import("timer.zig");
const types = @import("wasi/types.zig");
const x64 = @import("x64.zig");

const ArrayList = std.array_list.Managed;

const WasiError = types.WasiError;
const WasiSubscription = types.Subscription;
const Event = types.Event;
const EventFdReadwrite = types.EventFdReadwrite;
const EventType = types.EventType;

const Stream = stream.Stream;
const Timer = timer.Timer;

const Subscription = struct {
    target: Target,
    userdata: u64,

    const Self = @This();

    pub fn toEvent(self: *Self) ?Event {
        switch (self.target) {
            .fd_read => |s| {
                const nbytes = s.bytesCanRead() orelse return null;
                return Event{
                    .userdata = self.userdata,
                    .err = WasiError.SUCCESS.toU16(),
                    .eventtype = EventType.fd_read.toInt(),
                    .event_fd_readwrite = EventFdReadwrite{
                        .nbytes = nbytes,
                        .flags = s.flags(),
                    },
                };
            },
            .fd_write => |s| {
                const nbytes = s.bytesCanWrite() orelse return null;
                return Event{
                    .userdata = self.userdata,
                    .err = WasiError.SUCCESS.toU16(),
                    .eventtype = EventType.fd_write.toInt(),
                    .event_fd_readwrite = EventFdReadwrite{
                        .nbytes = nbytes,
                        .flags = s.flags(),
                    },
                };
            },
            .clock => |c| {
                if (!c.isFinished()) return null;
                return Event{
                    .userdata = self.userdata,
                    .err = WasiError.SUCCESS.toU16(),
                    .eventtype = EventType.clock.toInt(),
                    .event_fd_readwrite = EventFdReadwrite{ .nbytes = 0, .flags = 0 },
                };
            },
        }
    }

    pub fn isSocket(self: Self) bool {
        return switch (self.target) {
            .fd_read, .fd_write => |s| s.* == .socket,
            .clock => false,
        };
    }
};

const Target = union(enum) {
    fd_read: *Stream,
    fd_write: *Stream,
    clock: *Timer,
};

pub fn poll(wasi_subscriptions: []WasiSubscription, events: []Event, nsubscriptions: i32) i32 {
    var nevents: usize = 0;
    const n = @as(usize, @intCast(nsubscriptions));
    // FIXME: Can we avoid allocating this?
    var subscriptions = heap.runtime_allocator.alloc(?Subscription, n) catch @panic("failed to allocate memory for subscriptions: out of memory");
    var clock_timers = ArrayList(*Timer).init(heap.runtime_allocator);

    defer heap.runtime_allocator.free(subscriptions);
    defer {
        for (clock_timers.items) |t| {
            heap.runtime_allocator.destroy(t);
        }
        clock_timers.deinit();
    }
    for (wasi_subscriptions, 0..) |sub, i| {
        const eventtype = EventType.fromInt(sub.content.tag);
        if (eventtype == null) {
            events[nevents] = Event{
                .userdata = sub.userdata,
                .err = WasiError.INVAL.toU16(),
                .eventtype = sub.content.tag,
                .event_fd_readwrite = EventFdReadwrite{ .nbytes = 0, .flags = 0 },
            };
            nevents += 1;
            continue;
        }
        switch (eventtype.?) {
            EventType.fd_read, EventType.fd_write => {
                const fd = if (eventtype.? == EventType.fd_read)
                    sub.content.type.fd_read.fd
                else
                    sub.content.type.fd_write.fd;

                const s = stream.fd_table.get(fd);
                if (s == null) {
                    events[nevents] = Event{
                        .userdata = sub.userdata,
                        .err = WasiError.BADF.toU16(),
                        .eventtype = eventtype.?.toInt(),
                        .event_fd_readwrite = EventFdReadwrite{ .nbytes = 0, .flags = 0 },
                    };
                    nevents += 1;
                    continue;
                }

                const target = if (eventtype.? == EventType.fd_read)
                    Target{ .fd_read = s.? }
                else
                    Target{ .fd_write = s.? };

                subscriptions[i] = Subscription{
                    .target = target,
                    .userdata = sub.userdata,
                };
            },
            EventType.clock => {
                const clock = sub.content.type.clock;
                const t = heap.runtime_allocator.create(Timer) catch @panic("failed to allocate memory for clock timer: out of memory");
                t.* = timer.Timer.newFromWasiClock(
                    clock.identifier,
                    clock.timeout,
                    clock.isAbsolute(),
                ) orelse {
                    heap.runtime_allocator.destroy(t);
                    events[nevents] = Event{
                        .userdata = sub.userdata,
                        .err = WasiError.INVAL.toU16(),
                        .eventtype = EventType.clock.toInt(),
                        .event_fd_readwrite = EventFdReadwrite{ .nbytes = 0, .flags = 0 },
                    };
                    nevents += 1;
                    continue;
                };
                clock_timers.append(t) catch {
                    heap.runtime_allocator.destroy(t);
                    @panic("failed to track clock timer: out of memory");
                };

                subscriptions[i] = Subscription{
                    .target = Target{
                        .clock = t,
                    },
                    .userdata = sub.userdata,
                };
            },
        }
    }

    if (param.params.isNetworkEnabled()) {
        net.setTxDefer(false);
        net.flush();
    }
    var socket_events: usize = 0;

    while (nevents == 0) {
        if (param.params.isNetworkEnabled()) {
            lwip.acquire().sys_check_timeouts();
            lwip.release();
            net.flush();
        }

        nevents = collectEvents(subscriptions, events, &socket_events);
        if (nevents != 0) break;

        const deadline_ns = nextIdleDeadlineNs(subscriptions);
        x64.cli();
        nevents = collectEvents(subscriptions, events, &socket_events);
        if (nevents == 0) {
            timer.haltArmed(deadline_ns);
        } else {
            x64.sti();
        }
    }

    if (param.params.isNetworkEnabled() and socket_events > 1) {
        net.setTxDefer(true);
    }
    return @as(i32, @intCast(nevents));
}

fn collectEvents(subscriptions: []?Subscription, events: []Event, socket_events: *usize) usize {
    var nevents: usize = 0;
    socket_events.* = 0;
    for (subscriptions) |s| {
        var sub = s orelse continue;
        const event = sub.toEvent() orelse continue;
        events[nevents] = event;
        nevents += 1;
        if (sub.isSocket()) {
            socket_events.* += 1;
        }
    }
    return nevents;
}

fn nextIdleDeadlineNs(subscriptions: []?Subscription) ?u64 {
    const now = timer.getMonotonicNanoSeconds();
    var deadline_ns: ?u64 = null;

    for (subscriptions) |s| {
        const sub = s orelse continue;
        switch (sub.target) {
            .clock => |clock| {
                const candidate = now + clock.remainingNs();
                deadline_ns = if (deadline_ns) |current| @min(current, candidate) else candidate;
            },
            else => {},
        }
    }

    if (param.params.isNetworkEnabled()) {
        const sleeptime_ms = lwip.acquire().sys_timeouts_sleeptime();
        lwip.release();
        if (timer.sleeptimeNsFromLwipMs(sleeptime_ms)) |sleeptime_ns| {
            const candidate = now + sleeptime_ns;
            deadline_ns = if (deadline_ns) |current| @min(current, candidate) else candidate;
        }
    }

    return deadline_ns;
}

fn dumpSubscriptions(subscriptions: []?Subscription) void {
    for (subscriptions) |sub| {
        if (sub == null) {
            continue;
        }
        switch (sub.?.target) {
            Target.fd_read => |s| {
                log.debug.printf("fd_read: {}\n", .{s.socket.fd});
            },
            .fd_write => |s| {
                log.debug.printf("fd_write: {}\n", .{s.socket.fd});
            },
            .clock => {
                log.debug.print("clock\n");
            },
        }
    }
}
