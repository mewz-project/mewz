const std = @import("std");
const ioapic = @import("../../ioapic.zig");
const log = @import("../../log.zig");
const mem = @import("../../mem.zig");
const mmio = @import("mmio.zig");
const pci = @import("../../pci.zig");

const Allocator = std.mem.Allocator;

const VIRTIO_PCI_CAP_COMMON_CFG: u8 = 1;
const VIRTIO_PCI_CAP_NOTIFY_CFG: u8 = 2;
const VIRTIO_PCI_CAP_ISR_CFG: u8 = 3;
const VIRTIO_PCI_CAP_DEVICE_CFG: u8 = 4;

pub const VIRTIO_F_RING_EVENT_IDX: u64 = 1 << 29;
pub const VIRTIO_F_VERSION_1: u64 = 1 << 32;
pub const VIRTQ_USED_F_NO_NOTIFY: u16 = 1;
pub const VIRTQ_AVAIL_F_NO_INTERRUPT: u16 = 1;

fn vringNeedEvent(event_idx: u16, new_idx: u16, old_idx: u16) bool {
    return (new_idx -% event_idx -% 1) < (new_idx -% old_idx);
}

const Error = std.mem.Allocator.Error;
const SetupError = Error || error{QueueUnavailable};

pub const IsrStatus = enum(u32) {
    QUEUE = 0x1,
    CONFIG = 0x2,
    // Both bits can be set at the same time.
    _,

    const Self = @This();

    pub fn isQueue(self: Self) bool {
        return @intFromEnum(self) & @intFromEnum(Self.QUEUE) != 0;
    }
};

pub fn Virtio(comptime DeviceConfigType: type) type {
    return struct {
        transport: Transport,
        virtqueues: []Virtqueue,

        pub const Transport = VirtioTransport(DeviceConfigType);

        const Self = @This();

        pub fn new(virtio_transport: Transport, required_features: u64, optional_features: u64, queue_num: u32, allocator: Allocator) SetupError!Self {
            var transport = virtio_transport;

            transport.setStatus(DeviceStatus.RESET.toInt());
            while (transport.status() != DeviceStatus.RESET.toInt()) {
                std.atomic.spinLoopHint();
            }
            transport.setStatus(transport.status() | DeviceStatus.ACKNOWLEDGE.toInt());
            transport.setStatus(transport.status() | DeviceStatus.DRIVER.toInt());

            const device_features = transport.deviceFeatures();
            if ((device_features & required_features) != required_features) {
                @panic("virtio device does not support required features");
            }
            const accepted_features = required_features | (device_features & optional_features);
            transport.setDriverFeatures(accepted_features);

            transport.setStatus(transport.status() | DeviceStatus.FEATURES_OK.toInt());
            if ((transport.status() & DeviceStatus.FEATURES_OK.toInt()) == 0) {
                @panic("virtio device failed to set FEATURES_OK");
            }

            const use_event_idx = (accepted_features & VIRTIO_F_RING_EVENT_IDX) != 0;

            const virtqueues = try allocator.alloc(Virtqueue, queue_num);
            for (0..queue_num) |i| {
                const queue_index = @as(u16, @intCast(i));
                const queue_size = transport.queueMaxSize(queue_index);
                if (queue_size == 0) {
                    return error.QueueUnavailable;
                }
                const notify_addr = transport.queueNotifyAddr(queue_index);
                const virtqueue = try Virtqueue.new(queue_index, queue_size, notify_addr, use_event_idx, allocator);
                transport.setupQueue(
                    queue_index,
                    queue_size,
                    @as(u64, @intFromPtr(virtqueue.desc)),
                    @as(u64, @intCast(virtqueue.avail.addr())),
                    @as(u64, @intCast(virtqueue.used.addr())),
                );
                virtqueues[i] = virtqueue;
            }

            ioapic.ioapicenable(transport.irq(), 0);

            transport.setStatus(transport.status() | DeviceStatus.DRIVER_OK.toInt());

            return Self{
                .transport = transport,
                .virtqueues = virtqueues,
            };
        }
    };
}

