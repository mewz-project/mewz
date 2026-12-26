const Allocator = @import("std").mem.Allocator;

const heap = @import("heap.zig");
const log = @import("log.zig");
const stream = @import("stream.zig");
const sync = @import("sync.zig");
const lwip = @import("lwip.zig");
const net = @import("drivers/virtio/net.zig");
const timer = @import("timer.zig");
const util = @import("util.zig");
const wasi = @import("wasi.zig");
const types = @import("wasi/types.zig");
const x64 = @import("x64.zig");

const Stream = stream.Stream;

fn waitForNetwork(waiter: *volatile sync.Waiter) void {
    net.setTxDefer(false);
    net.flush();
    while (@atomicLoad(bool, &waiter.waiting, .seq_cst)) {
        const sleeptime_ms = blk: {
            const locked = lwip.acquire();
            defer lwip.release();
            locked.sys_check_timeouts();
            break :blk locked.sys_timeouts_sleeptime();
        };
        net.flush();

        const deadline_ns = if (timer.sleeptimeNsFromLwipMs(sleeptime_ms)) |sleeptime_ns|
            timer.getMonotonicNanoSeconds() + sleeptime_ns
        else
            null;

        x64.cli();
        if (@atomicLoad(bool, &waiter.waiting, .seq_cst)) {
            timer.haltArmed(deadline_ns);
        } else {
            x64.sti();
        }
    }
}

pub const IpAddr = extern struct {
    addr: u32,
};

