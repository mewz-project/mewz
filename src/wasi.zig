const std = @import("std");
const Allocator = std.mem.Allocator;

const heap = @import("heap.zig");
const http_client = @import("http_client.zig");
const log = @import("log.zig");
const mem = @import("mem.zig");
const poll = @import("poll.zig");
const rand = @import("rand.zig");
const stream = @import("stream.zig");
const tcpip = @import("tcpip.zig");
const nameresolve = @import("nameresolve.zig");
const timer = @import("timer.zig");
const types = @import("wasi/types.zig");
const guest = @import("wasi/guest.zig");
const args = @import("args.zig");
const vfs = @import("vfs.zig");
const x64 = @import("x64.zig");
const param = @import("param.zig");
const lapic = @import("lapic.zig");
const net = @import("drivers/virtio/net.zig");
const sync = @import("sync.zig");

const Stream = stream.Stream;
const WasiError = types.WasiError;
const ShutdownFlag = types.ShutdownFlag;
const IoVec = types.IoVec;
const FdStat = types.FdStat;
const Prestat = types.Prestat;
const FileType = types.FileType;
const FdFlag = types.FdFlag;
pub const AddressFamily = types.AddressFamily;
const SocketType = types.SocketType;
const WasiAddrinfo = types.WasiAddrinfo;
const WasiSockaddr = types.WasiSockaddr;
const AiFlags = types.AiFlags;
const WasiAddressFamily = types.WasiAddressFamily;
const WasiSocketType = types.WasiSocketType;
const AiProtocol = types.AiProtocol;

const linear_memory_offset: usize = guest.memory_base;

const WASI_OFLAG_CREAT: i32 = 0x1;
const WASI_OFLAG_TRUNC: i32 = 0x8;

const WASI_RIGHT_FD_READ: u64 = 1 << 1;
const WASI_RIGHT_FD_WRITE: u64 = 1 << 6;

var linear_memory_top: usize = linear_memory_offset;
var linear_memory_block_num: usize = 0;

pub export fn memory_grow(num: usize) callconv(.c) usize {
    log.debug.printf("WASI memory_grow: {d}\n", .{num});
    const old_num = linear_memory_block_num;
    for (0..num) |_| {
        _ = mem.allocAndMapBlock(linear_memory_top);
        linear_memory_top += mem.BLOCK_SIZE;
    }
    linear_memory_block_num += num;

    return old_num;
}

pub export fn memory_base() callconv(.c) usize {
    log.debug.printf("WASI memory_base\n", .{});
    return linear_memory_offset;
}

pub export fn clock_time_get(clock_id: i32, precision: i64, time_addr: u32) WasiError {
    log.debug.printf("WASI clock_time_get: {d} {d} {d}\n", .{ clock_id, precision, time_addr });
    const time_ptr = guest.ptrFromGuest(u64, time_addr);
    time_ptr.* = switch (clock_id) {
        0 => timer.getRealtimeNanoSeconds(), // CLOCKID_REALTIME
        1 => timer.getMonotonicNanoSeconds(), // CLOCKID_MONOTONIC
        else => return WasiError.INVAL,
    };
    return WasiError.SUCCESS;
}

// env_addrs: a pointer to an array of pointers to each environment variable, formed like KEY=VALUE\0
// env_buf_addr: a pointer to a buffer that will be filled with the environment variables, formed like KEY=VALUE\0KEY=VALUE\0
pub export fn environ_get(env_addrs: i32, env_buf_addr: i32) WasiError {
    log.debug.printf("WASI environ_get: {d} {d}\n", .{ env_addrs, env_buf_addr });
    return WasiError.SUCCESS;
}

// argv_addrs: a pointer to an array of pointers to each argument string, each null-terminated
// argv_buf_addr: a pointer to a buffer that will be filled with the argument strings
pub export fn args_get(argv_addrs: u32, argv_buf_addr: u32) WasiError {
    log.debug.printf("WASI args_get: {d} {d}\n", .{ argv_addrs, argv_buf_addr });

    const argv = args.getArgv();
    const argv_addrs_ptr = guest.i32ArrayAt(argv_addrs);
    var buf_ptr = guest.bytesAt(argv_buf_addr);

    var offset: u32 = 0;
    for (argv, 0..) |arg, i| {
        argv_addrs_ptr[i] = @bitCast(argv_buf_addr + offset);
        @memcpy(buf_ptr[offset..][0..arg.len], arg);
        buf_ptr[offset + arg.len] = 0;
        offset +%= @as(u32, @intCast(arg.len)) + 1;
    }

    return WasiError.SUCCESS;
}

// env_count_addr: a pointer to an integer that will be filled with the number of environment variables
// env_buf_size_addr: a pointer to an integer that will be filled with the size of the buffer needed to hold all environment variables
pub export fn environ_sizes_get(env_count_addr: i32, env_buf_size_addr: i32) WasiError {
    log.debug.printf("WASI environ_sizes_get: {d} {d}\n", .{ env_count_addr, env_buf_size_addr });
    const env_count_ptr = @as(*i32, @ptrFromInt(@as(usize, @intCast(env_count_addr)) + linear_memory_offset));
    const env_buf_size_ptr = @as(*i32, @ptrFromInt(@as(usize, @intCast(env_buf_size_addr)) + linear_memory_offset));

    env_count_ptr.* = 0;
    env_buf_size_ptr.* = 0;

    return WasiError.SUCCESS;
}

// argc_addr: a pointer to an integer that will be filled with the number of arguments
// argv_buf_size_addr: a pointer to an integer that will be filled with the total buffer size needed
pub export fn args_sizes_get(argc_addr: u32, argv_buf_size_addr: u32) WasiError {
    log.debug.printf("WASI args_sizes_get: {d} {d}\n", .{ argc_addr, argv_buf_size_addr });
    const argc_ptr = guest.ptrFromGuest(i32, argc_addr);
    const argv_buf_size_ptr = guest.ptrFromGuest(i32, argv_buf_size_addr);

    argc_ptr.* = @intCast(args.getArgc());
    argv_buf_size_ptr.* = @intCast(args.argvBufSize());

    return WasiError.SUCCESS;
}

pub export fn fd_write(fd: i32, buf_iovec_addr: i32, vec_len: i32, size_addr: i32) callconv(.c) WasiError {
    log.debug.printf("WASI fd_write: {d} {d} {d} {d}\n", .{ fd, buf_iovec_addr, vec_len, size_addr });

    @setRuntimeSafety(false);

    const s = stream.fd_table.get(fd) orelse return WasiError.BADF;

    var iovec_ptr = @as([*]IoVec, @ptrFromInt(@as(usize, @intCast(buf_iovec_addr)) + linear_memory_offset));
    const iovecs = iovec_ptr[0..@as(usize, @intCast(vec_len))];

    if (iovecs.len == 1) {
        // fast path: avoid memory allocation and copy
        const addr = @as(usize, @intCast(iovecs[0].buf)) + linear_memory_offset;
        const len = @as(usize, @intCast(iovecs[0].buf_len));
        const buf = @as([*]u8, @ptrFromInt(addr))[0..len];
        const nwritten = s.write(buf) catch |err| return mapStreamError(err);
        const size_ptr = @as(*i32, @ptrFromInt(@as(usize, @intCast(size_addr)) + linear_memory_offset));
        size_ptr.* = @as(i32, @intCast(nwritten));
        return WasiError.SUCCESS;
    }

    const buf = ioVecsToSlice(iovecs, heap.runtime_allocator) catch return WasiError.NOMEM;
    defer heap.runtime_allocator.free(buf);

    const len = s.write(buf) catch |err| return mapStreamError(err);

    const size_ptr = @as(*i32, @ptrFromInt(@as(usize, @intCast(size_addr)) + linear_memory_offset));
    size_ptr.* = @as(i32, @intCast(len));

    return WasiError.SUCCESS;
}

pub export fn fd_pwrite(fd: i32, buf_iovec_addr: i32, vec_len: i32, offset: i64, size_addr: i32) callconv(.c) WasiError {
    log.debug.printf("WASI fd_pwrite: {d} {d} {d} {d} {d}\n", .{ fd, buf_iovec_addr, vec_len, offset, size_addr });

    @setRuntimeSafety(false);

    if (offset < 0) return WasiError.INVAL;

    const s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    const opened_file = switch (s.*) {
        Stream.opened_file => |*f| f,
        Stream.dir => return WasiError.ISDIR,
        else => return WasiError.SPIPE,
    };

    var iovec_ptr = @as([*]IoVec, @ptrFromInt(@as(usize, @intCast(buf_iovec_addr)) + linear_memory_offset));
    const iovecs = iovec_ptr[0..@as(usize, @intCast(vec_len))];

    const write_offset = @as(u64, @intCast(offset));

    const nwritten = if (iovecs.len == 1) blk: {
        const addr = @as(usize, @intCast(iovecs[0].buf)) + linear_memory_offset;
        const len = @as(usize, @intCast(iovecs[0].buf_len));
        const buf = @as([*]u8, @ptrFromInt(addr))[0..len];
        break :blk opened_file.pwrite(buf, write_offset) catch |err| return mapStreamError(err);
    } else blk: {
        const buf = ioVecsToSlice(iovecs, heap.runtime_allocator) catch return WasiError.NOMEM;
        defer heap.runtime_allocator.free(buf);
        break :blk opened_file.pwrite(buf, write_offset) catch |err| return mapStreamError(err);
    };

    const size_ptr = @as(*i32, @ptrFromInt(@as(usize, @intCast(size_addr)) + linear_memory_offset));
    size_ptr.* = @as(i32, @intCast(nwritten));

    return WasiError.SUCCESS;
}

pub export fn fd_read(fd: i32, buf_iovec_addr: u32, vec_len: i32, size_addr: u32) callconv(.c) WasiError {
    log.debug.printf("WASI fd_read: fd={d} buf_iovec_addr=0x{x} vec_len={d} size_addr=0x{x}\n", .{ fd, buf_iovec_addr, vec_len, size_addr });

    @setRuntimeSafety(false);

    // get stream from fd
    const s = stream.fd_table.get(fd) orelse return WasiError.BADF;

    const iovecs = guest.ioVecsAt(buf_iovec_addr, @as(usize, @intCast(vec_len)));

    var buf: []u8 = undefined;
    if (iovecs.len == 1) {
        // fast path: avoid memory allocation and copy
        buf = guest.bytesAt(iovecs[0].buf)[0..@as(usize, @intCast(iovecs[0].buf_len))];
    } else {
        buf = heap.runtime_allocator.alloc(u8, totalSizeOfIoVecs(iovecs)) catch return WasiError.NOMEM;
    }

    const size_ptr = guest.ptrFromGuest(i32, size_addr);

    const nread = s.read(buf) catch |err| {
        switch (err) {
            tcpip.Socket.Error.Again => return WasiError.AGAIN,
            else => return WasiError.INVAL,
        }
    };

    if (iovecs.len > 1) {
        _ = copySliceToIoVecs(buf, iovecs);
        heap.runtime_allocator.free(buf);
    }

    size_ptr.* = @as(i32, @intCast(nread));

    return WasiError.SUCCESS;
}