pub const Virtqueue = struct {
    desc: [*]volatile VirtqDesc,
    avail: AvailRing,
    used: UsedRing,

    index: u16,
    num_descs: u16,
    num_free_descs: u16,
    avail_idx_shadow: u16 = 0,
    last_notified_avail_idx: u16 = 0,
    notify_addr: usize,
    event_idx: bool = false,
    last_used_idx: u16,
    free_desc_head_idx: u16,

    const Self = @This();

    pub fn pendingNotifyCount(self: *const Self) u16 {
        return self.avail_idx_shadow -% self.last_notified_avail_idx;
    }

    fn new(index: u16, queue_size: u16, notify_addr: usize, event_idx: bool, allocator: Allocator) Error!Self {
        const desc_slice = try allocator.alignedAlloc(VirtqDesc, std.mem.Alignment.fromByteUnits(16), queue_size * @sizeOf(VirtqDesc));
        @memset(desc_slice, VirtqDesc{ .addr = 0, .len = 0, .flags = 0, .next = 0 });
        const desc = @as([*]volatile VirtqDesc, @ptrCast(desc_slice));
        for (0..queue_size) |i| {
            desc[i].next = if (i == queue_size - 1) 0 else @as(u16, @intCast(i + 1));
        }

        const avail = try AvailRing.new(queue_size, allocator);
        const used = try UsedRing.new(queue_size, allocator);

        return Self{
            .desc = desc,
            .avail = avail,
            .used = used,
            .index = index,
            .num_descs = queue_size,
            .num_free_descs = queue_size,
            .notify_addr = notify_addr,
            .event_idx = event_idx,
            .last_used_idx = 0,
            .free_desc_head_idx = 0,
        };
    }

    pub fn enqueue(self: *Self, chain: []const VirtqDescBuffer) void {
        if (self.num_free_descs < chain.len) {
            while (true) {
                const used_chain = self.popUsed(null) catch @panic("failed to pop used desc");
                if (used_chain == null) {
                    break;
                }
            }
        }

        if (self.num_descs < chain.len) {
            @panic("not enough descs");
        }

        const head_idx = self.free_desc_head_idx;
        var desc_idx = head_idx;
        for (chain, 0..) |desc_buf, i| {
            var desc: *volatile VirtqDesc = &self.desc[desc_idx];
            switch (desc_buf.type) {
                VirtqDescBufferType.ReadonlyFromDevice => {
                    desc.*.addr = desc_buf.addr;
                    desc.*.len = desc_buf.len;
                    desc.*.flags = 0;
                },
                VirtqDescBufferType.WritableFromDevice => {
                    desc.*.addr = desc_buf.addr;
                    desc.*.len = desc_buf.len;
                    desc.*.flags = @intFromEnum(VirtqDescFlag.WRITE);
                },
            }

            if (i == chain.len - 1) {
                self.free_desc_head_idx = desc.next;
                desc.next = 0;
                desc.flags &= ~@intFromEnum(VirtqDescFlag.NEXT);
            } else {
                desc.flags |= @intFromEnum(VirtqDescFlag.NEXT);
                desc_idx = desc.next;
            }
        }

        self.num_free_descs -= @as(u16, @intCast(chain.len));

        self.avail.ring()[self.avail_idx_shadow % self.num_descs] = head_idx;
        asm volatile ("" ::: .{ .memory = true });
        self.avail_idx_shadow +%= 1;
        self.avail.idx().* = self.avail_idx_shadow;
    }

    // Return the descriptor chain specified by used ring,
    // but null if there is no used descriptor.
    // And prepend the descriptors to the free descriptor list.
    pub fn popUsed(self: *Self, allocator: ?Allocator) Error!?UsedRing.Chain {
        if (self.used.idx().* == self.last_used_idx) {
            return null;
        }
        defer self.last_used_idx +%= 1;

        const used_idx = (self.last_used_idx % self.num_descs);
        const used_elem = self.used.ring()[used_idx];

        var num_descs: u16 = 0;
        var desc_idx = used_elem.id;
        while (true) {
            const desc = &self.desc[desc_idx];
            num_descs += 1;
            if (!desc.hasNext()) {
                desc.*.next = self.free_desc_head_idx;
                self.num_free_descs += num_descs;
                self.free_desc_head_idx = @as(u16, @intCast(used_elem.id));
                break;
            }
            desc_idx = desc.next;
        }

        if (allocator == null) {
            return UsedRing.Chain{
                .desc_list = null,
                .total_len = used_elem.len,
            };
        }

        const desc_list = try allocator.?.alloc(VirtqDescBuffer, num_descs);

        // retrive buffer from descriptor chain
        desc_idx = @as(u16, @intCast(used_elem.id));
        for (desc_list) |*desc_buf| {
            const desc: *volatile VirtqDesc = &self.desc[desc_idx];
            desc_buf.*.addr = desc.*.addr;
            desc_buf.*.len = desc.*.len;
            desc_buf.*.type = if (desc.*.flags & @intFromEnum(VirtqDescFlag.WRITE) != 0)
                VirtqDescBufferType.WritableFromDevice
            else
                VirtqDescBufferType.ReadonlyFromDevice;

            if (!desc.hasNext()) {
                break;
            }

            desc_idx = desc.next;
        }

        return UsedRing.Chain{
            .desc_list = desc_list,
            .total_len = used_elem.len,
        };
    }

    pub fn popUsedOne(self: *Self) ?UsedRing.UsedRingEntry {
        if (self.used.idx().* == self.last_used_idx) {
            return null;
        }

        const used_idx = (self.last_used_idx % self.num_descs);
        const used_elem = self.used.ring()[used_idx];
        self.last_used_idx +%= 1;

        const desc_idx = used_elem.id;
        const desc: *volatile VirtqDesc = &self.desc[desc_idx];

        if (desc.hasNext()) {
            @panic("popUsedOne: descriptor is chained, which is not expected");
        }

        desc.*.next = self.free_desc_head_idx;
        self.num_free_descs += 1;
        self.free_desc_head_idx = @as(u16, @intCast(used_elem.id));

        return used_elem;
    }

    // retrieveFromUsedDesc retrieves the data from the used descriptor chain
    pub fn retrieveFromUsedDesc(self: *Self, chain: UsedRing.Chain, allocator: Allocator) Error![]u8 {
        _ = self;
        const total_len = chain.total_len;
        const total_buf = try allocator.alloc(u8, total_len);

        var offset: usize = 0;
        var remaining_len = total_len;
        for (chain.desc_list.?, 0..) |desc_buf, i| {
            const buf = @as([*]u8, @ptrFromInt(@as(usize, @intCast(desc_buf.addr))));

            // the last buffer's length may be less than desc_buf.len
            if (i == chain.desc_list.?.len - 1) {
                @memcpy(total_buf[offset..], buf[0..remaining_len]);
                break;
            }

            @memcpy(total_buf[offset..], buf[0..desc_buf.len]);
            offset += desc_buf.len;
            remaining_len -= desc_buf.len;
        }

        return total_buf;
    }
};

