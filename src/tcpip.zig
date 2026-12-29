const std = @import("std");
const Allocator = std.mem.Allocator;

const heap = @import("heap.zig");
const log = @import("log.zig");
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
    // null after lwIP has freed the pcb or taken over closing it. Use lockPcb() to access it.
    pcb: ?*anyopaque,
    state: sync.SpinLock(State),
    fd: i32 = -1,
    flags: u16 = 0,
    is_read_shutdown: bool = false,
    is_write_shutdown: bool = false,

    const Self = @This();

    pub const Error = error{ Failed, Again };

    const BUFFER_SIZE: usize = 16384;

    const Connection = enum {
        unconnected,
        listening,
        connected,
        closed, // The peer has closed the connection.
        failed,
    };

    // What the lwIP callbacks change in an interrupt.
    // A listening socket has the file descriptors of the new connections in the buffer.
    const State = struct {
        buffer: util.RingBuffer,
        connection: Connection,

        fn new(connection: Connection, allocator: Allocator) Allocator.Error!*State {
            const state = try heap.runtime_allocator.create(State);
            state.* = .{
                .buffer = try util.RingBuffer.new(BUFFER_SIZE, allocator),
                .connection = connection,
            };
            return state;
        }
    };

    const Readable = struct {
        socket: *Self,

        pub fn isReady(self: *const Readable) bool {
            return self.socket.bytesCanRead() != null;
        }
    };

    const ConnectDone = struct {
        socket: *Self,

        pub fn isReady(self: *const ConnectDone) bool {
            return self.socket.getConnection() != .unconnected;
        }
    };

    const LockedPcb = struct {
        lwip: *const lwip.VTable,
        ptr: *anyopaque,

        fn release(_: LockedPcb) void {
            lwip.release();
        }
    };

    // Take the lwIP lock and return the pcb, or null without the lock if there is no pcb.
    // lwIP can free the pcb in an interrupt, so do not use it after release().
    fn lockPcb(self: *Self) ?LockedPcb {
        const locked_lwip = lwip.acquire();
        const pcb = self.pcb orelse {
            lwip.release();
            return null;
        };
        return .{ .lwip = locked_lwip, .ptr = pcb };
    }

    pub fn new(af: wasi.AddressFamily, allocator: Allocator) Allocator.Error!Self {
        const state = try State.new(.unconnected, allocator);
        var ret = Self{
            .pcb = null,
            .state = sync.SpinLock(State).new(state),
        };

        ret.pcb = lwip.acquire().lwip_new_tcp_pcb(wasiToLwipAddressType(af));
        lwip.release();

        return ret;
    }

    pub fn newFromPcb(pcb: *anyopaque, allocator: Allocator) Allocator.Error!Self {
        const state = try State.new(.connected, allocator);
        const ret = Self{
            .pcb = pcb,
            .state = sync.SpinLock(State).new(state),
        };

        return ret;
    }

    pub fn bind(self: *Self, ip_addr: *anyopaque, port: i32) Error!void {
        const pcb = self.lockPcb() orelse return Error.Failed;
        defer pcb.release();

        if (pcb.lwip.lwip_tcp_bind(pcb.ptr, ip_addr, port) != 0) {
            return Error.Failed;
        }
    }

    pub fn listen(self: *Self, backlog: u8) Error!void {
        const pcb = self.lockPcb() orelse return Error.Failed;
        defer pcb.release();

        // lwIP frees the old pcb and returns a new one.
        const new_pcb = pcb.lwip.tcp_listen_with_backlog(pcb.ptr, backlog) orelse return Error.Failed;
        self.pcb = new_pcb;
        pcb.lwip.lwip_accept(new_pcb);

        self.setConnection(.listening);
    }

    pub fn accept(self: *Self) Error!i32 {
        while (true) {
            {
                const state = self.state.acquire();
                defer self.state.release();

                if (state.connection != .listening) {
                    return Error.Failed;
                }

                if (state.buffer.availableToRead() > 0) {
                    var new_fd: i32 = undefined;
                    if (state.buffer.read(std.mem.asBytes(&new_fd)) != @sizeOf(i32)) {
                        @panic("accept: new file descriptor not found");
                    }
                    return new_fd;
                }
            }

            if (self.isNonBlocking()) {
                return Error.Again;
            }
            sync.waitUntil(&Readable{ .socket = self });
        }
    }

    pub fn read(self: *Self, buffer: []u8) Stream.Error!usize {
        if (buffer.len == 0) {
            return 0;
        }

        while (true) {
            {
                const state = self.state.acquire();
                defer self.state.release();

                // if not connected, simply return read buffer even if it is empty
                const size = state.buffer.read(buffer);
                if (size > 0 or state.connection != .connected) {
                    return size;
                }
            }

            if (self.isNonBlocking()) {
                return Stream.Error.Again;
            }
            sync.waitUntil(&Readable{ .socket = self });
        }
    }

    pub fn send(self: *Self, buffer: []u8) Error!usize {
        const pcb = self.lockPcb() orelse return Error.Failed;
        defer pcb.release();

        const len = @min(buffer.len, pcb.lwip.lwip_tcp_sndbuf(pcb.ptr));

        if (len == 0) {
            net.flush();
            return Error.Again;
        }

        const err = pcb.lwip.lwip_send(pcb.ptr, buffer.ptr, len);
        if (err < 0) {
            log.warn.printf("lwip_send failed: {d}\n", .{err});
            return Error.Failed;
        }

        return len;
    }

    pub fn connect(self: *Self, ip_addr: *anyopaque, port: i32) Error!void {
        {
            const pcb = self.lockPcb() orelse return Error.Failed;
            defer pcb.release();
            if (pcb.lwip.lwip_connect(pcb.ptr, ip_addr, port) != 0) {
                return Error.Failed;
            }
        }
        sync.waitUntil(&ConnectDone{ .socket = self });

        if (self.getConnection() == .failed) {
            return Error.Failed;
        }
    }

    pub fn shutdown(self: *Self, read_close: bool, write_close: bool) Error!void {
        const read_flag: i32 = if (read_close) 1 else 0;
        const write_flag: i32 = if (write_close) 1 else 0;

        // ensure releasing pcb and unsetting fd are done atomically
        const pcb = self.lockPcb() orelse return;
        defer pcb.release();

        if (pcb.lwip.tcp_shutdown(pcb.ptr, read_flag, write_flag) != 0) {
            return Error.Failed;
        }

        if (read_close) {
            self.is_read_shutdown = true;
        }
        if (write_close) {
            self.is_write_shutdown = true;
        }

        if (self.is_read_shutdown and self.is_write_shutdown) {
            pcb.lwip.lwip_unset_fd(pcb.ptr);
            self.pcb = null;
        }
    }

    pub fn close(self: *Self) Error!void {
        if (self.lockPcb()) |pcb| {
            // ensure releasing pcb and unsetting fd are done atomically
            defer pcb.release();

            if (pcb.lwip.lwip_tcp_close(pcb.ptr) != 0) {
                return Error.Failed;
            }

            pcb.lwip.lwip_unset_fd(pcb.ptr);
            self.pcb = null;
        }

        self.state.acquire().buffer.deinit(heap.runtime_allocator);
        self.state.release();
        heap.runtime_allocator.destroy(@as(*State, @ptrCast(@alignCast(self.state.ptr))));
    }

    pub fn getRemoteAddr(self: *Self) Error!IpAddr {
        const pcb = self.lockPcb() orelse return Error.Failed;
        defer pcb.release();
        return pcb.lwip.lwip_get_remote_ip(pcb.ptr).*;
    }

    pub fn getLocalAddr(self: *Self) Error!IpAddr {
        const pcb = self.lockPcb() orelse return Error.Failed;
        defer pcb.release();
        return pcb.lwip.lwip_get_local_ip(pcb.ptr).*;
    }

    pub fn getRemotePort(self: *Self) Error!u16 {
        const pcb = self.lockPcb() orelse return Error.Failed;
        defer pcb.release();
        return pcb.lwip.lwip_get_remote_port(pcb.ptr);
    }

    pub fn getLocalPort(self: *Self) Error!u16 {
        const pcb = self.lockPcb() orelse return Error.Failed;
        defer pcb.release();
        return pcb.lwip.lwip_get_local_port(pcb.ptr);
    }

    pub fn setFd(self: *Self, fd: i32) void {
        self.fd = fd;
        const pcb = self.lockPcb() orelse return;
        defer pcb.release();
        pcb.lwip.lwip_set_fd(pcb.ptr, &self.fd);
    }

    pub fn bytesCanRead(self: *Self) ?usize {
        const state = self.state.acquire();
        defer self.state.release();
        const nbytes = state.buffer.availableToRead();

        return switch (state.connection) {
            // the number of connections available
            .listening => if (nbytes == 0) null else nbytes / @sizeOf(i32),
            .connected => if (nbytes == 0) null else nbytes,
            .unconnected, .closed, .failed => nbytes,
        };
    }

    pub fn bytesCanWrite(self: *Self) ?usize {
        const state = self.state.acquire();
        defer self.state.release();

        if (state.connection != .listening and state.connection != .connected) {
            return 0;
        }

        const nbytes = state.buffer.availableToWrite();
        if (nbytes == 0) {
            return null;
        }

        return nbytes;
    }

    fn getConnection(self: *Self) Connection {
        defer self.state.release();
        return self.state.acquire().connection;
    }

    fn setConnection(self: *Self, connection: Connection) void {
        self.state.acquire().connection = connection;
        self.state.release();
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

const DnsDone = struct {
    pub fn isReady(_: *const DnsDone) bool {
        var ip: [4]u8 = undefined;
        defer lwip.release();
        return lwip.acquire().lwip_dns_resolve_result(&ip) != 1;
    }
};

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
    sync.waitUntil(&DnsDone{});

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
    const state = socket.state.acquire();
    defer socket.state.release();
    state.buffer.write(buffer) catch return -1;
    return 0;
}

export fn notifyAccepted(pcb: *anyopaque) callconv(.c) ?*i32 {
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
    socket.setConnection(.connected);
}

export fn notifyClosed(fd: i32) callconv(.c) void {
    // if the socket is already closed, just return
    const s = stream.fd_table.get(fd) orelse return;
    var socket = switch (s.*) {
        stream.Stream.socket => &s.socket,
        else => @panic("notifyClosed: invalid fd"),
    };
    socket.setConnection(.closed);
}

export fn notifyError(fd: i32, err: i32) callconv(.c) void {
    _ = err;

    // if the socket is already closed, just return
    const s = stream.fd_table.get(fd) orelse return;
    var socket = switch (s.*) {
        stream.Stream.socket => &s.socket,
        else => @panic("notifyError: invalid fd"),
    };

    socket.setConnection(.failed);
    // lwIP frees the pcb when it reports an error.
    socket.pcb = null;
}
