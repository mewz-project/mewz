const std = @import("std");
const Allocator = std.mem.Allocator;

const heap = @import("heap.zig");
const idle = @import("idle.zig");
const log = @import("log.zig");
const param = @import("param.zig");
const stream = @import("stream.zig");
const sync = @import("sync.zig");
const lwip = @import("lwip.zig");
const net = @import("drivers/virtio/net.zig");
const util = @import("util.zig");
const virito_net = @import("drivers/virtio/net.zig");
const wasi = @import("wasi.zig");
const types = @import("wasi/types.zig");

const Stream = stream.Stream;

pub const IpAddr = extern struct {
    addr: u32,
};

pub const Socket = struct {
    // null after lwIP has freed the pcb or taken over closing it.
    pcb: ?*lwip.Pcb,
    connection: sync.SpinLock(Connection),
    fd: i32 = -1,
    flags: u16 = 0,

    const Self = @This();

    pub const Error = error{ Failed, Again };

    const BUFFER_SIZE: usize = 16384;

    const Status = enum {
        unconnected,
        listening,
        connected,
        closed,
        failed,
    };

    const Connection = struct {
        buffer: util.RingBuffer,
        status: Status,
        is_read_shutdown: bool = false,
        is_write_shutdown: bool = false,

        fn new(status: Status, allocator: Allocator) Allocator.Error!*Connection {
            const connection = try heap.runtime_allocator.create(Connection);
            connection.* = .{
                .buffer = try util.RingBuffer.new(BUFFER_SIZE, allocator),
                .status = status,
            };
            return connection;
        }
    };

    // Take the lwIP lock and return the pcb, or null without the lock if there is no pcb.
    fn lockPcb(self: *Self) ?*lwip.LockedPcb {
        _ = lwip.acquire();
        if (self.pcb) |pcb| {
            return @ptrCast(pcb);
        }
        lwip.release();
        return null;
    }

    pub fn new(af: wasi.AddressFamily, allocator: Allocator) Allocator.Error!Self {
        const connection = try Connection.new(.unconnected, allocator);
        var ret = Self{
            .pcb = null,
            .connection = sync.SpinLock(Connection).new(connection),
        };

        ret.pcb = lwip.acquire().lwip_new_tcp_pcb(wasiToLwipAddressType(af));
        lwip.release();

        return ret;
    }

    pub fn newFromPcb(pcb: *lwip.Pcb, allocator: Allocator) Allocator.Error!Self {
        const connection = try Connection.new(.connected, allocator);
        const ret = Self{
            .pcb = pcb,
            .connection = sync.SpinLock(Connection).new(connection),
        };

        return ret;
    }

    pub fn bind(self: *Self, ip_addr: *anyopaque, port: i32) Error!void {
        const pcb = self.lockPcb() orelse return Error.Failed;
        defer pcb.unlock();

        if (pcb.lwip_tcp_bind(ip_addr, port) != 0) {
            return Error.Failed;
        }
    }

    pub fn listen(self: *Self, backlog: u8) Error!void {
        const pcb = self.lockPcb() orelse return Error.Failed;
        defer pcb.unlock();

        // lwIP frees the old pcb and returns a new one.
        const new_pcb = pcb.tcp_listen_with_backlog(backlog) orelse return Error.Failed;
        self.pcb = @ptrCast(new_pcb);
        new_pcb.lwip_accept();

        self.setStatus(.listening);
    }

    pub fn accept(self: *Self) Error!i32 {
        while (true) {
            {
                const connection = self.connection.acquire();
                defer self.connection.release();

                if (connection.status != .listening) {
                    return Error.Failed;
                }

                if (connection.buffer.availableToRead() > 0) {
                    var new_fd: i32 = undefined;
                    if (connection.buffer.read(std.mem.asBytes(&new_fd)) != @sizeOf(i32)) {
                        @panic("accept: new file descriptor not found");
                    }
                    return new_fd;
                }
            }

            if (self.isNonBlocking()) {
                return Error.Again;
            }
            idle.waitUntil(isReadable, .{self}, null);
        }
    }

    pub fn read(self: *Self, buffer: []u8) Stream.Error!usize {
        if (buffer.len == 0) {
            return 0;
        }

        while (true) {
            {
                const connection = self.connection.acquire();
                defer self.connection.release();

                // if not connected, simply return read buffer even if it is empty
                const size = connection.buffer.read(buffer);
                if (size > 0 or connection.status != .connected) {
                    return size;
                }
            }

            if (self.isNonBlocking()) {
                return Stream.Error.Again;
            }
            idle.waitUntil(isReadable, .{self}, null);
        }
    }

    pub fn send(self: *Self, buffer: []u8) Error!usize {
        const pcb = self.lockPcb() orelse return Error.Failed;
        defer pcb.unlock();

        const len = @min(buffer.len, pcb.lwip_tcp_sndbuf());

        if (len == 0) {
            net.flushPendingTx();
            return Error.Again;
        }

        const err = pcb.lwip_send(buffer.ptr, len);
        if (err < 0) {
            log.warn.printf("lwip_send failed: {d}\n", .{err});
            return Error.Failed;
        }
        net.flushPendingTx();

        return len;
    }

    pub fn connect(self: *Self, ip_addr: *anyopaque, port: i32) Error!void {
        {
            const pcb = self.lockPcb() orelse return Error.Failed;
            defer pcb.unlock();
            if (pcb.lwip_connect(ip_addr, port) != 0) {
                return Error.Failed;
            }
        }
        idle.waitUntil(isConnectDone, .{self}, null);

        if (self.getStatus() == .failed) {
            return Error.Failed;
        }
    }

    pub fn shutdown(self: *Self, read_close: bool, write_close: bool) Error!void {
        const read_flag: i32 = if (read_close) 1 else 0;
        const write_flag: i32 = if (write_close) 1 else 0;

        // ensure releasing pcb and unsetting fd are done atomically
        const pcb = self.lockPcb() orelse return;
        defer pcb.unlock();

        if (pcb.tcp_shutdown(read_flag, write_flag) != 0) {
            return Error.Failed;
        }

        const connection = self.connection.acquire();
        defer self.connection.release();

        if (read_close) {
            connection.is_read_shutdown = true;
        }
        if (write_close) {
            connection.is_write_shutdown = true;
        }

        if (connection.is_read_shutdown and connection.is_write_shutdown) {
            pcb.lwip_unset_fd();
            self.pcb = null;
        }
    }

    pub fn close(self: *Self) Error!void {
        if (self.lockPcb()) |pcb| {
            // ensure releasing pcb and unsetting fd are done atomically
            defer pcb.unlock();

            if (pcb.lwip_tcp_close() != 0) {
                return Error.Failed;
            }

            pcb.lwip_unset_fd();
            self.pcb = null;
        }

        self.connection.acquire().buffer.deinit(heap.runtime_allocator);
        self.connection.release();
        heap.runtime_allocator.destroy(@as(*Connection, @ptrCast(@alignCast(self.connection.ptr))));
    }

    pub fn getRemoteAddr(self: *Self) Error!IpAddr {
        const pcb = self.lockPcb() orelse return Error.Failed;
        defer pcb.unlock();
        return pcb.lwip_get_remote_ip().*;
    }

    pub fn getLocalAddr(self: *Self) Error!IpAddr {
        const pcb = self.lockPcb() orelse return Error.Failed;
        defer pcb.unlock();
        return pcb.lwip_get_local_ip().*;
    }

    pub fn getRemotePort(self: *Self) Error!u16 {
        const pcb = self.lockPcb() orelse return Error.Failed;
        defer pcb.unlock();
        return pcb.lwip_get_remote_port();
    }

    pub fn getLocalPort(self: *Self) Error!u16 {
        const pcb = self.lockPcb() orelse return Error.Failed;
        defer pcb.unlock();
        return pcb.lwip_get_local_port();
    }

    pub fn setFd(self: *Self, fd: i32) void {
        self.fd = fd;
        const pcb = self.lockPcb() orelse return;
        defer pcb.unlock();
        pcb.lwip_set_fd(&self.fd);
    }

    pub fn bytesCanRead(self: *Self) ?usize {
        const connection = self.connection.acquire();
        defer self.connection.release();
        const nbytes = connection.buffer.availableToRead();

        return switch (connection.status) {
            // the number of connections available
            .listening => if (nbytes == 0) null else nbytes / @sizeOf(i32),
            .connected => if (nbytes == 0) null else nbytes,
            .unconnected, .closed, .failed => nbytes,
        };
    }

    pub fn bytesCanWrite(self: *Self) ?usize {
        const connection = self.connection.acquire();
        defer self.connection.release();

        if (connection.status != .listening and connection.status != .connected) {
            return 0;
        }

        const nbytes = connection.buffer.availableToWrite();
        if (nbytes == 0) {
            return null;
        }

        return nbytes;
    }

    fn isReadable(self: *Self) bool {
        return self.bytesCanRead() != null;
    }

    fn isConnectDone(self: *Self) bool {
        return self.getStatus() != .unconnected;
    }

    fn getStatus(self: *Self) Status {
        defer self.connection.release();
        return self.connection.acquire().status;
    }

    fn setStatus(self: *Self, status: Status) void {
        self.connection.acquire().status = status;
        self.connection.release();
    }

    fn isNonBlocking(self: *Self) bool {
        return self.flags & types.FdFlag.NonBlock.toInt() != 0;
    }
};