pub const VirtqDescFlag = enum(u16) {
    NEXT = 1,
    WRITE = 2,
    INDIRECT = 4,
};

pub const VirtqDesc = bitpack struct {
    addr: u64,
    len: u32,
    flags: u16,
    next: u16,

    const Self = @This();

    fn hasNext(self: *const volatile Self) bool {
        return (self.flags & @intFromEnum(VirtqDescFlag.NEXT)) != 0;
    }
};

pub const AvailRing = struct {
    // flags: u16,
    // idx: u16,
    // ring: [QUEUE_SIZE]u16,
    // used_event: u16,
    data: []u8,
    queue_size: u16,

    const Self = @This();

    fn new(queue_size: u16, allocator: Allocator) Error!Self {
        const size = @sizeOf(u16) * queue_size + @sizeOf(u16) * 3;
        const data = allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), size) catch |err| {
            log.fatal.printf("failed to allocate avail ring: {}\n", .{err});
            return err;
        };
        @memset(data, 0);
        return Self{
            .data = data,
            .queue_size = queue_size,
        };
    }

    fn addr(self: Self) usize {
        return @intFromPtr(self.data.ptr);
    }

    pub fn flags(self: Self) *volatile u16 {
        const offset = 0;
        return @as(*volatile u16, @ptrCast(@alignCast(&self.data[offset])));
    }

    pub fn idx(self: Self) *volatile u16 {
        const offset = @sizeOf(u16);
        return @as(*volatile u16, @ptrCast(@alignCast(&self.data[offset])));
    }

    pub fn ring(self: Self) []volatile u16 {
        const offset = 2 * @sizeOf(u16);
        return @as([*]volatile u16, @ptrCast(@alignCast(&self.data[offset])))[0..self.queue_size];
    }

    pub fn used_event(self: Self) *volatile u16 {
        const offset = 2 * @sizeOf(u16) + @sizeOf(u16) * self.queue_size;
        return @as(*volatile u16, @ptrCast(@alignCast(&self.data[offset])));
    }
};