pub export fn fd_close(fd: i32) callconv(.c) WasiError {
    log.debug.printf("WASI fd_close: {d}\n", .{fd});
    const s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    s.close() catch return WasiError.BADF;
    stream.fd_table.remove(fd);
    return WasiError.SUCCESS;
}

pub export fn fd_filestat_get(fd: i32, filestat_addr: i32) callconv(.c) WasiError {
    log.debug.printf("WASI fd_filestat_get: {d} {d}\n", .{ fd, filestat_addr });

    var filestat_ptr = @as(*types.FileStat, @ptrFromInt(@as(usize, @intCast(filestat_addr)) + linear_memory_offset));
    const s = stream.fd_table.get(fd) orelse return WasiError.BADF;

    filestat_ptr.dev = 0;
    filestat_ptr.ino = 0;
    filestat_ptr.file_type = FileType.fromStream(s);
    filestat_ptr.nlink = 0;
    filestat_ptr.size = @as(u64, @intCast(s.size()));
    filestat_ptr.atim = 0;
    filestat_ptr.mtim = 0;
    filestat_ptr.ctim = 0;

    return WasiError.SUCCESS;
}

pub export fn fd_fdstat_get(fd: i32, fdstat_addr: i32) callconv(.c) WasiError {
    log.debug.printf("WASI fd_fdstat_get: {d} {d}\n", .{ fd, fdstat_addr });

    var fdstat_ptr = @as(*FdStat, @ptrFromInt(@as(usize, @intCast(fdstat_addr)) + linear_memory_offset));
    const s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    fdstat_ptr.file_type = FileType.fromStream(s);
    fdstat_ptr.flags = s.flags();
    fdstat_ptr.rights_base = types.FULL_RIGHTS;
    fdstat_ptr.rights_inheriting = types.FULL_RIGHTS;

    return WasiError.SUCCESS;
}

pub export fn fd_fdstat_set_flags(fd: i32, flags: i32) callconv(.c) WasiError {
    log.debug.printf("WASI fd_fdstat_set_flags: {d} {d}\n", .{ fd, flags });

    var s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    s.setFlags(@as(u16, @bitCast(@as(i16, @truncate(flags)))));
    return WasiError.SUCCESS;
}

pub export fn fd_seek(fd: i32, offset: i64, whence: i32, new_offset_addr: i32) callconv(.c) WasiError {
    log.debug.printf("WASI fd_seek: {d} {d} {d} {d}\n", .{ fd, offset, whence, new_offset_addr });

    const s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    const opened_file = switch (s.*) {
        Stream.opened_file => |*f| f,
        else => return WasiError.SPIPE,
    };

    const new_pos = opened_file.seek(offset, whence) catch return WasiError.INVAL;
    const new_offset_ptr = @as(*u64, @ptrFromInt(@as(usize, @intCast(new_offset_addr)) + linear_memory_offset));
    new_offset_ptr.* = new_pos;

    return WasiError.SUCCESS;
}

pub export fn fd_tell(fd: i32, offset_addr: i32) callconv(.c) WasiError {
    log.debug.printf("WASI fd_tell: {d} {d}\n", .{ fd, offset_addr });

    const s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    const pos = switch (s.*) {
        Stream.opened_file => |*f| f.tell(),
        else => return WasiError.SPIPE,
    };

    const offset_ptr = @as(*u64, @ptrFromInt(@as(usize, @intCast(offset_addr)) + linear_memory_offset));
    offset_ptr.* = pos;

    return WasiError.SUCCESS;
}

pub export fn fd_prestat_get(fd: i32, prestat_addr: i32) callconv(.c) WasiError {
    log.debug.printf("WASI fd_prestat_get: {d} {d}\n", .{ fd, prestat_addr });
    var prestat_ptr = @as(*Prestat, @ptrFromInt(@as(usize, @intCast(prestat_addr)) + linear_memory_offset));

    // get stream from fd
    const s = stream.fd_table.get(fd) orelse return WasiError.BADF;

    // if fd is Directory, return prestat
    switch (s.*) {
        Stream.dir => {
            const dir = s.dir;
            prestat_ptr.tag = 0; // __WASI_PREOPENTYPE_DIR
            prestat_ptr.pr_name_len = @as(u32, @intCast(dir.name.len));
            return WasiError.SUCCESS;
        },
        else => return WasiError.BADF,
    }
}

pub export fn fd_prestat_dir_name(fd: i32, path_addr: i32, max_path_len: i32) WasiError {
    log.debug.printf("WASI fd_prestat_dir_name: {d} {d} {d}\n", .{ fd, path_addr, max_path_len });

    // get stream from fd
    const s = stream.fd_table.get(fd) orelse return WasiError.BADF;

    // if fd is Directory, return it's name
    switch (s.*) {
        Stream.dir => {
            const dir = s.dir;

            const path_name = dir.name;
            const len = @min(@as(usize, @intCast(max_path_len)), path_name.len);

            var path_ptr = @as([*]u8, @ptrFromInt(@as(usize, @intCast(path_addr)) + linear_memory_offset));

            @memcpy(path_ptr[0..len], path_name[0..len]);

            return WasiError.SUCCESS;
        },
        else => return WasiError.BADF,
    }
}

pub export fn path_open(fd: i32, dirflags: i32, path_addr: i32, path_length: i32, oflags: i32, rights_base: i64, rights_inferiting: i64, fdflags: i32, opened_fd_addr: i32) WasiError {
    log.debug.printf("WASI path_open: fd:{d}, dirflags:{d}, path_offset:{d}, path_length:{d}, oflags:{d}, rights_bas:{d}, rights_inferiting:{d}, fdflags:{d}, opened_fd_addr:{d}\n", .{ fd, dirflags, path_addr, path_length, oflags, rights_base, rights_inferiting, fdflags, opened_fd_addr });

    // get path name
    var path_ptr = @as([*]u8, @ptrFromInt(@as(usize, @intCast(path_addr)) + linear_memory_offset));
    const path_name = path_ptr[0..@as(usize, @intCast(path_length))];

    log.debug.printf("file path: {s}\n", .{path_name});

    // get stream from fd
    const s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    var dir = switch (s.*) {
        Stream.dir => |*d| d,
        else => return WasiError.BADF,
    };

    const rights_base_bits = @as(u64, @bitCast(rights_base));
    const fdflags_bits = @as(u16, @truncate(@as(u32, @bitCast(fdflags))));
    const append = (fdflags_bits & FdFlag.Append.toInt()) != 0;
    const truncate = (oflags & WASI_OFLAG_TRUNC) != 0;
    const create = (oflags & WASI_OFLAG_CREAT) != 0;

    const wants_write = (rights_base_bits & WASI_RIGHT_FD_WRITE) != 0 or append or truncate;
    const wants_read = (rights_base_bits & WASI_RIGHT_FD_READ) != 0 or !wants_write;

    if (wants_write and !vfs.isVirtioFsAvailable()) {
        return WasiError.ROFS;
    }
    if (create and !vfs.isVirtioFsAvailable()) {
        return WasiError.ROFS;
    }

    const open_options = vfs.OpenOptions{
        .read = wants_read,
        .write = wants_write,
        .append = append,
        .truncate = truncate,
        .create = create,
    };

    // open file through VFS
    const opened_file = dir.openFile(path_name, open_options) catch |err| return mapVfsOpenError(err);
    const new_fd = stream.fd_table.set(Stream{ .opened_file = opened_file }) catch return WasiError.NOMEM;

    // return opened fd
    const return_ptr = @as(*i32, @ptrFromInt(@as(usize, @intCast(opened_fd_addr)) + linear_memory_offset));
    return_ptr.* = new_fd;
    return WasiError.SUCCESS;
}

pub export fn random_get(addr: u32, l: i32) WasiError {
    log.debug.printf("WASI random_get: {d} {d}\n", .{ addr, l });

    const len = @as(usize, @intCast(l));
    const buf = guest.bytesAt(addr)[0..len];
    rand.X64Random.bytes(buf);

    return WasiError.SUCCESS;
}

pub export fn poll_oneoff(
    input_addr: u32,
    output_addr: u32,
    nsubscriptions: i32,
    nevents_addr: u32,
) callconv(.c) WasiError {
    log.debug.printf("WASI poll_oneoff: {d} {d} {d} {d}\n", .{ input_addr, output_addr, nsubscriptions, nevents_addr });

    const subscriptions = @as([*]types.Subscription, @ptrCast(@alignCast(guest.bytesAt(input_addr))))[0..@as(usize, @intCast(nsubscriptions))];
    const events = @as([*]types.Event, @ptrCast(@alignCast(guest.bytesAt(output_addr))))[0..@as(usize, @intCast(nsubscriptions))];
    const nevents = guest.ptrFromGuest(i32, nevents_addr);

    nevents.* = poll.poll(subscriptions, events, nsubscriptions);

    return WasiError.SUCCESS;
}

pub export fn proc_exit(status: i32) callconv(.c) void {
    log.debug.printf("WASI proc_exit: {d}\n", .{status});

    if (param.params.isNetworkEnabled()) {
        net.flush();
    }
    x64.shutdown(@as(u16, @intCast(status)));
}

pub export fn sched_yield() callconv(.c) WasiError {
    log.debug.printf("WASI sched_yield\n", .{});

    return WasiError.SUCCESS;
}

pub export fn fd_sync(fd: i32) callconv(.c) WasiError {
    log.debug.printf("WASI fd_sync (not supported): {d}\n", .{fd});
    return WasiError.NOSYS;
}

pub export fn fd_filestat_set_size(fd: i32, size: i64) callconv(.c) WasiError {
    log.debug.printf("WASI fd_filestat_set_size (not supported): {d} {d}\n", .{ fd, size });
    return WasiError.NOSYS;
}

pub export fn path_create_directory(fd: i32, path_addr: i32, path_len: i32) callconv(.c) WasiError {
    log.debug.printf("WASI path_create_directory (not supported): {d} {d} {d}\n", .{ fd, path_addr, path_len });
    return WasiError.NOSYS;
}

pub export fn path_remove_directory(fd: i32, path_addr: i32, path_len: i32) callconv(.c) WasiError {
    log.debug.printf("WASI path_remove_directory (not supported): {d} {d} {d}\n", .{ fd, path_addr, path_len });
    return WasiError.NOSYS;
}

pub export fn path_unlink_file(fd: i32, path_addr: i32, path_len: i32) callconv(.c) WasiError {
    log.debug.printf("WASI path_unlink_file (not supported): {d} {d} {d}\n", .{ fd, path_addr, path_len });
    return WasiError.NOSYS;
}

pub export fn path_filestat_get(fd: i32, flags: i32, path_addr: i32, path_len: i32, filestat_addr: i32) callconv(.c) WasiError {
    log.debug.printf("WASI path_filestat_get (not supported): {d} {d} {d} {d} {d}\n", .{ fd, flags, path_addr, path_len, filestat_addr });
    return WasiError.NOSYS;
}