pub const Socket = struct {
    pcb_addr: usize,
    buffer: sync.SpinLock(util.RingBuffer),
    waiter: sync.Waiter,
    fd: i32 = -1,
    flags: u16 = 0,
    is_connected: bool = false,
    is_read_shutdown: bool = false,
    is_write_shutdown: bool = false,
    is_listening: bool = false,

    const Self = @This();

    pub const Error = error{ Failed, Again };

    const BUFFER_SIZE: usize = 16384;

    pub fn new(af: wasi.AddressFamily, allocator: Allocator) Allocator.Error!Self {
        const buffer = try heap.runtime_allocator.create(util.RingBuffer);
        buffer.* = try util.RingBuffer.new(BUFFER_SIZE, allocator);
        var ret = Self{
            .pcb_addr = undefined,
            .buffer = sync.SpinLock(util.RingBuffer).new(buffer),
            .waiter = sync.Waiter.new(),
        };

        ret.pcb_addr = lwip.acquire().lwip_new_tcp_pcb(wasiToLwipAddressType(af));
        lwip.release();

        return ret;
    }

    pub fn newFromPcb(pcb: *anyopaque, allocator: Allocator) Allocator.Error!Self {
        const buffer = try heap.runtime_allocator.create(util.RingBuffer);
        buffer.* = try util.RingBuffer.new(BUFFER_SIZE, allocator);
        const ret = Self{
            .pcb_addr = @intFromPtr(pcb),
            .buffer = sync.SpinLock(util.RingBuffer).new(buffer),
            .waiter = sync.Waiter.new(),
        };

        return ret;
    }

    pub fn bind(self: *Self, ip_addr: *anyopaque, port: i32) Error!void {
        const pcb = @as(*anyopaque, @ptrFromInt(self.pcb_addr));
        const err = lwip.acquire().lwip_tcp_bind(pcb, ip_addr, port);
        lwip.release();
        if (err != 0) {
            return Error.Failed;
        }
    }

    pub fn listen(self: *Self, backlog: u8) Error!void {
        const pcb = @as(*anyopaque, @ptrFromInt(self.pcb_addr));

        const new_pcb_ptr = lwip.acquire().tcp_listen_with_backlog(pcb, backlog);
        lwip.release();
        if (new_pcb_ptr == null) {
            return Error.Failed;
        }
        self.pcb_addr = @intFromPtr(new_pcb_ptr);

        lwip.acquire().lwip_accept(new_pcb_ptr.?);
        lwip.release();

        self.is_listening = true;

        return;
    }

    pub fn accept(self: *Self) Error!i32 {
        var sock_buf = self.buffer.acquire();
        if (sock_buf.availableToRead() > 0) {
            var buf = [4]u8{ 0, 0, 0, 0 };
            if (sock_buf.read(buf[0..]) != 4) {
                @panic("accept: new file descriptor not found");
            }
            self.buffer.release();
            const new_fd = @as(*i32, @ptrCast(@alignCast(buf[0..].ptr)));
            return new_fd.*;
        }

        if (self.isNonBlocking()) {
            self.buffer.release();
            return Error.Again;
        }

        self.waiter.setWait();
        self.buffer.release();

        const pcb = @as(*anyopaque, @ptrFromInt(self.pcb_addr));
        lwip.acquire().lwip_accept(pcb);
        lwip.release();

        waitForNetwork(&self.waiter);

        return self.accept();
    }

    pub fn read(self: *Self, buffer: []u8) Stream.Error!usize {
        // if not connected, simply return read buffer even if it is empty
        if (!self.is_connected) {
            const size = self.buffer.acquire().read(buffer);
            self.buffer.release();
            return size;
        }

        const size = self.buffer.acquire().read(buffer);
        if (size > 0) {
            self.buffer.release();
            return size;
        }

        if (self.isNonBlocking()) {
            self.buffer.release();
            return Stream.Error.Again;
        }

        self.waiter.setWait();
        self.buffer.release();
        waitForNetwork(&self.waiter);
        return self.read(buffer);
    }

    pub fn send(self: *Self, buffer: []u8) Error!usize {
        const locked_lwip = lwip.acquire();
        defer lwip.release();

        const pcb = @as(*anyopaque, @ptrFromInt(self.pcb_addr));

        const len = @min(buffer.len, locked_lwip.lwip_tcp_sndbuf(pcb));

        if (len == 0) {
            net.flush();
            return Error.Again;
        }

        const err = locked_lwip.lwip_send(pcb, buffer.ptr, len);
        if (err < 0) {
            log.warn.printf("lwip_send failed: {d}\n", .{err});
            return Error.Failed;
        }
        if (net.isTxDeferred()) {
            locked_lwip.lwip_tcp_output_pcb(pcb);
        } else {
            net.flush();
        }

        return len;
    }

    pub fn connect(self: *Self, ip_addr: *anyopaque, port: i32) Error!void {
        const pcb = @as(*anyopaque, @ptrFromInt(self.pcb_addr));
        self.waiter.setWait();
        const err = lwip.acquire().lwip_connect(pcb, ip_addr, port);
        lwip.release();

        if (err != 0) {
            return Error.Failed;
        }
        waitForNetwork(&self.waiter);

        return;
    }

    pub fn shutdown(self: *Self, read_close: bool, write_close: bool) Error!void {
        if (self.alreadyClosed()) {
            return;
        }

        const pcb = @as(*anyopaque, @ptrFromInt(self.pcb_addr));
        const read_flag: i32 = if (read_close) 1 else 0;
        const write_flag: i32 = if (write_close) 1 else 0;

        // ensure releasing pcb and unsetting fd are done atomically
        const locked_lwip = lwip.acquire();
        defer lwip.release();

        const err = locked_lwip.tcp_shutdown(pcb, read_flag, write_flag);
        if (err != 0) {
            return Error.Failed;
        }
        net.flush();

        if (read_close) {
            self.is_read_shutdown = true;
        }
        if (write_close) {
            self.is_write_shutdown = true;
        }

        if (self.alreadyClosed()) {
            locked_lwip.lwip_unset_fd(@as(*anyopaque, @ptrFromInt(self.pcb_addr)));
        }

        return;
    }

    pub fn close(self: *Self) Error!void {
        if (!self.alreadyClosed()) {
            // ensure releasing pcb and unsetting fd are done atomically
            const locked_lwip = lwip.acquire();
            defer lwip.release();

            const pcb = @as(*anyopaque, @ptrFromInt(self.pcb_addr));
            const err = locked_lwip.lwip_tcp_close(pcb);
            if (err != 0) {
                return Error.Failed;
            }

            locked_lwip.lwip_unset_fd(@as(*anyopaque, @ptrFromInt(self.pcb_addr)));
            net.flush();
        }

        self.waiter.waiting = false;
        self.is_connected = false;

        self.buffer.acquire().deinit(heap.runtime_allocator);
        self.buffer.release();
        heap.runtime_allocator.destroy(@as(*util.RingBuffer, @ptrCast(@alignCast(self.buffer.ptr))));
    }

    pub fn getRemoteAddr(self: *Self) *IpAddr {
        const pcb = @as(*anyopaque, @ptrFromInt(self.pcb_addr));
        const addr = lwip.acquire().lwip_get_remote_ip(pcb);
        lwip.release();
        return addr;
    }

    pub fn getLocalAddr(self: *Self) *IpAddr {
        const pcb = @as(*anyopaque, @ptrFromInt(self.pcb_addr));
        const addr = lwip.acquire().lwip_get_local_ip(pcb);
        lwip.release();
        return addr;
    }

    pub fn getRemotePort(self: *Self) u16 {
        const pcb = @as(*anyopaque, @ptrFromInt(self.pcb_addr));
        const port = lwip.acquire().lwip_get_remote_port(pcb);
        lwip.release();
        return port;
    }

    pub fn getLocalPort(self: *Self) u16 {
        const pcb = @as(*anyopaque, @ptrFromInt(self.pcb_addr));
        const port = lwip.acquire().lwip_get_local_port(pcb);
        lwip.release();
        return port;
    }

    pub fn setFd(self: *Self, fd: i32) void {
        self.fd = fd;
        lwip.acquire().lwip_set_fd(@as(*anyopaque, @ptrFromInt(self.pcb_addr)), &self.fd);
        lwip.release();
    }

    pub fn bytesCanRead(self: *Self) ?usize {
        const buf = self.buffer.acquire();
        defer self.buffer.release();
        const nbytes = buf.availableToRead();

        if (nbytes == 0) {
            if (!self.is_listening and !self.is_connected) {
                return 0;
            }

            return null;
        }

        // if the socket is listening, return the number of connections available
        if (self.is_listening) {
            return nbytes / 4;
        }

        return nbytes;
    }

    pub fn bytesCanWrite(self: *Self) ?usize {
        if (!self.is_listening and !self.is_connected) {
            return 0;
        }

        const buf = self.buffer.acquire();
        defer self.buffer.release();
        const nbytes = buf.availableToWrite();

        if (nbytes == 0) {
            return null;
        }

        return nbytes;
    }

    fn alreadyClosed(self: *Self) bool {
        return self.is_read_shutdown and self.is_write_shutdown;
    }

    fn isNonBlocking(self: *Self) bool {
        return self.flags & types.FdFlag.NonBlock.toInt() != 0;
    }
};