pub const UsedRing = struct {
    const UsedRingEntry = bitpack struct {
        id: u32,
        len: u32,
    };

    // flags: u16,
    // idx: u16,
    // ring: [QUEUE_SIZE]UsedRingEntry,
    // avail_event: u16,

    data: []u8,
    queue_size: u16,

    const Self = @This();

    fn new(queue_size: u16, allocator: Allocator) Error!Self {
        const size = @sizeOf(UsedRingEntry) * queue_size + @sizeOf(u16) * 3;
        const data = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(4), size);
        @memset(data, 0);
        return Self{
            .data = data,
            .queue_size = queue_size,
        };
    }

    fn addr(self: Self) usize {
        return @intFromPtr(self.data.ptr);
    }

    pub fn flags(self: Self) *volatile u16 {
        const offset = 0;
        return @as(*volatile u16, @ptrCast(@alignCast(&self.data[offset])));
    }

    pub fn idx(self: Self) *volatile u16 {
        const offset = @sizeOf(u16);
        return @as(*volatile u16, @ptrCast(@alignCast(&self.data[offset])));
    }

    pub fn ring(self: Self) []volatile UsedRingEntry {
        @setRuntimeSafety(false);
        const offset = 2 * @sizeOf(u16);
        return @as([*]volatile UsedRingEntry, @ptrCast(@alignCast(&self.data[offset])))[0..self.queue_size];
    }

    pub fn avail_event(self: Self) *volatile u16 {
        const offset = 2 * @sizeOf(u16) + @sizeOf(UsedRingEntry) * self.queue_size;
        return @as(*volatile u16, @ptrCast(@alignCast(&self.data[offset])));
    }

    const Chain = struct {
        desc_list: ?[]VirtqDescBuffer,
        total_len: u32,

        const Self = @This();
    };
};

pub const VirtqDescBufferType = enum {
    ReadonlyFromDevice,
    WritableFromDevice,
};
pub const VirtqDescBuffer = struct {
    addr: u64,
    len: u32,
    type: VirtqDescBufferType,
};

pub const DeviceStatus = enum(u8) {
    RESET = 0,
    ACKNOWLEDGE = 1,
    DRIVER = 2,
    FAILED = 128,
    FEATURES_OK = 8,
    DRIVER_OK = 4,
    DEVICE_NEEDS_RESET = 64,

    const Self = @This();

    fn toInt(self: Self) u8 {
        return @intFromEnum(self);
    }
};

pub const VirtioCommonConfig = extern struct {
    device_feature_select: u32,
    device_feature: u32,
    driver_feature_select: u32,
    driver_feature: u32,
    config_msix_vector: u16,
    num_queues: u16,
    device_status: u8,
    config_generation: u8,
    queue_select: u16,
    queue_size: u16,
    queue_msix_vector: u16,
    queue_enable: u16,
    queue_notify_off: u16,
    queue_desc: u64,
    queue_driver: u64,
    queue_device: u64,
    queue_notify_data: u16,
    queue_reset: u16,
};

