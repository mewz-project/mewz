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

const VTable = struct {
    lwip_new_tcp_pcb: *const fn (ip_type: u8) callconv(.c) usize = lwip_new_tcp_pcb,
    lwip_set_fd: *const fn (pcb: *anyopaque, fd_ptr: *i32) callconv(.c) void = lwip_set_fd,
    lwip_tcp_bind: *const fn (pcb: *anyopaque, ipaddr: *anyopaque, port: i32) callconv(.c) i8 = lwip_tcp_bind,
    tcp_listen_with_backlog: *const fn (pcb: *anyopaque, backblog: u8) callconv(.c) ?*anyopaque = tcp_listen_with_backlog,
    lwip_accept: *const fn (pcb: *anyopaque) callconv(.c) void = lwip_accept,
    lwip_tcp_sndbuf: *const fn (pcb: *anyopaque) callconv(.c) u16 = lwip_tcp_sndbuf,
    lwip_send: *const fn (pcb: *anyopaque, buf: *anyopaque, len: u16) callconv(.c) i8 = lwip_send,
    lwip_connect: *const fn (pcb: *anyopaque, ipaddr: *anyopaque, port: i32) callconv(.c) i8 = lwip_connect,
    tcp_shutdown: *const fn (pcb: *anyopaque, shut_rx: i32, shut_tx: i32) callconv(.c) i8 = tcp_shutdown,
    lwip_tcp_close: *const fn (pcb: *anyopaque) callconv(.c) i8 = lwip_tcp_close,
    lwip_unset_fd: *const fn (pcb: *anyopaque) callconv(.c) void = lwip_unset_fd,
    lwip_get_local_ip: *const fn (pcb: *anyopaque) callconv(.c) *IpAddr = lwip_get_local_ip,
    lwip_get_remote_ip: *const fn (pcb: *anyopaque) callconv(.c) *IpAddr = lwip_get_remote_ip,
    lwip_get_local_port: *const fn (pcb: *anyopaque) callconv(.c) u16 = lwip_get_local_port,
    lwip_get_remote_port: *const fn (pcb: *anyopaque) callconv(.c) u16 = lwip_get_remote_port,
    sys_check_timeouts: *const fn () callconv(.c) void = sys_check_timeouts,
    sys_timeouts_sleeptime: *const fn () callconv(.c) u32 = sys_timeouts_sleeptime,
    lwip_tcp_output_pcb: *const fn (pcb: *anyopaque) callconv(.c) void = lwip_tcp_output_pcb,
    lwip_dns_resolve_ipv4: *const fn (hostname: [*:0]const u8, ip_out: *[4]u8) callconv(.c) i32 = lwip_dns_resolve_ipv4,
    lwip_dns_resolve_result: *const fn (ip_out: *[4]u8) callconv(.c) i32 = lwip_dns_resolve_result,
};

extern fn lwip_new_tcp_pcb(ip_type: u8) usize;
extern fn lwip_set_fd(pcb: *anyopaque, fd_ptr: *i32) void;
extern fn lwip_tcp_bind(pcb: *anyopaque, ipaddr: *anyopaque, port: i32) i8;
extern fn tcp_listen_with_backlog(pcb: *anyopaque, backblog: u8) ?*anyopaque;
extern fn lwip_accept(pcb: *anyopaque) void;
extern fn lwip_tcp_sndbuf(pcb: *anyopaque) u16;
extern fn lwip_send(pcb: *anyopaque, buf: *anyopaque, len: u16) i8;
extern fn lwip_connect(pcb: *anyopaque, ipaddr: *anyopaque, port: i32) i8;
extern fn tcp_shutdown(pcb: *anyopaque, shut_rx: i32, shut_tx: i32) i8;
extern fn lwip_tcp_close(pcb: *anyopaque) i8;
extern fn lwip_unset_fd(pcb: *anyopaque) void;
extern fn lwip_get_local_ip(pcb: *anyopaque) *IpAddr;
extern fn lwip_get_remote_ip(pcb: *anyopaque) *IpAddr;
extern fn lwip_get_local_port(pcb: *anyopaque) u16;
extern fn lwip_get_remote_port(pcb: *anyopaque) u16;
extern fn sys_check_timeouts() void;
extern fn sys_timeouts_sleeptime() u32;
extern fn lwip_tcp_output_pcb(pcb: *anyopaque) void;
extern fn lwip_dns_resolve_ipv4(hostname: [*:0]const u8, ip_out: *[4]u8) i32;
extern fn lwip_dns_resolve_result(ip_out: *[4]u8) i32;