fn wasiToLwipAddressType(t: wasi.AddressFamily) u8 {
    switch (t) {
        wasi.AddressFamily.INET4 => return 0,
        wasi.AddressFamily.INET6 => return 6,
        wasi.AddressFamily.Unspec => return 46,
    }
}

pub const ResolveError = error{
    Failed,
    Noname,
    Memory,
};

var dns_waiter: sync.Waiter = sync.Waiter.new();

pub fn ipAddrFromOctets(octets: [4]u8) IpAddr {
    var addr: u32 = 0;
    @memcpy(@as([*]u8, @ptrCast(&addr))[0..4], &octets);
    return .{ .addr = addr };
}

pub fn parseIpv4Address(buf: []const u8) ?[4]u8 {
    var result: [4]u8 = undefined;
    var x: u8 = 0;
    var index: u8 = 0;
    var saw_any_digits = false;
    var has_zero_prefix = false;
    for (buf) |c| {
        if (c == '.') {
            if (!saw_any_digits or index == 3) return null;
            result[index] = x;
            index += 1;
            x = 0;
            saw_any_digits = false;
            has_zero_prefix = false;
        } else if (c >= '0' and c <= '9') {
            if (c == '0' and !saw_any_digits) {
                has_zero_prefix = true;
            } else if (has_zero_prefix) {
                return null;
            }
            saw_any_digits = true;
            x = @import("std").math.mul(u8, x, 10) catch return null;
            x = @import("std").math.add(u8, x, c - '0') catch return null;
        } else {
            return null;
        }
    }
    if (index == 3 and saw_any_digits) {
        result[index] = x;
        return result;
    }
    return null;
}

