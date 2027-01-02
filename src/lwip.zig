const net = @import("drivers/virtio/net.zig");
const sync = @import("sync.zig");
const IpAddr = @import("tcpip.zig").IpAddr;

const empty = struct {};
pub var lock = sync.SpinLock(empty).new(@constCast(&empty{}));

const vtable = VTable{};

pub fn acquire() *const VTable {
    _ = lock.acquire();
    return &vtable;
}

pub fn release() void {
    lock.release();
}

// Use Socket.lockPcb() to operate on the pcb.
pub const Pcb = opaque {};

pub const LockedPcb = opaque {
    pub extern fn lwip_set_fd(self: *LockedPcb, fd_ptr: *i32) void;
    pub extern fn lwip_tcp_bind(self: *LockedPcb, ipaddr: *anyopaque, port: i32) i8;
    pub extern fn tcp_listen_with_backlog(self: *LockedPcb, backlog: u8) ?*LockedPcb;
    pub extern fn lwip_accept(self: *LockedPcb) void;
    pub extern fn lwip_tcp_sndbuf(self: *LockedPcb) u16;
    pub extern fn lwip_send(self: *LockedPcb, buf: *anyopaque, len: u16) i8;
    pub extern fn lwip_connect(self: *LockedPcb, ipaddr: *anyopaque, port: i32) i8;
    pub extern fn tcp_shutdown(self: *LockedPcb, shut_rx: i32, shut_tx: i32) i8;
    pub extern fn lwip_tcp_close(self: *LockedPcb) i8;
    pub extern fn lwip_unset_fd(self: *LockedPcb) void;
    pub extern fn lwip_get_local_ip(self: *LockedPcb) *IpAddr;
    pub extern fn lwip_get_remote_ip(self: *LockedPcb) *IpAddr;
    pub extern fn lwip_get_local_port(self: *LockedPcb) u16;
    pub extern fn lwip_get_remote_port(self: *LockedPcb) u16;

    // Notify the device of the packets the pcb operations have queued, such as a FIN.
    pub fn unlock(_: *LockedPcb) void {
        net.flushPendingTx();
        release();
    }
};

const VTable = struct {
    lwip_new_tcp_pcb: *const fn (ip_type: u8) callconv(.c) ?*Pcb = lwip_new_tcp_pcb,
    sys_check_timeouts: *const fn () callconv(.c) void = sys_check_timeouts,
    sys_timeouts_sleeptime: *const fn () callconv(.c) u32 = sys_timeouts_sleeptime,
    lwip_dns_resolve_ipv4: *const fn (hostname: [*:0]const u8, ip_out: *[4]u8) callconv(.c) i32 = lwip_dns_resolve_ipv4,
    lwip_dns_resolve_result: *const fn (ip_out: *[4]u8) callconv(.c) i32 = lwip_dns_resolve_result,
};

extern fn lwip_new_tcp_pcb(ip_type: u8) ?*Pcb;
extern fn sys_check_timeouts() void;
extern fn sys_timeouts_sleeptime() u32;
extern fn lwip_dns_resolve_ipv4(hostname: [*:0]const u8, ip_out: *[4]u8) i32;
extern fn lwip_dns_resolve_result(ip_out: *[4]u8) i32;