pub fn VirtioTransport(comptime DeviceConfigType: type) type {
    return union(enum) {
        pci: VirtioPciTransport(DeviceConfigType),
        mmio: VirtioMmioTransport(DeviceConfigType),

        const Self = @This();

        pub fn deviceConfig(self: *const Self) *volatile DeviceConfigType {
            return switch (self.*) {
                inline else => |*t| t.deviceConfig(),
            };
        }

        pub fn irq(self: *const Self) u8 {
            return switch (self.*) {
                inline else => |*t| t.irq(),
            };
        }

        pub fn status(self: *Self) u8 {
            return switch (self.*) {
                inline else => |*t| t.status(),
            };
        }

        pub fn setStatus(self: *Self, value: u8) void {
            switch (self.*) {
                inline else => |*t| t.setStatus(value),
            }
        }

        pub fn deviceFeatures(self: *Self) u64 {
            return switch (self.*) {
                inline else => |*t| t.deviceFeatures(),
            };
        }

        pub fn setDriverFeatures(self: *Self, value: u64) void {
            switch (self.*) {
                inline else => |*t| t.setDriverFeatures(value),
            }
        }

        pub fn queueMaxSize(self: *Self, queue_index: u16) u16 {
            return switch (self.*) {
                inline else => |*t| t.queueMaxSize(queue_index),
            };
        }

        pub fn setupQueue(self: *Self, queue_index: u16, queue_size: u16, desc: u64, driver: u64, device: u64) void {
            switch (self.*) {
                inline else => |*t| t.setupQueue(queue_index, queue_size, desc, driver, device),
            }
        }

        pub fn queueNotifyAddr(self: *Self, queue_index: u16) usize {
            return switch (self.*) {
                inline else => |*t| t.queueNotifyAddr(queue_index),
            };
        }

        pub fn notifyQueue(self: *Self, virtq: *Virtqueue) void {
            switch (self.*) {
                inline else => |*t| t.notifyQueue(virtq),
            }
        }

        pub fn ackInterrupt(self: *Self) ?IsrStatus {
            return switch (self.*) {
                inline else => |*t| t.ackInterrupt(),
            };
        }
    };
}

// Virtio Over MMIO: https://docs.oasis-open.org/virtio/virtio/v1.2/csd01/virtio-v1.2-csd01.html#x1-1650002
pub fn VirtioMmioTransport(comptime DeviceConfigType: type) type {
    return struct {
        base: usize,
        irq_line: u8,

        const Self = @This();
        const Reg = mmio.Reg;

        pub fn new(dev: *const mmio.Device) ?Self {
            if (dev.size < Reg.CONFIG + @sizeOf(DeviceConfigType)) {
                log.warn.printf("virtio-mmio: region at 0x{x} is too small for the device config\n", .{dev.base});
                return null;
            }
            return Self{
                .base = dev.base,
                .irq_line = dev.irq,
            };
        }

        // The registers must be accessed with 32-bit wide reads and writes.
        fn read(self: *const Self, offset: usize) u32 {
            return @as(*volatile u32, @ptrFromInt(self.base + offset)).*;
        }

        fn write(self: *const Self, offset: usize, value: u32) void {
            @as(*volatile u32, @ptrFromInt(self.base + offset)).* = value;
        }

        pub fn deviceConfig(self: *const Self) *volatile DeviceConfigType {
            return @as(*volatile DeviceConfigType, @ptrFromInt(self.base + Reg.CONFIG));
        }

        pub fn irq(self: *const Self) u8 {
            return self.irq_line;
        }

        pub fn status(self: *Self) u8 {
            return @as(u8, @truncate(self.read(Reg.STATUS)));
        }

        pub fn setStatus(self: *Self, value: u8) void {
            self.write(Reg.STATUS, value);
        }

        pub fn deviceFeatures(self: *Self) u64 {
            var value: u64 = 0;
            self.write(Reg.DEVICE_FEATURES_SEL, 0);
            value |= @as(u64, self.read(Reg.DEVICE_FEATURES));
            self.write(Reg.DEVICE_FEATURES_SEL, 1);
            value |= @as(u64, self.read(Reg.DEVICE_FEATURES)) << 32;
            return value;
        }

        pub fn setDriverFeatures(self: *Self, value: u64) void {
            self.write(Reg.DRIVER_FEATURES_SEL, 0);
            self.write(Reg.DRIVER_FEATURES, @as(u32, @truncate(value)));
            self.write(Reg.DRIVER_FEATURES_SEL, 1);
            self.write(Reg.DRIVER_FEATURES, @as(u32, @truncate(value >> 32)));
        }

        pub fn queueMaxSize(self: *Self, queue_index: u16) u16 {
            self.write(Reg.QUEUE_SEL, queue_index);
            if (self.read(Reg.QUEUE_READY) != 0) {
                return 0;
            }
            return @as(u16, @truncate(self.read(Reg.QUEUE_NUM_MAX)));
        }

        pub fn setupQueue(self: *Self, queue_index: u16, queue_size: u16, desc: u64, driver: u64, device: u64) void {
            self.write(Reg.QUEUE_SEL, queue_index);
            self.write(Reg.QUEUE_NUM, queue_size);
            self.write(Reg.QUEUE_DESC_LOW, @as(u32, @truncate(desc)));
            self.write(Reg.QUEUE_DESC_HIGH, @as(u32, @truncate(desc >> 32)));
            self.write(Reg.QUEUE_DRIVER_LOW, @as(u32, @truncate(driver)));
            self.write(Reg.QUEUE_DRIVER_HIGH, @as(u32, @truncate(driver >> 32)));
            self.write(Reg.QUEUE_DEVICE_LOW, @as(u32, @truncate(device)));
            self.write(Reg.QUEUE_DEVICE_HIGH, @as(u32, @truncate(device >> 32)));
            self.write(Reg.QUEUE_READY, 1);
        }

        pub fn queueNotifyAddr(self: *const Self, queue_index: u16) usize {
            _ = self;
            _ = queue_index;
            return 0;
        }

        pub fn notifyQueue(self: *Self, virtq: *Virtqueue) void {
            if (virtq.avail_idx_shadow == virtq.last_notified_avail_idx) {
                return;
            }

            const old_idx = virtq.last_notified_avail_idx;
            const new_idx = virtq.avail_idx_shadow;
            virtq.last_notified_avail_idx = new_idx;

            asm volatile ("mfence" ::: .{ .memory = true });

            const needs_kick = if (virtq.event_idx)
                vringNeedEvent(virtq.used.avail_event().*, new_idx, old_idx)
            else
                (virtq.used.flags().* & VIRTQ_USED_F_NO_NOTIFY) == 0;

            if (needs_kick) {
                self.write(Reg.QUEUE_NOTIFY, virtq.index);
            }
        }

        pub fn ackInterrupt(self: *Self) ?IsrStatus {
            const val = self.read(Reg.INTERRUPT_STATUS) & 0x3;
            if (val == 0) return null;
            // Unlike PCI, reading the register does not clear it.
            self.write(Reg.INTERRUPT_ACK, val);
            return @as(IsrStatus, @enumFromInt(val));
        }
    };
}

