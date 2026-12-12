// Discovery of virtio devices on the virtio-mmio transport.
//
// On x86 there is no standard way to enumerate virtio-mmio devices, so the hypervisor
// (e.g. Firecracker) tells their locations with the Linux kernel parameter:
//   virtio_mmio.device=<size>@<baseaddr>:<irq>
//
// Virtio Over MMIO: https://docs.oasis-open.org/virtio/virtio/v1.2/csd01/virtio-v1.2-csd01.html#x1-1650002

const ioapic = @import("../../ioapic.zig");
const log = @import("../../log.zig");
const param = @import("../../param.zig");

// MMIO Device Register Layout
pub const Reg = struct {
    pub const MAGIC_VALUE = 0x000;
    pub const VERSION = 0x004;
    pub const DEVICE_ID = 0x008;
    pub const VENDOR_ID = 0x00c;
    pub const DEVICE_FEATURES = 0x010;
    pub const DEVICE_FEATURES_SEL = 0x014;
    pub const DRIVER_FEATURES = 0x020;
    pub const DRIVER_FEATURES_SEL = 0x024;
    pub const QUEUE_SEL = 0x030;
    pub const QUEUE_NUM_MAX = 0x034;
    pub const QUEUE_NUM = 0x038;
    pub const QUEUE_READY = 0x044;
    pub const QUEUE_NOTIFY = 0x050;
    pub const INTERRUPT_STATUS = 0x060;
    pub const INTERRUPT_ACK = 0x064;
    pub const STATUS = 0x070;
    pub const QUEUE_DESC_LOW = 0x080;
    pub const QUEUE_DESC_HIGH = 0x084;
    pub const QUEUE_DRIVER_LOW = 0x090;
    pub const QUEUE_DRIVER_HIGH = 0x094;
    pub const QUEUE_DEVICE_LOW = 0x0a0;
    pub const QUEUE_DEVICE_HIGH = 0x0a4;
    pub const CONFIG = 0x100;
};

const MAGIC_VALUE: u32 = 0x74726976; // "virt"
const VERSION: u32 = 2; // the legacy interface (version 1) is not supported

// The size of the registers before the device-specific configuration space.
const MIN_REGION_SIZE = Reg.CONFIG;

pub const DEVICE_ID_NET: u32 = 1;

pub const Device = struct {
    base: usize,
    size: usize,
    irq: u8,
    device_id: u32,
};

pub var devices: [param.MAX_VIRTIO_MMIO_DEVICES]?Device = @splat(null);

fn read(base: usize, offset: usize) u32 {
    return @as(*volatile u32, @ptrFromInt(base + offset)).*;
}

// Probe the devices specified by the kernel parameters.
pub fn init() void {
    if (param.params.num_ignored_virtio_mmio_devices > 0) {
        log.warn.printf("virtio-mmio: ignored {d} invalid or extra virtio_mmio.device parameters\n", .{param.params.num_ignored_virtio_mmio_devices});
    }

    var num_devices: usize = 0;
    for (param.params.virtioMmioDevices()) |p| {
        // The boot page table covers only the first 4GiB.
        const in_mapped_memory = p.base < 0x1_0000_0000 and p.size <= 0x1_0000_0000 - p.base;
        if (p.base == 0 or p.size < MIN_REGION_SIZE or p.base % 4 != 0 or !in_mapped_memory) {
            log.warn.printf("virtio-mmio: invalid region: base=0x{x}, size=0x{x}\n", .{ p.base, p.size });
            continue;
        }
        if (p.irq > ioapic.maxIrq()) {
            log.warn.printf("virtio-mmio: irq {d} is not on the IOAPIC\n", .{p.irq});
            continue;
        }

        const base = @as(usize, @intCast(p.base));
        if (read(base, Reg.MAGIC_VALUE) != MAGIC_VALUE) {
            log.warn.printf("virtio-mmio: no device at 0x{x}\n", .{base});
            continue;
        }

        const version = read(base, Reg.VERSION);
        if (version != VERSION) {
            log.warn.printf("virtio-mmio: unsupported version {d} at 0x{x}\n", .{ version, base });
            continue;
        }

        // Device ID 0 is a placeholder with no function.
        const device_id = read(base, Reg.DEVICE_ID);
        if (device_id == 0) {
            continue;
        }

        log.info.printf("virtio-mmio: found device at 0x{x}, irq {d}, device id {d}\n", .{ base, p.irq, device_id });
        devices[num_devices] = Device{ .base = base, .size = @intCast(p.size), .irq = p.irq, .device_id = device_id };
        num_devices += 1;
    }
}

pub fn find(device_id: u32) ?Device {
    for (devices) |d| {
        const dev = d orelse continue;
        if (dev.device_id == device_id) {
            return dev;
        }
    }
    return null;
}