pub fn resolveHostname(hostname: []const u8) ResolveError![4]u8 {
    if (hostname.len == 0) return ResolveError.Noname;
    if (hostname.len >= 256) return ResolveError.Failed;

    var buf: [256]u8 = undefined;
    @memcpy(buf[0..hostname.len], hostname);
    buf[hostname.len] = 0;

    var ip: [4]u8 = undefined;
    const ret = lwip.acquire().lwip_dns_resolve_ipv4(@ptrCast(&buf[0]), &ip);
    if (ret == 0) {
        lwip.release();
        return ip;
    }
    if (ret != 1) {
        lwip.release();
        return ResolveError.Failed;
    }
    dns_waiter.setWait();

    lwip.release();
    waitForNetwork(@volatileCast(&dns_waiter));

    const result = lwip.acquire().lwip_dns_resolve_result(&ip);
    lwip.release();
    if (result != 0) {
        return ResolveError.Failed;
    }

    return ip;
}

pub extern fn init(ip: u32, netmask: u32, gateway: u32, dns: u32, macaddr: *[6]u8) void;

export fn transmit(addr: [*c]u8, size: u32) callconv(.c) void {
    const data = addr[0..size];
    const dev = net.virtio_net orelse return;
    dev.transmit(data);
}

export fn socketPush(fd: i32, ptr: [*]u8, len: usize) i32 {
    const s = stream.fd_table.get(fd) orelse @panic("socketPush: invalid fd");
    var socket = switch (s.*) {
        stream.Stream.socket => &s.socket,
        else => @panic("socketPush: invalid fd"),
    };

    const buffer = ptr[0..len];
    const sock_buf = socket.buffer.acquire();
    defer socket.buffer.release();
    sock_buf.write(buffer) catch return -1;
    return 0;
}

export fn notifyAccepted(pcb: *anyopaque, fd: i32) callconv(.c) ?*i32 {
    // unset waiter
    const s = stream.fd_table.get(fd) orelse @panic("notifyAccepted: invalid fd");
    var socket = switch (s.*) {
        stream.Stream.socket => &s.socket,
        else => @panic("notifyAccepted: invalid fd"),
    };
    socket.waiter.waiting = false;

    // create new socket
    var new_socket = Socket.newFromPcb(pcb, heap.runtime_allocator) catch return null;
    new_socket.is_connected = true;
    const new_fd = stream.fd_table.set(Stream{ .socket = new_socket }) catch return null;
    var set_stream = stream.fd_table.get(new_fd) orelse @panic("notifyConnected: new_socket is not set");
    const set_socket = &set_stream.socket;

    return &set_socket.*.fd;
}

// This function is called when in the lwIP receive callback.
// It notifies the socket that data is available by setting the waiter.
export fn notifyReceived(fd: i32) callconv(.c) void {
    const s = stream.fd_table.get(fd) orelse @panic("notifyConnected: invalid fd");
    var socket = switch (s.*) {
        stream.Stream.socket => &s.socket,
        else => @panic("notifyReceived: invalid fd"),
    };

    // This function is called from the interrupt handler,
    // so we don't need to make it atomic.
    socket.waiter.waiting = false;
}

export fn notifyConnected(fd: i32) callconv(.c) void {
    const s = stream.fd_table.get(fd) orelse @panic("notifyConnected: invalid fd");
    var socket = switch (s.*) {
        stream.Stream.socket => &s.socket,
        else => @panic("notifyConnected: invalid fd"),
    };
    socket.is_connected = true;
    socket.waiter.waiting = false;
}

export fn notifyClosed(fd: i32) callconv(.c) void {
    // if the socket is already closed, just return
    const s = stream.fd_table.get(fd) orelse return;
    var socket = switch (s.*) {
        stream.Stream.socket => &s.socket,
        else => @panic("notifyClosed: invalid fd"),
    };
    socket.is_connected = false;
    socket.waiter.waiting = false;
}

export fn notifyError(fd: i32, err: i32) callconv(.c) void {
    _ = err;

    // if the socket is already closed, just return
    const s = stream.fd_table.get(fd) orelse return;
    var socket = switch (s.*) {
        stream.Stream.socket => &s.socket,
        else => @panic("notifyError: invalid fd"),
    };

    socket.waiter.waiting = false;
    socket.is_connected = false;
    socket.is_read_shutdown = true;
    socket.is_write_shutdown = true;
}

export fn notifyDnsComplete() callconv(.c) void {
    dns_waiter.waiting = false;
}