pub export fn path_filestat_set_times(fd: i32, flags: i32, path_addr: i32, path_len: i32, atim: i64, mtim: i64, fst_flags: i32) callconv(.c) WasiError {
    log.debug.printf("WASI path_filestat_set_times (not supported): {d} {d} {d} {d} {d} {d} {d}\n", .{ fd, flags, path_addr, path_len, atim, mtim, fst_flags });
    return WasiError.NOSYS;
}

pub export fn path_readlink(fd: i32, path_addr: i32, path_len: i32, buf_addr: i32, buf_len: i32, bufused_addr: i32) callconv(.c) WasiError {
    log.debug.printf("WASI path_readlink (not supported): {d} {d} {d} {d} {d} {d}\n", .{ fd, path_addr, path_len, buf_addr, buf_len, bufused_addr });
    return WasiError.NOSYS;
}

pub export fn sock_open(
    family: AddressFamily,
    typ: SocketType,
    fd_addr: i32,
) callconv(.c) WasiError {
    log.debug.printf("WASI sock_open: {d} {d} {d}\n", .{ @intFromEnum(family), @intFromEnum(typ), fd_addr });

    const fd = @as(*i32, @ptrFromInt(@as(usize, @intCast(fd_addr)) + linear_memory_offset));

    // TODO: support UDP
    // TODO: return error code
    switch (typ) {
        SocketType.Stream => {},
        else => return WasiError.INVAL,
    }

    switch (family) {
        AddressFamily.INET4 => {},
        else => return WasiError.INVAL,
    }

    const socket = tcpip.Socket.new(family, heap.runtime_allocator) catch return WasiError.NOMEM;
    fd.* = stream.fd_table.set(Stream{ .socket = socket }) catch return WasiError.NOMEM;

    return WasiError.SUCCESS;
}

pub export fn sock_bind(
    fd: i32,
    ip_iovec_addr: i32,
    port: i32,
) callconv(.c) WasiError {
    log.debug.printf("WASI sock_bind: {d} {d} {d}\n", .{ fd, ip_iovec_addr, port });

    @setRuntimeSafety(false);

    const ip_iovec = @as(*IoVec, @ptrFromInt(@as(usize, @intCast(ip_iovec_addr)) + linear_memory_offset));
    const ip_addr_ptr = @as(*anyopaque, @ptrFromInt(@as(usize, @intCast(ip_iovec.buf)) + linear_memory_offset));

    var s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    var socket = switch (s.*) {
        Stream.socket => &s.socket,
        else => return WasiError.BADF,
    };
    socket.bind(ip_addr_ptr, port) catch return WasiError.INVAL;

    return WasiError.SUCCESS;
}

const default_listen_backlog: u8 = 128;
const max_listen_backlog: u8 = 255;

fn normalizeListenBacklog(backlog: i32) ?u8 {
    if (backlog == 0) return null;
    const value: u32 = if (backlog < 0) default_listen_backlog else @intCast(backlog);
    return @intCast(@min(value, max_listen_backlog));
}

pub export fn sock_listen(fd: i32, backlog: i32) WasiError {
    log.debug.printf("WASI sock_listen: {d} {d}\n", .{ fd, backlog });

    const backlog_u8 = normalizeListenBacklog(backlog) orelse return WasiError.INVAL;

    var s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    var socket = switch (s.*) {
        Stream.socket => &s.socket,
        else => return WasiError.BADF,
    };
    socket.listen(backlog_u8) catch return WasiError.INVAL;

    return WasiError.SUCCESS;
}

pub export fn sock_accept(fd: i32, new_fd_addr: i32) WasiError {
    log.debug.printf("WASI sock_accept: {d} {d}\n", .{ fd, new_fd_addr });

    var s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    var socket = switch (s.*) {
        Stream.socket => &s.socket,
        else => return WasiError.BADF,
    };

    const new_fd_val = socket.accept() catch |err| {
        switch (err) {
            tcpip.Socket.Error.Again => return WasiError.AGAIN,
            else => return WasiError.INVAL,
        }
    };

    const new_fd_ptr = @as(*i32, @ptrFromInt(@as(usize, @intCast(new_fd_addr)) + linear_memory_offset));
    new_fd_ptr.* = new_fd_val;

    return WasiError.SUCCESS;
}

const RiFlag = enum(i32) {
    RECV_PEEK = 1,
    RECV_WAITALL = 2,
};

const RoFlag = enum(i32) {
    RECV_DATA_TRUNCATED = 1,
};

pub export fn sock_recv(fd: i32, iovec_addr: u32, buf_len: i32, flags: i32, recv_len_addr: u32, oflags_addr: u32) WasiError {
    log.debug.printf("WASI sock_recv: {d} {d} {d} {d} {d} {d}\n", .{ fd, iovec_addr, buf_len, flags, recv_len_addr, oflags_addr });

    var s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    var socket = switch (s.*) {
        Stream.socket => &s.socket,
        else => return WasiError.BADF,
    };

    const iovecs = guest.ioVecsAt(iovec_addr, @as(usize, @intCast(buf_len)));

    var buf: []u8 = undefined;
    if (iovecs.len == 1) {
        // fast path: avoid memory allocation and copy
        buf = guest.bytesAt(iovecs[0].buf)[0..@as(usize, @intCast(iovecs[0].buf_len))];
    } else {
        buf = heap.runtime_allocator.alloc(u8, totalSizeOfIoVecs(iovecs)) catch return WasiError.NOMEM;
    }

    const recv_len_ptr = guest.ptrFromGuest(u32, recv_len_addr);
    const oflags_ptr = guest.ptrFromGuest(u32, oflags_addr);

    const recv_len = socket.read(buf) catch |err| {
        switch (err) {
            tcpip.Socket.Error.Again => return WasiError.AGAIN,
            else => return WasiError.INVAL,
        }
    };

    if (iovecs.len > 1) {
        _ = copySliceToIoVecs(buf, iovecs);
        heap.runtime_allocator.free(buf);
    }

    recv_len_ptr.* = @intCast(recv_len);
    oflags_ptr.* = 0;

    return WasiError.SUCCESS;
}

pub export fn sock_send(fd: i32, buf_iovec_addr: u32, buf_len: i32, flags: i32, send_len_addr: u32) WasiError {
    log.debug.printf("WASI sock_send: {d} {d} {d} {d} {d}\n", .{ fd, buf_iovec_addr, buf_len, flags, send_len_addr });

    @setRuntimeSafety(false);

    var s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    var socket = switch (s.*) {
        Stream.socket => &s.socket,
        else => return WasiError.BADF,
    };

    const iovecs = guest.ioVecsAt(buf_iovec_addr, @as(usize, @intCast(buf_len)));

    if (iovecs.len == 1) {
        // fast path: avoid memory allocation and copy
        const buf = guest.bytesAt(iovecs[0].buf)[0..@as(usize, @intCast(iovecs[0].buf_len))];

        const sent_len = socket.send(buf) catch |err| {
            switch (err) {
                tcpip.Socket.Error.Again => return WasiError.AGAIN,
                else => return WasiError.INVAL,
            }
        };

        const send_len_ptr = guest.ptrFromGuest(u32, send_len_addr);
        send_len_ptr.* = @intCast(sent_len);
        log.debug.printf("WASI sock_send: buf_len={d}, sent_len={d}\n", .{ buf.len, sent_len });
        return WasiError.SUCCESS;
    }

    const buf = ioVecsToSlice(iovecs, heap.runtime_allocator) catch return WasiError.NOMEM;
    defer heap.runtime_allocator.free(buf);

    const send_len_ptr = guest.ptrFromGuest(u32, send_len_addr);

    const sent_len = socket.send(buf) catch return WasiError.INVAL;
    log.debug.printf("WASI sock_send: sent {d} bytes\n", .{sent_len});
    send_len_ptr.* = @intCast(sent_len);

    return WasiError.SUCCESS;
}

pub export fn sock_connect(fd: i32, buf_ioved_addr: i32, port: i32) WasiError {
    log.debug.printf("WASI sock_connect: {d} {d} {d}\n", .{ fd, buf_ioved_addr, port });

    @setRuntimeSafety(false);

    var s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    var socket = switch (s.*) {
        Stream.socket => &s.socket,
        else => return WasiError.BADF,
    };

    const buf_iovec = @as(*IoVec, @ptrFromInt(@as(usize, @intCast(buf_ioved_addr)) + linear_memory_offset));
    const ip_addr_ptr = @as(*anyopaque, @ptrFromInt(@as(usize, @intCast(buf_iovec.buf)) + linear_memory_offset));

    socket.connect(ip_addr_ptr, port) catch return WasiError.INVAL;

    return WasiError.SUCCESS;
}

pub export fn sock_shutdown(fd: i32, flag: ShutdownFlag) WasiError {
    log.debug.printf("WASI sock_shutdown: {d} {d}\n", .{ fd, @intFromEnum(flag) });

    @setRuntimeSafety(false);

    var s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    var socket = switch (s.*) {
        Stream.socket => &s.socket,
        else => return WasiError.BADF,
    };

    const read_flag = flag.isRead();
    const write_flag = flag.isWrite();

    socket.shutdown(read_flag, write_flag) catch return WasiError.INVAL;

    return WasiError.SUCCESS;
}

pub export fn sock_getpeeraddr(fd: i32, ip_iovec_addr: i32, type_addr: i32, port_addr: i32) WasiError {
    log.debug.printf("WASI sock_getpeeraddr: {d} {d} {d} {d}\n", .{ fd, ip_iovec_addr, type_addr, port_addr });

    @setRuntimeSafety(false);

    var s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    var socket = switch (s.*) {
        Stream.socket => &s.socket,
        else => return WasiError.BADF,
    };

    const remote_ip = socket.getRemoteAddr();
    const remote_port = socket.getRemotePort();

    const ip_iovec = @as(*IoVec, @ptrFromInt(@as(usize, @intCast(ip_iovec_addr)) + linear_memory_offset));
    if (ip_iovec.buf_len < 4) {
        return WasiError.NOMEM;
    }
    const ip_addr_ptr = @as(*u32, @ptrFromInt(@as(usize, @intCast(ip_iovec.buf)) + linear_memory_offset));
    ip_addr_ptr.* = remote_ip.addr;

    const type_ptr = @as(*i32, @ptrFromInt(@as(usize, @intCast(type_addr)) + linear_memory_offset));
    type_ptr.* = @intFromEnum(AddressFamily.INET4);

    const port_ptr = @as(*i32, @ptrFromInt(@as(usize, @intCast(port_addr)) + linear_memory_offset));
    port_ptr.* = remote_port;

    return WasiError.SUCCESS;
}

fn totalSizeOfIoVecs(iovecs: []IoVec) usize {
    var total_size: usize = 0;
    for (iovecs) |iovec| {
        total_size += iovec.buf_len;
    }
    return total_size;
}

fn mapStreamError(err: anyerror) WasiError {
    return switch (err) {
        error.Again => WasiError.AGAIN,
        error.ReadOnly => WasiError.ROFS,
        error.Failed => WasiError.IO,
        else => WasiError.INVAL,
    };
}

fn mapVfsOpenError(err: vfs.Error) WasiError {
    return switch (err) {
        vfs.Error.NotFound => WasiError.NOENT,
        vfs.Error.NotFile => WasiError.ISDIR,
        vfs.Error.NotDir => WasiError.NOTDIR,
        vfs.Error.ReadOnly => WasiError.ROFS,
        vfs.Error.Again => WasiError.AGAIN,
        else => WasiError.IO,
    };
}

