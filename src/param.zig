const std = @import("std");
const log = @import("log.zig");
const Ip4Address = std.os.linux.sockaddr;

// Firecracker announces up to 19 devices.
pub const MAX_VIRTIO_MMIO_DEVICES = 32;

// virtio_mmio.device=<size>@<baseaddr>:<irq>
pub const VirtioMmioDevice = struct {
    base: u64,
    size: u64,
    irq: u8,
};

const Params = struct {
    addr: ?u32 = null,
    subnetmask: ?u32 = null,
    gateway: ?u32 = null,
    dns: u32 = defaultDns(),
    /// Unix epoch seconds for REALTIME clock fallback when CMOS RTC is unavailable.
    epoch: ?u64 = null,
    /// virtio-mmio devices given by the hypervisor (e.g. Firecracker).
    virtio_mmio_devices: [MAX_VIRTIO_MMIO_DEVICES]VirtioMmioDevice = undefined,
    num_virtio_mmio_devices: usize = 0,
    /// virtio_mmio.device parameters that were invalid or over the limit. Ignored like Linux does.
    num_ignored_virtio_mmio_devices: usize = 0,

    pub fn virtioMmioDevices(self: *const Params) []const VirtioMmioDevice {
        return self.virtio_mmio_devices[0..self.num_virtio_mmio_devices];
    }

    pub fn isNetworkEnabled(self: Params) bool {
        return self.addr != null and self.subnetmask != null and self.gateway != null;
    }
};

fn defaultDns() u32 {
    // QEMU user networking default DNS server
    return parseIp4Address("10.0.2.3") orelse 0x0300020a;
}

pub var params = Params{};

// TODO: Add tests
pub fn parseFromArgs(args: []const u8) void {
    var after_separator = false;
    var params_itr = std.mem.splitScalar(u8, args, ' ');
    while (params_itr.next()) |part| {
        if (part.len == 0) continue;
        if (std.mem.eql(u8, part, "--")) {
            after_separator = true;
            continue;
        }
        if (after_separator) continue;

        var kv = std.mem.splitScalar(u8, part, '=');

        const k = kv.next() orelse continue;
        const v = kv.next() orelse continue;

        if (std.mem.eql(u8, k, "ip")) {
            parseIp(v);
        } else if (std.mem.eql(u8, k, "gateway")) {
            params.gateway = parseIp4Address(v) orelse {
                @panic("invalid ip format");
            };
        } else if (std.mem.eql(u8, k, "dns")) {
            params.dns = parseIp4Address(v) orelse {
                @panic("invalid ip format");
            };
        } else if (std.mem.eql(u8, k, "epoch")) {
            params.epoch = std.fmt.parseInt(u64, v, 10) catch {
                @panic("invalid epoch format");
            };
        } else if (std.mem.eql(u8, k, "virtio_mmio.device")) {
            const dev = parseVirtioMmioDevice(v);
            if (dev == null or params.num_virtio_mmio_devices >= MAX_VIRTIO_MMIO_DEVICES) {
                params.num_ignored_virtio_mmio_devices += 1;
                continue;
            }
            params.virtio_mmio_devices[params.num_virtio_mmio_devices] = dev.?;
            params.num_virtio_mmio_devices += 1;
        } else {
            continue;
        }
    }
}

// Parse <size>@<baseaddr>:<irq>[:<id>], which is the same format as Linux.
// e.g. 4K@0xc0001000:6
fn parseVirtioMmioDevice(str: []const u8) ?VirtioMmioDevice {
    var size_and_rest = std.mem.splitScalar(u8, str, '@');
    const size_str = size_and_rest.next() orelse return null;
    const rest = size_and_rest.next() orelse return null;
    if (size_and_rest.next() != null) return null;

    var fields = std.mem.splitScalar(u8, rest, ':');
    const base_str = fields.next() orelse return null;
    const irq_str = fields.next() orelse return null;
    if (fields.next()) |id_str| {
        _ = std.fmt.parseInt(i32, id_str, 10) catch return null;
    }
    if (fields.next() != null) return null;

    const irq = std.fmt.parseInt(u8, irq_str, 0) catch return null;
    if (irq == 0) return null;

    return VirtioMmioDevice{
        .size = parseSize(size_str) orelse return null,
        .base = std.fmt.parseInt(u64, base_str, 0) catch return null,
        .irq = irq,
    };
}

// Parse a number with an optional K, M or G suffix.
fn parseSize(str: []const u8) ?u64 {
    if (str.len == 0) return null;

    const shift: u6 = switch (str[str.len - 1]) {
        'K', 'k' => 10,
        'M', 'm' => 20,
        'G', 'g' => 30,
        else => 0,
    };
    const digits = if (shift == 0) str else str[0 .. str.len - 1];
    const value = std.fmt.parseInt(u64, digits, 0) catch return null;
    return std.math.shlExact(u64, value, shift) catch null;
}

fn parseIp(ip_str: []const u8) void {
    var parts = std.mem.splitScalar(u8, ip_str, '/');
    const ip = parts.next() orelse @panic("invalid ip format");
    const subnet = parts.next() orelse @panic("invalid ip format");
    if (parts.next()) |_| {
        @panic("invalid ip format");
    }

    params.addr = parseIp4Address(ip) orelse {
        @panic("invalid ip format");
    };

    var subnetmask: u32 = 0;
    const subnet_num = std.fmt.parseInt(u32, subnet, 10) catch {
        @panic("invalid subnet format");
    };
    if (subnet_num > 32) {
        @panic("invalid subnet format");
    }
    for (0..subnet_num) |i| {
        subnetmask |= @as(u32, 1) << @as(u5, @intCast(31 - i));
    }
    params.subnetmask = subnetmask;
}

// This function is a copy of std.net.Ip4Address.parse
fn parseIp4Address(buf: []const u8) ?u32 {
    var result: u32 = 0;
    const out_ptr = std.mem.asBytes(&result);

    var x: u8 = 0;
    var index: u8 = 0;
    var saw_any_digits = false;
    var has_zero_prefix = false;
    for (buf) |c| {
        if (c == '.') {
            if (!saw_any_digits) {
                return null; // invalid character
            }
            if (index == 3) {
                return null; // invalid end
            }
            out_ptr[index] = x;
            index += 1;
            x = 0;
            saw_any_digits = false;
            has_zero_prefix = false;
        } else if (c >= '0' and c <= '9') {
            if (c == '0' and !saw_any_digits) {
                has_zero_prefix = true;
            } else if (has_zero_prefix) {
                return null; // non canonical
            }
            saw_any_digits = true;
            x = std.math.mul(u8, x, 10) catch {
                return null; // overflow
            };
            x = std.math.add(u8, x, c - '0') catch {
                return null; // overflow
            };
        } else {
            return null; // invalid character
        }
    }
    if (index == 3 and saw_any_digits) {
        out_ptr[index] = x;
        return result;
    }

    return null; // incomplete
}