// Virtio Over PCI Bus: https://docs.oasis-open.org/virtio/virtio/v1.2/csd01/virtio-v1.2-csd01.html#x1-1150001
pub fn VirtioPciTransport(comptime DeviceConfigType: type) type {
    return extern struct {
        common_config: *volatile VirtioCommonConfig,
        device_config: *volatile DeviceConfigType,
        notify: usize,
        notify_off_multiplier: u32,
        isr: *volatile u32,
        irq_line: u8,

        const Self = @This();

        pub fn new(dev: *pci.Device) Self {
            var self = Self{
                .common_config = undefined,
                .device_config = undefined,
                .notify = undefined,
                .notify_off_multiplier = undefined,
                .isr = undefined,
                .irq_line = dev.config.interrupt_line,
            };

            // Virtio Structure PCI Capabilities: https://docs.oasis-open.org/virtio/virtio/v1.2/csd01/virtio-v1.2-csd01.html#x1-1240004
            // struct virtio_pci_cap {
            //   u8 cap_vndr;    /* Generic PCI field: PCI_CAP_ID_VNDR */
            //   u8 cap_next;    /* Generic PCI field: next ptr. */
            //   u8 cap_len;     /* Generic PCI field: capability length */
            //   u8 cfg_type;    /* Identifies the structure. */
            //   u8 bar;         /* Where to find it. */
            //   u8 id;          /* Multiple capabilities of the same type */
            //   u8 padding[2];  /* Pad to full dword. */
            //   le32 offset;    /* Offset within bar. */
            //   le32 length;    /* Length of the structure, in bytes. */
            // };
            for (dev.capabilities) |pci_cap| {
                if (pci_cap.id != 9 or pci_cap.len < 16) {
                    continue;
                }

                const cfg_type = pci_cap.data[3];
                const bar_index = pci_cap.data[4];
                var offset: u32 = 0;
                @memcpy(@as([*]u8, @ptrCast(&offset)), pci_cap.data[8..12]);
                log.debug.printf("offset: {d}\n", .{offset});
                const bar = dev.config.bar(bar_index);
                const addr = @as(usize, @intCast(bar)) + @as(usize, @intCast(offset));

                switch (cfg_type) {
                    VIRTIO_PCI_CAP_COMMON_CFG => {
                        self.common_config = @as(*VirtioCommonConfig, @ptrFromInt(addr));
                    },
                    VIRTIO_PCI_CAP_DEVICE_CFG => {
                        self.device_config = @as(*DeviceConfigType, @ptrFromInt(addr));
                    },
                    VIRTIO_PCI_CAP_NOTIFY_CFG => {
                        self.notify = addr;
                        // self.notify_off_multiplier = @as(*u32, @ptrCast(@constCast(@alignCast(pci_cap.data[16..20])))).*;
                        @memcpy(@as([*]u8, @ptrCast(&self.notify_off_multiplier)), pci_cap.data[16..20]);
                        log.debug.printf("notify_off_multiplier: {d}\n", .{self.notify_off_multiplier});
                    },
                    VIRTIO_PCI_CAP_ISR_CFG => {
                        self.isr = @as(*u32, @ptrFromInt(addr));
                    },
                    else => {},
                }
            }

            @constCast(dev).enable_bus_master();

            return self;
        }

        pub fn deviceConfig(self: *const Self) *volatile DeviceConfigType {
            return self.device_config;
        }

        pub fn irq(self: *const Self) u8 {
            return self.irq_line;
        }

        pub fn status(self: *Self) u8 {
            return self.common_config.device_status;
        }

        pub fn setStatus(self: *Self, value: u8) void {
            self.common_config.device_status = value;
        }

        pub fn queueMaxSize(self: *Self, queue_index: u16) u16 {
            self.common_config.queue_select = queue_index;
            return self.common_config.queue_size;
        }

        pub fn setupQueue(self: *Self, queue_index: u16, queue_size: u16, desc: u64, driver: u64, device: u64) void {
            self.common_config.queue_select = queue_index;
            self.common_config.queue_size = queue_size;
            self.common_config.queue_desc = desc;
            self.common_config.queue_driver = driver;
            self.common_config.queue_device = device;
            self.common_config.queue_enable = 1;
        }

        pub fn queueNotifyAddr(self: *Self, queue_index: u16) usize {
            self.common_config.queue_select = queue_index;
            const offset = self.notify_off_multiplier * self.common_config.queue_notify_off;
            return self.notify + @as(usize, @intCast(offset));
        }

        pub fn deviceFeatures(self: *Self) u64 {
            var value: u64 = 0;
            self.common_config.device_feature_select = 0;
            value |= @as(u64, self.common_config.device_feature);
            self.common_config.device_feature_select = 1;
            value |= @as(u64, self.common_config.device_feature) << 32;
            return value;
        }

        pub fn setDriverFeatures(self: *Self, value: u64) void {
            self.common_config.driver_feature_select = 0;
            self.common_config.driver_feature = @as(u32, @intCast(value & 0xffffffff));
            self.common_config.driver_feature_select = 1;
            self.common_config.driver_feature = @as(u32, @intCast(value >> 32));
        }

        pub fn notifyQueue(self: *Self, virtq: *Virtqueue) void {
            _ = self;
            if (virtq.avail_idx_shadow == virtq.last_notified_avail_idx) {
                return;
            }

            const old_idx = virtq.last_notified_avail_idx;
            const new_idx = virtq.avail_idx_shadow;
            virtq.last_notified_avail_idx = new_idx;

            asm volatile ("mfence" ::: .{ .memory = true });

            const needs_kick = if (virtq.event_idx)
                vringNeedEvent(virtq.used.avail_event().*, new_idx, old_idx)
            else
                (virtq.used.flags().* & VIRTQ_USED_F_NO_NOTIFY) == 0;

            if (needs_kick) {
                @as(*volatile u16, @ptrFromInt(virtq.notify_addr)).* = virtq.index;
            }
        }

        pub fn ackInterrupt(self: *Self) ?IsrStatus {
            const val = self.isr.*;
            if (val == 0) return null;
            return @as(IsrStatus, @enumFromInt(val & 0x3));
        }
    };
}