fn ioVecsToSlice(iovecs: []IoVec, allocator: std.mem.Allocator) Allocator.Error![]u8 {
    const total_size = totalSizeOfIoVecs(iovecs);
    var buf = try allocator.alloc(u8, total_size);
    var offset: usize = 0;
    for (iovecs) |iovec| {
        var iovec_buf = @as([*]u8, @ptrFromInt(@as(usize, @intCast(iovec.buf)) + linear_memory_offset));
        @memcpy(buf[offset..][0..iovec.buf_len], iovec_buf[0..iovec.buf_len]);
        offset += iovec.buf_len;
    }
    return buf;
}

fn copySliceToIoVecs(buf: []u8, iovecs: []IoVec) usize {
    var offset: usize = 0;
    for (iovecs) |iovec| {
        const iovec_buf = @as([*]u8, @ptrFromInt(@as(usize, @intCast(iovec.buf)) + linear_memory_offset));
        if (iovec.buf_len > buf.len - offset) {
            @memcpy(iovec_buf, buf[offset..buf.len]);
            offset = buf.len;
            break;
        } else {
            @memcpy(iovec_buf, buf[offset..][0..iovec.buf_len]);
            offset += iovec.buf_len;
        }
    }

    return offset;
}

pub export fn sock_getlocaladdr(fd: i32, ip_iovec_addr: i32, type_addr: i32, port_addr: i32) WasiError {
    log.debug.printf("WASI sock_getlocaladdr: {d} {d} {d} {d}\n", .{ fd, ip_iovec_addr, type_addr, port_addr });

    @setRuntimeSafety(false);

    var s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    var socket = switch (s.*) {
        Stream.socket => &s.socket,
        else => return WasiError.BADF,
    };

    const local_ip = socket.getLocalAddr();
    const local_port = socket.getLocalPort();

    const ip_iovec = @as(*IoVec, @ptrFromInt(@as(usize, @intCast(ip_iovec_addr)) + linear_memory_offset));
    if (ip_iovec.buf_len < 4) {
        return WasiError.NOMEM;
    }
    const ip_addr_ptr = @as(*u32, @ptrFromInt(@as(usize, @intCast(ip_iovec.buf)) + linear_memory_offset));
    ip_addr_ptr.* = local_ip.addr;

    const type_ptr = @as(*i32, @ptrFromInt(@as(usize, @intCast(type_addr)) + linear_memory_offset));
    type_ptr.* = @intFromEnum(AddressFamily.INET4);

    const port_ptr = @as(*u32, @ptrFromInt(@as(usize, @intCast(port_addr)) + linear_memory_offset));
    port_ptr.* = @as(u32, @intCast(local_port));

    return WasiError.SUCCESS;
}

pub export fn sock_setsockopt(fd: i32, level: i32, optname: i32, optval_addr: i32, optlen: i32) WasiError {
    log.debug.printf("WASI sock_setsockopt: {d} {d} {d} {d} {d}\n", .{ fd, level, optname, optval_addr, optlen });

    return WasiError.SUCCESS;
}

pub export fn sock_getsockopt(fd: i32, level: i32, optname: i32, optval_addr: u32, optlen_addr: u32) WasiError {
    log.debug.printf("WASI sock_getsockopt: {d} {d} {d} {d} {d}\n", .{ fd, level, optname, optval_addr, optlen_addr });

    @setRuntimeSafety(false);

    const s = stream.fd_table.get(fd) orelse return WasiError.BADF;
    _ = switch (s.*) {
        Stream.socket => {},
        else => return WasiError.BADF,
    };

    if (level != 0) return WasiError.INVAL; // SOL_SOCKET

    const optlen_ptr = guest.ptrFromGuest(u32, optlen_addr);
    const optval_ptr = guest.bytesAt(optval_addr);

    switch (optname) {
        1 => { // SO_TYPE: stream
            if (optlen_ptr.* < 4) return WasiError.INVAL;
            @as(*i32, @ptrCast(@alignCast(optval_ptr))).* = 2;
            optlen_ptr.* = 4;
        },
        2 => { // SO_ERROR: no pending error
            if (optlen_ptr.* < 4) return WasiError.INVAL;
            @as(*i32, @ptrCast(@alignCast(optval_ptr))).* = 0;
            optlen_ptr.* = 4;
        },
        11, 12 => { // SO_RCVTIMEO / SO_SNDTIMEO: zero timeval = no timeout
            if (optlen_ptr.* < 8) return WasiError.INVAL;
            @memset(optval_ptr[0..8], 0);
            optlen_ptr.* = 8;
        },
        0, 4, 5, 6, 7, 13 => { // common int socket options
            if (optlen_ptr.* < 4) return WasiError.INVAL;
            @as(*i32, @ptrCast(@alignCast(optval_ptr))).* = 0;
            optlen_ptr.* = 4;
        },
        14 => { // SO_BINDTODEVICE: empty string
            if (optlen_ptr.* < 1) return WasiError.INVAL;
            optval_ptr[0] = 0;
            optlen_ptr.* = 1;
        },
        else => return WasiError.INVAL,
    }

    return WasiError.SUCCESS;
}

fn mapNameresolveError(err: nameresolve.Error) WasiError {
    return switch (err) {
        error.Noname => .AINONAME,
        error.Memory => .AIMEMORY,
        error.Failed => .AIFAIL,
        error.Family => .AIFAMILY,
        error.Service => .AISERVICE,
    };
}

fn nameresolveHintsFromWasi(hints: ?*const WasiAddrinfo) ?nameresolve.Hints {
    const h = hints orelse return null;
    const hint_bytes = @as([*]const u8, @ptrCast(h));
    const flags = std.mem.readInt(u16, hint_bytes[0..2], .little);
    return .{
        .passive = flags == @intFromEnum(AiFlags.Passive),
        .numeric_host = flags == @intFromEnum(AiFlags.NumericHost),
        .want_inet6 = hint_bytes[2] == @intFromEnum(WasiAddressFamily.INET6),
    };
}

pub export fn sock_getaddrinfo(
    node_addr: i32,
    node_len: i32,
    service_addr: i32,
    service_len: i32,
    hint_addr: i32,
    res_addr: i32,
    max_len: i32,
    res_len_addr: i32,
) callconv(.c) WasiError {
    log.debug.printf("WASI sock_getaddrinfo: node_len={d} service_len={d}\n", .{ node_len, service_len });

    @setRuntimeSafety(false);

    if (max_len <= 0) return WasiError.INVAL;

    const node = guest.sliceFromGuest(@bitCast(node_addr), node_len);
    const service = guest.sliceFromGuest(@bitCast(service_addr), service_len);
    if (node == null and service == null) return WasiError.AINONAME;

    if (hint_addr != 0 and guest.addrinfoHintFamilyIsInet6(@bitCast(hint_addr))) return WasiError.AIFAMILY;

    const hints: ?*const WasiAddrinfo = if (hint_addr != 0)
        guest.ptrFromGuest(WasiAddrinfo, @bitCast(hint_addr))
    else
        null;

    const port = nameresolve.parseServicePort(service) catch |err| return mapNameresolveError(err);
    const ip = nameresolve.resolveNode(node, nameresolveHintsFromWasi(hints)) catch |err| return mapNameresolveError(err);

    const res_ptr = guest.ptrFromGuest(u32, @intCast(res_addr));
    const ai_addr = res_ptr.*;

    guest.fillAddrinfo(ai_addr, hints, port, ip, node);

    const res_len_ptr = guest.ptrFromGuest(u32, @intCast(res_len_addr));
    res_len_ptr.* = 1;

    log.debug.printf("WASI sock_getaddrinfo: ip={d}.{d}.{d}.{d} port={d} ai_addr={d} addrlen={d} res_len={d}\n", .{
        ip[0], ip[1], ip[2], ip[3], port, ai_addr, guest.addrinfoAddrlen(ai_addr), res_len_ptr.*,
    });

    return WasiError.SUCCESS;
}

pub fn integrationTest() void {
    @setRuntimeSafety(false);

    // SpinLock
    const SpinLock = @import("sync.zig").SpinLock(i32);
    var x: i32 = 0;
    var lock = SpinLock.new(&x);
    lock.acquire().* = 1;
    lock.release();

    _ = memory_grow(1) * mem.BLOCK_SIZE;

    if (!testReadfile()) {
        return;
    }

    if (!testArgs()) {
        return;
    }

    if (!testVfsPrestat()) {
        return;
    }

    if (!testVfsFilestatGet()) {
        return;
    }

    if (!testVfsOpenNonExistent()) {
        return;
    }

    if (!testVfsReadMultipleChunks()) {
        return;
    }

    if (vfs.isVirtioFsAvailable()) {
        if (!testVfsWriteAndSeek()) {
            return;
        }
    } else {
        log.info.print("vfs write test skipped: virtio-fs unavailable\n");
    }

    if (!testClientSocket()) {
        return;
    }

    if (!testServerSocket()) {
        return;
    }

    if (!testGetAddrInfo()) {
        return;
    }

    if (!testDnsGetAddrInfo()) {
        return;
    }

    if (!testHTTPClient()) {
        return;
    }

    if (!testNonBlockingTxNoStall()) {
        return;
    }

    if (!testPollOneoffTxNoStall()) {
        return;
    }

    if (!testVirtioNetKernelSelfTests()) {
        return;
    }

    if (!testRxKickFlushesDeferredDuringInboundTraffic()) {
        return;
    }

    if (!testDeferredTxFlushOnPollEntry()) {
        return;
    }

    if (!testPlanCMultiSocketDeferLatch()) {
        return;
    }

    if (!lapic.isTimerMasked()) {
        log.fatal.print("tickless: LAPIC timer interrupt is not masked\n");
        return;
    }

    log.fatal.print("Integration test passed\n");
}