// Handle received packets, expired lwIP timers and pending transmissions.
// Called from the virtio-net IRQ handler as well as from the wait loops,
// so that the network makes progress while the application is computing.
pub fn processPending() void {
    if (!param.params.isNetworkEnabled()) return;
    sync.pushcli();
    defer sync.popcli();
    net.drainRx();
    lwip.acquire().sys_check_timeouts();
    lwip.release();
    net.flushPendingTx();
}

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

fn isDnsDone() bool {
    var ip: [4]u8 = undefined;
    defer lwip.release();
    return lwip.acquire().lwip_dns_resolve_result(&ip) != 1;
}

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
    lwip.release();
    idle.waitUntil(isDnsDone, .{}, null);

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
    virito_net.virtio_net.?.transmit(data);
}

export fn socketPush(fd: i32, ptr: [*]u8, len: usize) i32 {
    const s = stream.fd_table.get(fd) orelse @panic("socketPush: invalid fd");
    var socket = switch (s.*) {
        stream.Stream.socket => &s.socket,
        else => @panic("socketPush: invalid fd"),
    };

    const buffer = ptr[0..len];
    const connection = socket.connection.acquire();
    defer socket.connection.release();
    connection.buffer.write(buffer) catch return -1;
    return 0;
}

export fn notifyAccepted(pcb: *lwip.Pcb) callconv(.c) ?*i32 {
    // create new socket
    const new_socket = Socket.newFromPcb(pcb, heap.runtime_allocator) catch return null;
    const new_fd = stream.fd_table.set(Stream{ .socket = new_socket }) catch return null;
    var set_stream = stream.fd_table.get(new_fd) orelse @panic("notifyConnected: new_socket is not set");
    const set_socket = &set_stream.socket;

    return &set_socket.*.fd;
}

export fn notifyConnected(fd: i32) callconv(.c) void {
    const s = stream.fd_table.get(fd) orelse @panic("notifyConnected: invalid fd");
    var socket = switch (s.*) {
        stream.Stream.socket => &s.socket,
        else => @panic("notifyConnected: invalid fd"),
    };
    socket.setStatus(.connected);
}

export fn notifyClosed(fd: i32) callconv(.c) void {
    // if the socket is already closed, just return
    const s = stream.fd_table.get(fd) orelse return;
    var socket = switch (s.*) {
        stream.Stream.socket => &s.socket,
        else => @panic("notifyClosed: invalid fd"),
    };
    socket.setStatus(.closed);
}

export fn notifyError(fd: i32, err: i32) callconv(.c) void {
    _ = err;

    // if the socket is already closed, just return
    const s = stream.fd_table.get(fd) orelse return;
    var socket = switch (s.*) {
        stream.Stream.socket => &s.socket,
        else => @panic("notifyError: invalid fd"),
    };

    socket.setStatus(.failed);
    // lwIP frees the pcb when it reports an error.
    socket.pcb = null;
}