fn testReadfile() bool {
    @setRuntimeSafety(false);

    // relative address of the file descriptor
    const fd_addr_in_linear_memory = 0;
    // absolute address of the file descriptor
    const fd_linear_memory_addr = fd_addr_in_linear_memory + linear_memory_offset;
    // path to the target file
    const file_path = "test.txt";
    // relative address of the target file path
    const file_path_addr_in_linear_memory = 4;
    // absolute address of the target file path
    const file_path_linear_memory_addr = linear_memory_offset + file_path_addr_in_linear_memory;

    // copy the destination file address into memory
    // get file descriptor based on file address
    @memcpy(@as([*]u8, @ptrFromInt(file_path_linear_memory_addr)), file_path);
    var res = path_open(3, 0, file_path_addr_in_linear_memory, file_path.len, 0, 0, 0, 0, fd_addr_in_linear_memory);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("path_open failed: res={d}\n", .{@intFromEnum(res)});
        return false;
    }
    const open_fd = @as(*i32, @ptrFromInt(fd_linear_memory_addr));

    // content stored in the target file
    const target_file_content = "fd_read test";
    // iovec relative offset address
    const iovec_addr_in_linear_memory = 200;
    // iovec absolute address
    const iovec_linear_memory_addr = 200 + linear_memory_offset;
    // relative address, starting address of buffer
    const iovec_buf_addr_in_linear_memory = 32;
    // absolute address, starting address of buffer
    const iovec_buf_linear_memory_addr = iovec_buf_addr_in_linear_memory + linear_memory_offset;
    // size of buffer
    const iovec_buf_len = target_file_content.len;
    // the number of buf's contained in iovec
    const iovec_len = 1;
    // address storing the size of the file contents, indicating the number of characters in the file
    const file_content_size_addr_in_linear_memory = 100;

    // based on the file descriptor, read the contents of the file into the buf_iovec_ptr
    var buf_iovec_ptr = @as(*IoVec, @ptrFromInt(iovec_linear_memory_addr));
    buf_iovec_ptr.buf = iovec_buf_addr_in_linear_memory;
    buf_iovec_ptr.buf_len = iovec_buf_len;
    res = fd_read(open_fd.*, iovec_addr_in_linear_memory, iovec_len, file_content_size_addr_in_linear_memory);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("fd_read failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    const received_file_content = @as([*]u8, @ptrFromInt(iovec_buf_linear_memory_addr))[0..iovec_buf_len];

    // compare file contents
    if (!std.mem.eql(u8, received_file_content, target_file_content)) {
        log.fatal.printf("compare file contents failed, want: {s}, get: {s}\n", .{ target_file_content, received_file_content });
        return false;
    }

    // compare file content size
    const received_file_content_size = @as(*i32, @ptrFromInt(file_content_size_addr_in_linear_memory + linear_memory_offset));
    if (received_file_content_size.* != target_file_content.len) {
        log.fatal.printf("compare file content size failed, want: {d}, get: {d}\n", .{ target_file_content.len, received_file_content_size.* });
        return false;
    }

    res = fd_close(open_fd.*);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("fd_close failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }

    return true;
}

fn testArgs() bool {
    @setRuntimeSafety(false);

    args.init("ip=10.0.2.15/24 gateway=10.0.2.2 -- myprog \"it's 1\" 'say \"2\"'");

    const argc_addr = 2048;
    const argv_buf_size_addr = 2052;
    var res = args_sizes_get(argc_addr, argv_buf_size_addr);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("args_sizes_get failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }

    const argc_val = @as(*i32, @ptrFromInt(@as(usize, argc_addr) + linear_memory_offset)).*;
    const argv_buf_size = @as(*i32, @ptrFromInt(@as(usize, argv_buf_size_addr) + linear_memory_offset)).*;
    if (argc_val != 3) {
        log.fatal.printf("args_sizes_get: expected argc=3, got {d}\n", .{argc_val});
        return false;
    }
    // "myprog\0it's 1\0say \"2\"\0" = 7 + 7 + 8 = 22
    if (argv_buf_size != 22) {
        log.fatal.printf("args_sizes_get: expected argv_buf_size=22, got {d}\n", .{argv_buf_size});
        return false;
    }

    const argv_addrs = 2064;
    const argv_buf_addr = 2080;
    res = args_get(argv_addrs, argv_buf_addr);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("args_get failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }

    const argv_ptrs = @as([*]i32, @ptrFromInt(@as(usize, argv_addrs) + linear_memory_offset));

    const arg0 = std.mem.sliceTo(@as([*]u8, @ptrFromInt(@as(usize, @intCast(argv_ptrs[0])) + linear_memory_offset)), 0);
    if (!std.mem.eql(u8, arg0, "myprog")) {
        log.fatal.printf("args_get: arg0 mismatch: {s}\n", .{arg0});
        return false;
    }
    const arg1 = std.mem.sliceTo(@as([*]u8, @ptrFromInt(@as(usize, @intCast(argv_ptrs[1])) + linear_memory_offset)), 0);
    if (!std.mem.eql(u8, arg1, "it's 1")) {
        log.fatal.printf("args_get: arg1 mismatch: {s}\n", .{arg1});
        return false;
    }
    const arg2 = std.mem.sliceTo(@as([*]u8, @ptrFromInt(@as(usize, @intCast(argv_ptrs[2])) + linear_memory_offset)), 0);
    if (!std.mem.eql(u8, arg2, "say \"2\"")) {
        log.fatal.printf("args_get: arg2 mismatch: {s}\n", .{arg2});
        return false;
    }

    log.info.print("args test: PASSED\n");
    return true;
}

fn testVfsPrestat() bool {
    @setRuntimeSafety(false);

    // fd=3 is the root directory registered at init
    const prestat_addr_in_linear_memory = 300;
    var res = fd_prestat_get(3, prestat_addr_in_linear_memory);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("vfs prestat: fd_prestat_get failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    const prestat = @as(*Prestat, @ptrFromInt(@as(usize, prestat_addr_in_linear_memory) + linear_memory_offset));
    if (prestat.tag != 0) {
        log.fatal.printf("vfs prestat: unexpected tag={d}\n", .{prestat.tag});
        return false;
    }
    if (prestat.pr_name_len == 0) {
        log.fatal.print("vfs prestat: pr_name_len is 0\n");
        return false;
    }

    const dir_name_buf_addr = 350;
    res = fd_prestat_dir_name(3, dir_name_buf_addr, @as(i32, @intCast(prestat.pr_name_len)));
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("vfs prestat: fd_prestat_dir_name failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    const dir_name = @as([*]u8, @ptrFromInt(@as(usize, dir_name_buf_addr) + linear_memory_offset))[0..prestat.pr_name_len];
    log.info.printf("vfs prestat: root dir name={s}, len={d}\n", .{ dir_name, prestat.pr_name_len });

    // fd=4 should NOT be a prestat directory
    res = fd_prestat_get(4, prestat_addr_in_linear_memory);
    if (@intFromEnum(res) == 0) {
        log.fatal.print("vfs prestat: fd=4 should not be a prestat dir\n");
        return false;
    }

    log.info.print("vfs prestat test: PASSED\n");
    return true;
}

fn testVfsFilestatGet() bool {
    @setRuntimeSafety(false);

    const fd_addr = 400;
    const path = "test.txt";
    const path_addr = 416;
    @memcpy(@as([*]u8, @ptrFromInt(@as(usize, path_addr) + linear_memory_offset)), path);
    var res = path_open(3, 0, path_addr, path.len, 0, 0, 0, 0, fd_addr);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("vfs filestat: path_open failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    const opened_fd = @as(*i32, @ptrFromInt(@as(usize, fd_addr) + linear_memory_offset)).*;

    const filestat_addr = 512;
    res = fd_filestat_get(opened_fd, filestat_addr);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("vfs filestat: fd_filestat_get failed: {d}\n", .{@intFromEnum(res)});
        _ = fd_close(opened_fd);
        return false;
    }
    const filestat = @as(*types.FileStat, @ptrFromInt(@as(usize, filestat_addr) + linear_memory_offset));

    if (filestat.size == 0) {
        log.fatal.print("vfs filestat: file size is 0\n");
        _ = fd_close(opened_fd);
        return false;
    }
    log.info.printf("vfs filestat: size={d}, type={d}\n", .{ filestat.size, @intFromEnum(filestat.file_type) });

    const fdstat_addr = 640;
    res = fd_fdstat_get(opened_fd, fdstat_addr);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("vfs filestat: fd_fdstat_get failed: {d}\n", .{@intFromEnum(res)});
        _ = fd_close(opened_fd);
        return false;
    }

    _ = fd_close(opened_fd);
    log.info.print("vfs filestat test: PASSED\n");
    return true;
}

fn testVfsOpenNonExistent() bool {
    @setRuntimeSafety(false);

    const fd_addr = 700;
    const path = "nonexistent_file.txt";
    const path_addr = 710;
    @memcpy(@as([*]u8, @ptrFromInt(@as(usize, path_addr) + linear_memory_offset)), path);

    const res = path_open(3, 0, path_addr, path.len, 0, 0, 0, 0, fd_addr);
    if (res != WasiError.NOENT) {
        log.fatal.printf("vfs open nonexistent: expected NOENT, got {d}\n", .{@intFromEnum(res)});
        return false;
    }

    log.info.print("vfs open nonexistent test: PASSED\n");
    return true;
}

fn testVfsReadMultipleChunks() bool {
    @setRuntimeSafety(false);

    const fd_addr = 800;
    const path = "test.txt";
    const path_addr = 816;
    @memcpy(@as([*]u8, @ptrFromInt(@as(usize, path_addr) + linear_memory_offset)), path);

    var res = path_open(3, 0, path_addr, path.len, 0, 0, 0, 0, fd_addr);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("vfs multi-read: path_open failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    const opened_fd = @as(*i32, @ptrFromInt(@as(usize, fd_addr) + linear_memory_offset)).*;

    const iovec_addr = 856;
    const buf_addr = 896;
    const size_addr = 872;
    var iovec = @as(*IoVec, @ptrFromInt(@as(usize, iovec_addr) + linear_memory_offset));
    iovec.buf = buf_addr;
    iovec.buf_len = 4;
    res = fd_read(opened_fd, iovec_addr, 1, size_addr);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("vfs multi-read: first fd_read failed: {d}\n", .{@intFromEnum(res)});
        _ = fd_close(opened_fd);
        return false;
    }
    const nread1 = @as(*i32, @ptrFromInt(@as(usize, size_addr) + linear_memory_offset)).*;
    if (nread1 != 4) {
        log.fatal.printf("vfs multi-read: expected 4 bytes, got {d}\n", .{nread1});
        _ = fd_close(opened_fd);
        return false;
    }
    const chunk1 = @as([*]u8, @ptrFromInt(@as(usize, buf_addr) + linear_memory_offset))[0..4];
    if (!std.mem.eql(u8, chunk1, "fd_r")) {
        log.fatal.printf("vfs multi-read: first chunk mismatch: {s}\n", .{chunk1});
        _ = fd_close(opened_fd);
        return false;
    }

    const buf_addr2 = 960;
    iovec.buf = buf_addr2;
    iovec.buf_len = 4;
    res = fd_read(opened_fd, iovec_addr, 1, size_addr);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("vfs multi-read: second fd_read failed: {d}\n", .{@intFromEnum(res)});
        _ = fd_close(opened_fd);
        return false;
    }
    const nread2 = @as(*i32, @ptrFromInt(@as(usize, size_addr) + linear_memory_offset)).*;
    if (nread2 != 4) {
        log.fatal.printf("vfs multi-read: expected 4 bytes, got {d}\n", .{nread2});
        _ = fd_close(opened_fd);
        return false;
    }
    const chunk2 = @as([*]u8, @ptrFromInt(@as(usize, buf_addr2) + linear_memory_offset))[0..4];
    if (!std.mem.eql(u8, chunk2, "ead ")) {
        log.fatal.printf("vfs multi-read: second chunk mismatch: {s}\n", .{chunk2});
        _ = fd_close(opened_fd);
        return false;
    }

    _ = fd_close(opened_fd);
    log.info.print("vfs multi-read test: PASSED\n");
    return true;
}

fn testVfsWriteAndSeek() bool {
    @setRuntimeSafety(false);

    const fd_addr = 1080;
    const path = "test.txt";
    const path_addr = 1096;
    @memcpy(@as([*]u8, @ptrFromInt(@as(usize, path_addr) + linear_memory_offset)), path);

    const rw_rights = @as(i64, @bitCast(@as(u64, WASI_RIGHT_FD_READ | WASI_RIGHT_FD_WRITE)));
    var res = path_open(3, 0, path_addr, path.len, 0, rw_rights, rw_rights, 0, fd_addr);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("vfs write: path_open failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    const opened_fd = @as(*i32, @ptrFromInt(@as(usize, fd_addr) + linear_memory_offset)).*;

    const iovec_addr = 1136;
    const size_addr = 1240;
    const tell_addr = 1248;
    const seek_addr = 1256;
    const write_buf_addr = 1168;
    const patch_buf_addr = 1184;
    const read_buf_addr = 1200;

    const write_payload = "WRITE";
    @memcpy(@as([*]u8, @ptrFromInt(@as(usize, write_buf_addr) + linear_memory_offset))[0..write_payload.len], write_payload);
    var iovec = @as(*IoVec, @ptrFromInt(@as(usize, iovec_addr) + linear_memory_offset));
    iovec.buf = write_buf_addr;
    iovec.buf_len = write_payload.len;

    res = fd_write(opened_fd, iovec_addr, 1, size_addr);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("vfs write: fd_write failed: {d}\n", .{@intFromEnum(res)});
        _ = fd_close(opened_fd);
        return false;
    }
    const nwritten = @as(*i32, @ptrFromInt(@as(usize, size_addr) + linear_memory_offset)).*;
    if (nwritten != write_payload.len) {
        log.fatal.printf("vfs write: expected written={d}, got={d}\n", .{ write_payload.len, nwritten });
        _ = fd_close(opened_fd);
        return false;
    }

    res = fd_tell(opened_fd, tell_addr);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("vfs write: fd_tell failed: {d}\n", .{@intFromEnum(res)});
        _ = fd_close(opened_fd);
        return false;
    }
    const tell_pos = @as(*u64, @ptrFromInt(@as(usize, tell_addr) + linear_memory_offset)).*;
    if (tell_pos != write_payload.len) {
        log.fatal.printf("vfs write: expected tell={d}, got={d}\n", .{ write_payload.len, tell_pos });
        _ = fd_close(opened_fd);
        return false;
    }

    @memcpy(@as([*]u8, @ptrFromInt(@as(usize, patch_buf_addr) + linear_memory_offset))[0..1], "!");
    iovec.buf = patch_buf_addr;
    iovec.buf_len = 1;
    res = fd_pwrite(opened_fd, iovec_addr, 1, 1, size_addr);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("vfs write: fd_pwrite failed: {d}\n", .{@intFromEnum(res)});
        _ = fd_close(opened_fd);
        return false;
    }
    const npwritten = @as(*i32, @ptrFromInt(@as(usize, size_addr) + linear_memory_offset)).*;
    if (npwritten != 1) {
        log.fatal.printf("vfs write: expected pwrite=1, got={d}\n", .{npwritten});
        _ = fd_close(opened_fd);
        return false;
    }

    res = fd_seek(opened_fd, 0, 0, seek_addr);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("vfs write: fd_seek failed: {d}\n", .{@intFromEnum(res)});
        _ = fd_close(opened_fd);
        return false;
    }
    const seek_pos = @as(*u64, @ptrFromInt(@as(usize, seek_addr) + linear_memory_offset)).*;
    if (seek_pos != 0) {
        log.fatal.printf("vfs write: expected seek pos=0, got={d}\n", .{seek_pos});
        _ = fd_close(opened_fd);
        return false;
    }

    iovec.buf = read_buf_addr;
    iovec.buf_len = write_payload.len;
    res = fd_read(opened_fd, iovec_addr, 1, size_addr);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("vfs write: fd_read failed: {d}\n", .{@intFromEnum(res)});
        _ = fd_close(opened_fd);
        return false;
    }
    const nread = @as(*i32, @ptrFromInt(@as(usize, size_addr) + linear_memory_offset)).*;
    if (nread != write_payload.len) {
        log.fatal.printf("vfs write: expected read={d}, got={d}\n", .{ write_payload.len, nread });
        _ = fd_close(opened_fd);
        return false;
    }

    const updated = @as([*]u8, @ptrFromInt(@as(usize, read_buf_addr) + linear_memory_offset))[0..write_payload.len];
    if (!std.mem.eql(u8, updated, "W!ITE")) {
        log.fatal.printf("vfs write: content mismatch, got={s}\n", .{updated});
        _ = fd_close(opened_fd);
        return false;
    }

    _ = fd_close(opened_fd);
    log.info.print("vfs write/seek test: PASSED\n");
    return true;
}

fn testServerSocket() bool {
    @setRuntimeSafety(false);

    // sock_open
    const fd1 = @as(*i32, @ptrFromInt(4 + linear_memory_offset));
    fd1.* = -2;
    var res = sock_open(@enumFromInt(1), @enumFromInt(2), 4);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("sock_open failed: res={d}\n", .{@intFromEnum(res)});
        return false;
    }
    if (fd1.* < 0) {
        log.fatal.printf("sock_open failed: fd={d}\n", .{fd1.*});
        return false;
    }

    // sock_bind
    var ip = @as([*]u8, @ptrFromInt(8 + linear_memory_offset));
    ip[0] = 0;
    ip[1] = 0;
    ip[2] = 0;
    ip[3] = 0;
    const port = 1234;
    var ip_iovec_ptr = @as(*IoVec, @ptrFromInt(12 + linear_memory_offset));
    ip_iovec_ptr.buf = 8;
    ip_iovec_ptr.buf_len = 4;
    res = sock_bind(fd1.*, 12, port);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("sock_bind failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    log.info.print("server socket test: sock_bind succeeded\n");

    // sock_listen
    res = sock_listen(fd1.*, 5);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("sock_listen failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    log.info.print("server socket test: sock_listen succeeded\n");

    // sock_accept
    res = sock_accept(fd1.*, 20);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("sock_accept failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    const fd2 = @as(*i32, @ptrFromInt(20 + linear_memory_offset));
    log.info.print("server socket test: sock_accept succeeded\n");

    // sock_recv
    var buf_iovec_ptr = @as(*IoVec, @ptrFromInt(24 + linear_memory_offset));
    buf_iovec_ptr.buf = 40;
    buf_iovec_ptr.buf_len = 1024;
    res = sock_recv(fd2.*, 24, 1, 0, 32, 36);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("sock_recv failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    log.info.print("server socket test: sock_recv succeeded\n");

    var buf = @as([*]u8, @ptrFromInt(40 + linear_memory_offset));
    const len = @as(*i32, @ptrFromInt(32 + linear_memory_offset));
    const received_buf = buf[0..@as(usize, @intCast(len.*))];
    log.info.print(received_buf);

    // random_get
    // sock_send
    _ = random_get(40, 5);
    buf_iovec_ptr.buf_len = 5;
    res = sock_send(fd2.*, 24, 1, 0, 32);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("sock_send failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    log.info.print("server socket test: sock_send succeeded\n");

    // sock_shutdown
    res = sock_shutdown(fd2.*, ShutdownFlag.BOTH);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("sock_shutdown failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    log.info.print("server socket test: sock_shutdown succeeded\n");

    // fd_close
    res = fd_close(fd1.*);
    if (@intFromEnum(res) != 0) {
        log.fatal.printf("fd_close failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    log.info.print("server socket test: fd_close succeeded\n");

    return true;
}

fn testClientSocket() bool {
    @setRuntimeSafety(false);

    // sock_open
    const fd0 = @as(*i32, @ptrFromInt(0 + linear_memory_offset));
    fd0.* = -2;
    var res = sock_open(@enumFromInt(1), @enumFromInt(2), 0);
    if (@intFromEnum(res) != 0) {
        log.info.printf("sock_open failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    log.info.print("client socket test: sock_open succeeded\n");

    // sock_connect
    var ip_iovec = @as(*IoVec, @ptrFromInt(4 + linear_memory_offset));
    ip_iovec.buf = 8;
    ip_iovec.buf_len = 4;
    var ip = @as([*]u8, @ptrFromInt(8 + linear_memory_offset));
    ip[0] = 1;
    ip[1] = 1;
    ip[2] = 1;
    ip[3] = 1;
    res = sock_connect(fd0.*, 4, 80);
    if (@intFromEnum(res) != 0) {
        log.info.printf("sock_connect failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    log.info.print("client socket test: sock_connect succeeded\n");

    // fd_write
    var buf_iovec = @as([*]IoVec, @ptrFromInt(12 + linear_memory_offset))[0..2];
    var buf = @as([*]u8, @ptrFromInt(28 + linear_memory_offset));
    @memcpy(buf, "GET / HTT");
    buf_iovec[0].buf = 28;
    buf_iovec[0].buf_len = 9;
    buf = @as([*]u8, @ptrFromInt(40 + linear_memory_offset));
    @memcpy(buf, "P/1.1\r\n\r\n");
    buf_iovec[1].buf = 40;
    buf_iovec[1].buf_len = 9;
    res = fd_write(fd0.*, 12, 2, 52);
    if (@intFromEnum(res) != 0) {
        log.info.printf("fd_write failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    log.info.print("client socket test: fd_write succeeded\n");

    // sock_getlocaladdr
    _ = sock_getlocaladdr(fd0.*, 4, 40, 44);
    if (ip[0] != 10 or ip[1] != 0 or ip[2] != 2 or ip[3] != 15) {
        log.info.printf("sock_getlocaladdr failed: {d}.{d}.{d}.{d}\n", .{ ip[0], ip[1], ip[2], ip[3] });
        return false;
    }
    log.info.print("client socket test: sock_getlocaladdr succeeded\n");

    // sock_getpeeraddr
    _ = sock_getpeeraddr(fd0.*, 4, 40, 44);
    const peer_port = @as(*i32, @ptrFromInt(44 + linear_memory_offset));
    if (peer_port.* != 80) {
        log.info.printf("sock_getpeeraddr failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    log.info.print("client socket test: sock_getpeeraddr succeeded\n");

    // sock_shutdown
    res = sock_shutdown(fd0.*, ShutdownFlag.BOTH);
    if (@intFromEnum(res) != 0) {
        log.info.printf("sock_shutdown failed: {d}\n", .{@intFromEnum(res)});
        return false;
    }
    log.info.print("client socket test: sock_shutdown succeeded\n");

    return true;
}

fn testGetAddrInfo() bool {
    @setRuntimeSafety(false);

    const base: i32 = 512;
    const node = "1.1.1.1";
    const service = "80";

    var node_buf = @as([*]u8, @ptrFromInt(@as(usize, @intCast(base)) + linear_memory_offset));
    @memcpy(node_buf[0..node.len], node);
    node_buf[node.len] = 0;

    var service_buf = @as([*]u8, @ptrFromInt(@as(usize, @intCast(base + 16)) + linear_memory_offset));
    @memcpy(service_buf[0..service.len], service);
    service_buf[service.len] = 0;

    const hints = @as(*WasiAddrinfo, @ptrFromInt(@as(usize, @intCast(base + 32)) + linear_memory_offset));
    hints.* = .{
        .ai_flags = .NumericHost,
        .ai_family = .INET4,
        .ai_socktype = .Stream,
        .ai_protocol = .TCP,
        ._pad = .{ 0, 0, 0 },
        .ai_addrlen = 0,
        .ai_addr = 0,
        .ai_canonname = 0,
        .ai_canonnamelen = 0,
        .ai_next = 0,
    };

    const sockaddr = @as(*WasiSockaddr, @ptrFromInt(@as(usize, @intCast(base + 64)) + linear_memory_offset));
    sockaddr.* = .{
        .family = .INET4,
        .sa_data_len = 26,
        .sa_data = @intCast(base + 128),
    };

    const ai_out = @as(*WasiAddrinfo, @ptrFromInt(@as(usize, @intCast(base + 96)) + linear_memory_offset));
    ai_out.* = .{
        .ai_flags = .Passive,
        .ai_family = .INET4,
        .ai_socktype = .Stream,
        .ai_protocol = .TCP,
        ._pad = .{ 0, 0, 0 },
        .ai_addrlen = 0,
        .ai_addr = @intCast(base + 64),
        .ai_canonname = @intCast(base + 160),
        .ai_canonnamelen = 32,
        .ai_next = 0,
    };

    const res_ptr = @as(*u32, @ptrFromInt(@as(usize, @intCast(base + 192)) + linear_memory_offset));
    res_ptr.* = @intCast(base + 96);
    const res_len_ptr = @as(*i32, @ptrFromInt(@as(usize, @intCast(base + 196)) + linear_memory_offset));

    const ret = sock_getaddrinfo(
        base,
        @intCast(node.len + 1),
        base + 16,
        @intCast(service.len + 1),
        base + 32,
        base + 192,
        1,
        base + 196,
    );
    if (@intFromEnum(ret) != 0) {
        log.fatal.printf("sock_getaddrinfo failed: {d}\n", .{@intFromEnum(ret)});
        return false;
    }
    if (res_len_ptr.* != 1) {
        log.fatal.printf("sock_getaddrinfo unexpected res_len: {d}\n", .{res_len_ptr.*});
        return false;
    }

    const sa_data = @as([*]u8, @ptrFromInt(@as(usize, @intCast(base + 128)) + linear_memory_offset));
    if (sa_data[2] != 1 or sa_data[3] != 1 or sa_data[4] != 1 or sa_data[5] != 1) {
        log.fatal.printf("sock_getaddrinfo bad ip: {d}.{d}.{d}.{d}\n", .{ sa_data[2], sa_data[3], sa_data[4], sa_data[5] });
        return false;
    }
    const port = std.mem.readInt(u16, sa_data[0..2], .big);
    if (port != 80) {
        log.fatal.printf("sock_getaddrinfo bad port: {d}\n", .{port});
        return false;
    }
    const addrlen = guest.addrinfoAddrlen(@intCast(base + 96));
    if (addrlen != 6) {
        log.fatal.printf("sock_getaddrinfo bad addrlen: {d}\n", .{addrlen});
        return false;
    }
    log.info.print("getaddrinfo test: sock_getaddrinfo succeeded\n");
    return true;
}

fn testDnsGetAddrInfo() bool {
    @setRuntimeSafety(false);

    const base: i32 = 768;
    const node = "one.one.one.one";

    var node_buf = @as([*]u8, @ptrFromInt(@as(usize, @intCast(base)) + linear_memory_offset));
    @memcpy(node_buf[0..node.len], node);
    node_buf[node.len] = 0;

    var service_buf = @as([*]u8, @ptrFromInt(@as(usize, @intCast(base + 32)) + linear_memory_offset));
    const service = "http";
    @memcpy(service_buf[0..service.len], service);
    service_buf[service.len] = 0;

    const hints = @as(*WasiAddrinfo, @ptrFromInt(@as(usize, @intCast(base + 64)) + linear_memory_offset));
    hints.* = .{
        .ai_flags = .Passive,
        .ai_family = .INET4,
        .ai_socktype = .Stream,
        .ai_protocol = .TCP,
        ._pad = .{ 0, 0, 0 },
        .ai_addrlen = 0,
        .ai_addr = 0,
        .ai_canonname = 0,
        .ai_canonnamelen = 0,
        .ai_next = 0,
    };

    const sockaddr = @as(*WasiSockaddr, @ptrFromInt(@as(usize, @intCast(base + 96)) + linear_memory_offset));
    sockaddr.* = .{
        .family = .INET4,
        .sa_data_len = 26,
        .sa_data = @intCast(base + 160),
    };

    const ai_out = @as(*WasiAddrinfo, @ptrFromInt(@as(usize, @intCast(base + 128)) + linear_memory_offset));
    ai_out.* = .{
        .ai_flags = .Passive,
        .ai_family = .INET4,
        .ai_socktype = .Stream,
        .ai_protocol = .TCP,
        ._pad = .{ 0, 0, 0 },
        .ai_addrlen = 0,
        .ai_addr = @intCast(base + 96),
        .ai_canonname = @intCast(base + 192),
        .ai_canonnamelen = 32,
        .ai_next = 0,
    };

    const res_ptr = @as(*u32, @ptrFromInt(@as(usize, @intCast(base + 224)) + linear_memory_offset));
    res_ptr.* = @intCast(base + 128);
    const res_len_ptr = @as(*i32, @ptrFromInt(@as(usize, @intCast(base + 228)) + linear_memory_offset));

    const ret = sock_getaddrinfo(
        base,
        @intCast(node.len + 1),
        base + 32,
        @intCast(service.len + 1),
        base + 64,
        base + 224,
        1,
        base + 228,
    );
    if (@intFromEnum(ret) != 0) {
        log.fatal.printf("dns getaddrinfo failed: {d}\n", .{@intFromEnum(ret)});
        return false;
    }
    if (res_len_ptr.* != 1) {
        log.fatal.printf("dns getaddrinfo unexpected res_len: {d}\n", .{res_len_ptr.*});
        return false;
    }

    const sa_data = @as([*]u8, @ptrFromInt(@as(usize, @intCast(base + 160)) + linear_memory_offset));
    if (sa_data[2] != 1) {
        log.fatal.printf("dns getaddrinfo bad ip: {d}.{d}.{d}.{d}\n", .{ sa_data[2], sa_data[3], sa_data[4], sa_data[5] });
        return false;
    }
    const port = std.mem.readInt(u16, sa_data[0..2], .big);
    if (port != 80) {
        log.fatal.printf("dns getaddrinfo bad port: {d}\n", .{port});
        return false;
    }
    const addrlen = guest.addrinfoAddrlen(@intCast(base + 128));
    if (addrlen != 6) {
        log.fatal.printf("dns getaddrinfo bad addrlen: {d}\n", .{addrlen});
        return false;
    }
    log.info.print("getaddrinfo test: dns resolution succeeded\n");
    return true;
}

pub fn testHTTPClient() bool {
    @setRuntimeSafety(false);

    log.info.printf("Starting HTTP client request...\n", .{});
    var client = http_client.Client.init();

    // Destination IP in little-endian format:
    // example.com: 104.18.26.120
    // TODO: use DNS to resolve domain names
    var ip = tcpip.IpAddr{ .addr = 0x781a1268 };
    const req = http_client.Request{
        .method = .GET,
        .uri = "/",
        .headers = &.{
            http_client.Header{
                .name = "Host",
                .value = "example.com",
            },
        },
    };
    client.send(&ip, 80, &req) catch {
        log.fatal.printf("HTTP client send failed\n", .{});
        return false;
    };
    log.info.printf("HTTP client send succeeded\n", .{});
    return true;
}

fn openConnectedTestSocket(base: u32) ?i32 {
    @setRuntimeSafety(false);
    const fd_ptr = guest.ptrFromGuest(i32, base);
    fd_ptr.* = -2;
    if (sock_open(.INET4, .Stream, @intCast(base)) != .SUCCESS or fd_ptr.* < 0) {
        return null;
    }
    const fd = fd_ptr.*;

    const ip_addr_off = base + 16;
    const ip = guest.bytesAt(ip_addr_off);
    ip[0] = 1;
    ip[1] = 1;
    ip[2] = 1;
    ip[3] = 1;

    const ip_iovec = guest.ptrFromGuest(IoVec, base + 4);
    ip_iovec.buf = ip_addr_off;
    ip_iovec.buf_len = 4;
    if (sock_connect(fd, @intCast(base + 4), 80) != .SUCCESS) {
        _ = fd_close(fd);
        return null;
    }
    return fd;
}

fn testNonBlockingTxNoStall() bool {
    @setRuntimeSafety(false);

    const base: u32 = 1536;
    const fd = openConnectedTestSocket(base) orelse {
        log.fatal.print("nonblocking tx no-stall: connect failed\n");
        return false;
    };
    defer _ = fd_close(fd);

    if (fd_fdstat_set_flags(fd, FdFlag.NonBlock.toInt()) != .SUCCESS) {
        log.fatal.print("nonblocking tx no-stall: set nonblock failed\n");
        return false;
    }

    const req = "GET / HTTP/1.1\r\nHost: 1.1.1.1\r\nConnection: close\r\n\r\n";
    const req_off = base + 64;
    @memcpy(guest.bytesAt(req_off)[0..req.len], req);
    const send_iovec = guest.ptrFromGuest(IoVec, base + 24);
    send_iovec.buf = req_off;
    send_iovec.buf_len = req.len;
    if (sock_send(fd, base + 24, 1, 0, base + 32) != .SUCCESS) {
        log.fatal.print("nonblocking tx no-stall: sock_send failed\n");
        return false;
    }

    const recv_off = base + 256;
    const recv_iovec = guest.ptrFromGuest(IoVec, base + 40);
    recv_iovec.buf = recv_off;
    recv_iovec.buf_len = 256;

    const deadline = timer.getMonotonicNanoSeconds() + 5_000_000_000;
    while (true) {
        const res = sock_recv(fd, base + 40, 1, 0, base + 48, base + 52);
        if (res == .SUCCESS) {
            const n = guest.ptrFromGuest(u32, base + 48).*;
            const resp = guest.bytesAt(recv_off)[0..n];
            if (n >= 5 and std.mem.eql(u8, resp[0..5], "HTTP/")) {
                _ = sock_shutdown(fd, .BOTH);
                return true;
            }
            log.fatal.printf("nonblocking tx no-stall: unexpected response len={d}\n", .{n});
            return false;
        }
        if (res != .AGAIN) {
            log.fatal.printf("nonblocking tx no-stall: sock_recv failed: {d}\n", .{@intFromEnum(res)});
            return false;
        }
        if (timer.getMonotonicNanoSeconds() >= deadline) {
            log.fatal.print("nonblocking tx no-stall: timed out waiting for response\n");
            return false;
        }
        asm volatile ("pause");
    }
}

fn testPollOneoffTxNoStall() bool {
    @setRuntimeSafety(false);

    const base: u32 = 2560;
    const fd = openConnectedTestSocket(base) orelse {
        log.fatal.print("poll_oneoff tx no-stall: connect failed\n");
        return false;
    };
    defer _ = fd_close(fd);

    const req = "GET / HTTP/1.1\r\nHost: 1.1.1.1\r\nConnection: close\r\n\r\n";
    const req_off = base + 64;
    @memcpy(guest.bytesAt(req_off)[0..req.len], req);
    const send_iovec = guest.ptrFromGuest(IoVec, base + 24);
    send_iovec.buf = req_off;
    send_iovec.buf_len = req.len;
    if (sock_send(fd, base + 24, 1, 0, base + 32) != .SUCCESS) {
        log.fatal.print("poll_oneoff tx no-stall: sock_send failed\n");
        return false;
    }

    const subs_off = base + 256;
    const events_off = base + 512;
    const nevents_off = base + 768;
    const subs = @as([*]types.Subscription, @ptrCast(@alignCast(guest.bytesAt(subs_off))))[0..2];
    subs[0] = .{
        .userdata = 1,
        .content = .{
            .tag = types.EventType.fd_read.toInt(),
            .type = .{ .fd_read = .{ .fd = fd } },
        },
    };
    subs[1] = .{
        .userdata = 2,
        .content = .{
            .tag = types.EventType.clock.toInt(),
            .type = .{ .clock = .{
                .identifier = 1,
                .timeout = 5_000_000_000,
                .precision = 0,
                .flags = 0,
            } },
        },
    };

    if (poll_oneoff(subs_off, events_off, 2, nevents_off) != .SUCCESS) {
        log.fatal.print("poll_oneoff tx no-stall: poll_oneoff failed\n");
        return false;
    }

    const nevents = guest.ptrFromGuest(i32, nevents_off).*;
    const events = @as([*]types.Event, @ptrCast(@alignCast(guest.bytesAt(events_off))))[0..2];
    var got_read = false;
    var i: usize = 0;
    while (i < @as(usize, @intCast(@max(nevents, 0)))) : (i += 1) {
        if (events[i].userdata == 1 and events[i].err == 0) {
            got_read = true;
        }
    }
    if (!got_read) {
        log.fatal.print("poll_oneoff tx no-stall: timed out before fd_read became ready\n");
        return false;
    }

    const recv_off = base + 896;
    const recv_iovec = guest.ptrFromGuest(IoVec, base + 40);
    recv_iovec.buf = recv_off;
    recv_iovec.buf_len = 256;
    if (sock_recv(fd, base + 40, 1, 0, base + 48, base + 52) != .SUCCESS) {
        log.fatal.print("poll_oneoff tx no-stall: sock_recv failed\n");
        return false;
    }
    const n = guest.ptrFromGuest(u32, base + 48).*;
    const resp = guest.bytesAt(recv_off)[0..n];
    if (n < 5 or !std.mem.eql(u8, resp[0..5], "HTTP/")) {
        log.fatal.printf("poll_oneoff tx no-stall: unexpected response len={d}\n", .{n});
        return false;
    }

    _ = sock_shutdown(fd, .BOTH);
    return true;
}

fn testVirtioNetKernelSelfTests() bool {
    if (!net.selfTestRxEndKickEnabledForRuntime()) {
        log.fatal.print("virtio self-test: rx_end_tx_kick_enabled is false\n");
        return false;
    }
    if (!net.selfTestRxEndTxKick()) {
        log.fatal.print("virtio self-test: rx end kick must drain pending notify\n");
        return false;
    }
    if (!net.selfTestRxEndTxKickDisabledLeavesPending()) {
        log.fatal.print("virtio self-test: disabled kick negative control\n");
        return false;
    }
    return true;
}

/// Deferred TX while recv-only (no `poll_oneoff` entry flush). Count every `HTTP/` per chunk:
/// Firecracker/TAP often delivers both pipelined responses in one `sock_recv` buffer.
fn testRxKickFlushesDeferredDuringInboundTraffic() bool {
    @setRuntimeSafety(false);

    const base: u32 = 4096;
    const fd = openConnectedTestSocket(base) orelse {
        log.fatal.print("rx kick e2e: connect failed\n");
        return false;
    };
    defer _ = fd_close(fd);

    if (fd_fdstat_set_flags(fd, FdFlag.NonBlock.toInt()) != .SUCCESS) return false;

    const req1 = "GET / HTTP/1.1\r\nHost: 1.1.1.1\r\nConnection: keep-alive\r\n\r\n";
    const req2 = "GET / HTTP/1.1\r\nHost: 1.1.1.1\r\nConnection: close\r\n\r\n";
    const req_off = base + 64;
    @memcpy(guest.bytesAt(req_off)[0..req1.len], req1);
    var send_iovec = guest.ptrFromGuest(IoVec, base + 24);
    send_iovec.buf = req_off;
    send_iovec.buf_len = req1.len;
    sync.pushcli();
    if (sock_send(fd, base + 24, 1, 0, base + 32) != .SUCCESS) {
        sync.popcli();
        return false;
    }

    net.setTxDefer(true);
    @memcpy(guest.bytesAt(req_off)[0..req2.len], req2);
    send_iovec.buf_len = req2.len;
    if (sock_send(fd, base + 24, 1, 0, base + 32) != .SUCCESS) {
        net.setTxDefer(false);
        sync.popcli();
        return false;
    }
    sync.popcli();

    var http_responses: u32 = 0;
    const recv_off = base + 256;
    var recv_iovec = guest.ptrFromGuest(IoVec, base + 40);
    recv_iovec.buf = recv_off;
    recv_iovec.buf_len = 512;
    const deadline = timer.getMonotonicNanoSeconds() + 5_000_000_000;
    while (timer.getMonotonicNanoSeconds() < deadline) {
        const res = sock_recv(fd, base + 40, 1, 0, base + 48, base + 52);
        if (res == .SUCCESS) {
            const n = guest.ptrFromGuest(u32, base + 48).*;
            const resp = guest.bytesAt(recv_off)[0..n];
            var scan = resp;
            while (std.mem.indexOf(u8, scan, "HTTP/")) |idx| {
                http_responses += 1;
                scan = scan[idx + 5 ..];
            }
            if (http_responses >= 2) {
                _ = sock_shutdown(fd, .BOTH);
                return true;
            }
            continue;
        }
        if (res != .AGAIN) return false;
        asm volatile ("pause");
    }
    log.fatal.printf("rx kick e2e: need 2 HTTP responses, saw {d}\n", .{http_responses});
    return false;
}

fn testDeferredTxFlushOnPollEntry() bool {
    @setRuntimeSafety(false);

    const base: u32 = 4608;
    const fd = openConnectedTestSocket(base) orelse return false;
    defer _ = fd_close(fd);

    net.setTxDefer(true);
    const req = "GET / HTTP/1.1\r\nHost: 1.1.1.1\r\nConnection: close\r\n\r\n";
    const req_off = base + 64;
    @memcpy(guest.bytesAt(req_off)[0..req.len], req);
    const send_iovec = guest.ptrFromGuest(IoVec, base + 24);
    send_iovec.buf = req_off;
    send_iovec.buf_len = req.len;
    if (sock_send(fd, base + 24, 1, 0, base + 32) != .SUCCESS) return false;

    const subs = @as([*]types.Subscription, @ptrCast(@alignCast(guest.bytesAt(base + 256))))[0..1];
    subs[0] = .{
        .userdata = 1,
        .content = .{ .tag = types.EventType.fd_read.toInt(), .type = .{ .fd_read = .{ .fd = fd } } },
    };
    if (poll_oneoff(base + 256, base + 512, 1, base + 768) != .SUCCESS) return false;

    const recv_off = base + 896;
    const recv_iovec = guest.ptrFromGuest(IoVec, base + 40);
    recv_iovec.buf = recv_off;
    recv_iovec.buf_len = 256;
    if (sock_recv(fd, base + 40, 1, 0, base + 48, base + 52) != .SUCCESS) return false;
    const n = guest.ptrFromGuest(u32, base + 48).*;
    if (n < 5 or !std.mem.eql(u8, guest.bytesAt(recv_off)[0..5], "HTTP/")) {
        log.fatal.print("deferred poll entry: no HTTP response\n");
        return false;
    }
    _ = sock_shutdown(fd, .BOTH);
    return true;
}

fn testPlanCMultiSocketDeferLatch() bool {
    @setRuntimeSafety(false);

    const base: u32 = 5120;
    const connect_at = struct {
        fn connect(sub: u32) ?i32 {
            const fd_ptr = guest.ptrFromGuest(i32, base + sub);
            fd_ptr.* = -2;
            if (sock_open(.INET4, .Stream, @intCast(base + sub)) != .SUCCESS or fd_ptr.* < 0) return null;
            const ip = guest.bytesAt(base + sub + 16);
            @memcpy(ip[0..4], &[_]u8{ 1, 1, 1, 1 });
            const iov = guest.ptrFromGuest(IoVec, base + sub + 4);
            iov.buf = base + sub + 16;
            iov.buf_len = 4;
            if (sock_connect(fd_ptr.*, @intCast(base + sub + 4), 80) != .SUCCESS) return null;
            return fd_ptr.*;
        }
    }.connect;

    const fd1 = connect_at(0) orelse return false;
    const fd2 = connect_at(32) orelse return false;
    defer {
        _ = fd_close(fd1);
        _ = fd_close(fd2);
    }

    const req = "GET / HTTP/1.1\r\nHost: 1.1.1.1\r\nConnection: close\r\n\r\n";
    const req_off = base + 128;
    @memcpy(guest.bytesAt(req_off)[0..req.len], req);
    const send_iov = guest.ptrFromGuest(IoVec, base + 96);
    send_iov.buf = req_off;
    send_iov.buf_len = req.len;
    if (sock_send(fd1, base + 96, 1, 0, base + 104) != .SUCCESS) return false;
    if (sock_send(fd2, base + 96, 1, 0, base + 112) != .SUCCESS) return false;

    const subs = @as([*]types.Subscription, @ptrCast(@alignCast(guest.bytesAt(base + 256))))[0..2];
    subs[0] = .{ .userdata = 1, .content = .{ .tag = types.EventType.fd_read.toInt(), .type = .{ .fd_read = .{ .fd = fd1 } } } };
    subs[1] = .{ .userdata = 2, .content = .{ .tag = types.EventType.fd_read.toInt(), .type = .{ .fd_read = .{ .fd = fd2 } } } };

    const deadline = timer.getMonotonicNanoSeconds() + 5_000_000_000;
    while (timer.getMonotonicNanoSeconds() < deadline) {
        if (poll_oneoff(base + 256, base + 512, 2, base + 768) != .SUCCESS) return false;
        if (guest.ptrFromGuest(i32, base + 768).* >= 2 and net.isTxDeferred()) return true;
        const roff = base + 896;
        const riov = guest.ptrFromGuest(IoVec, base + 64);
        riov.buf = roff;
        riov.buf_len = 256;
        _ = sock_recv(fd1, base + 64, 1, 0, base + 72, base + 80);
        _ = sock_recv(fd2, base + 64, 1, 0, base + 72, base + 84);
    }
    log.fatal.print("plan-c: multi-socket poll did not set tx_deferred\n");
    return false;
}
