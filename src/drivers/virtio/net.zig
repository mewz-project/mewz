const common = @import("common.zig");
const interrupt = @import("../../interrupt.zig");
const log = @import("../../log.zig");
const lwip = @import("../../lwip.zig");
const mem = @import("../../mem.zig");
const mmio = @import("mmio.zig");
const pci = @import("../../pci.zig");
const sync = @import("../../sync.zig");

const PACKET_MAX_LEN = 2048;
const TX_BATCH_THRESHOLD: u16 = 64;

pub var virtio_net: ?*VirtioNet = null;
var tx_deferred: bool = false;

/// Ablation hook: when false, RX handling does not kick the transmit queue at the end.
pub var rx_end_tx_kick_enabled: bool = true;

extern fn rx_recv(data: *u8, len: u16) void;

const VirtioNetDeviceFeature = enum(u64) {
    VIRTIO_NET_F_CSUM = 1 << 0,
    VIRTIO_NET_F_GUEST_CSUM = 1 << 1,
    VIRTIO_NET_F_CTRL_GUEST_OFFLOADS = 1 << 2,
    VIRTIO_NET_F_MTU = 1 << 3,
    VIRTIO_NET_F_MAC = 1 << 5,
    VIRTIO_NET_F_GUEST_TSO4 = 1 << 7,
    VIRTIO_NET_F_GUEST_TSO6 = 1 << 8,
    VIRTIO_NET_F_GUEST_ECN = 1 << 9,
    VIRTIO_NET_F_GUEST_UFO = 1 << 10,
    VIRTIO_NET_F_HOST_TSO4 = 1 << 11,
    VIRTIO_NET_F_HOST_TSO6 = 1 << 12,
    VIRTIO_NET_F_HOST_ECN = 1 << 13,
    VIRTIO_NET_F_HOST_UFO = 1 << 14,
    VIRTIO_NET_F_MRG_RXBUF = 1 << 15,
    VIRTIO_NET_F_STATUS = 1 << 16,
    VIRTIO_NET_F_CTRL_VQ = 1 << 17,
    VIRTIO_NET_F_CTRL_RX = 1 << 18,
    VIRTIO_NET_F_CTRL_VLAN = 1 << 19,
    VIRTIO_NET_F_GUEST_ANNOUNCE = 1 << 21,
    VIRTIO_NET_F_MQ = 1 << 22,
    VIRTIO_NET_F_CTRL_MAC_ADDR = 1 << 23,
    VIRTIO_NET_F_HOST_USO = 1 << 56,
    VIRTIO_NET_F_HASH_REPORT = 1 << 57,
    VIRTIO_NET_F_GUEST_HDRLEN = 1 << 59,
    VIRTIO_NET_F_RSS = 1 << 60,
    VIRTIO_NET_F_RSC_EXT = 1 << 61,
    VIRTIO_NET_F_STANDBY = 1 << 62,
    VIRTIO_NET_F_SPEED_DUPLEX = 1 << 63,
};

const Header = struct {
    flags: u8,
    gso_type: u8,
    hdr_len: u16,
    gso_size: u16,
    checksum_start: u16,
    checksum_offset: u16,
    num_buffer: u16,
};

const VirtioNet = struct {
    virtio: common.Virtio(VirtioNetDeviceConfig),

    mac_addr: [6]u8,

    tx_ring: []u8,
    rx_ring: []u8,

    const Self = @This();

    fn new(virtio: common.Virtio(VirtioNetDeviceConfig)) Self {
        const cfg_mac = @as(*volatile [6]u8, @ptrCast(&virtio.transport.deviceConfig().mac));
        var mac_addr: [6]u8 = undefined;
        for (0..6) |i| mac_addr[i] = cfg_mac[i];
        log.info.printf("mac: {x}:{x}:{x}:{x}:{x}:{x}\n", .{ mac_addr[0], mac_addr[1], mac_addr[2], mac_addr[3], mac_addr[4], mac_addr[5] });

        var self = Self{
            .virtio = virtio,
            .mac_addr = mac_addr,
            .tx_ring = undefined,
            .rx_ring = undefined,
        };

        const tq = self.transmitq();
        const rq = self.receiveq();
        const tx_ring_len = @as(usize, @intCast(tq.num_descs));
        const rx_ring_len = @as(usize, @intCast(rq.num_descs));
        self.tx_ring = mem.boottime_allocator.?.alloc(u8, tx_ring_len * PACKET_MAX_LEN) catch @panic("virtio net tx ring alloc failed");
        self.rx_ring = mem.boottime_allocator.?.alloc(u8, rx_ring_len * PACKET_MAX_LEN) catch @panic("virtio net rx ring alloc failed");

        for (0..rx_ring_len) |i| {
            const desc_buf = common.VirtqDescBuffer{
                .addr = @intFromPtr(&self.rx_ring[i * PACKET_MAX_LEN]),
                .len = PACKET_MAX_LEN,
                .type = common.VirtqDescBufferType.WritableFromDevice,
            };
            var chain = [1]common.VirtqDescBuffer{desc_buf};
            rq.enqueue(chain[0..1]);
        }
        self.virtio.transport.notifyQueue(rq);

        if (tq.event_idx) {
            tq.avail.used_event().* = 0xFFFF;
        } else {
            tq.avail.flags().* = common.VIRTQ_AVAIL_F_NO_INTERRUPT;
        }

        if (rq.event_idx) {
            rq.avail.used_event().* = 0;
            asm volatile ("mfence" ::: .{ .memory = true });
        }

        return self;
    }

    fn receiveq(self: *Self) *common.Virtqueue {
        return &self.virtio.virtqueues[0];
    }

    fn transmitq(self: *Self) *common.Virtqueue {
        return &self.virtio.virtqueues[1];
    }

    pub fn transmit(
        self: *Self,
        data: []const u8,
    ) void {
        @setRuntimeSafety(false);

        const tq = self.transmitq();
        while (tq.num_free_descs == 0) {
            if (tq.popUsedOne() == null) {
                self.virtio.transport.notifyQueue(tq);
                asm volatile ("pause");
            } else if (tq.event_idx) {
                tq.avail.used_event().* = tq.used.idx().* -% 1;
            }
        }

        const idx = tq.free_desc_head_idx;
        const base = @intFromPtr(&self.tx_ring[@as(usize, idx) * PACKET_MAX_LEN]);

        const header = @as(*Header, @ptrFromInt(base));
        header.* = Header{
            .flags = 0,
            .gso_type = 0,
            .hdr_len = 0,
            .gso_size = 0,
            .checksum_start = 0,
            .checksum_offset = 0,
            .num_buffer = 1,
        };

        const buf = @as([*]u8, @ptrFromInt(base + @sizeOf(Header)));
        @memcpy(buf, data);

        var desc_buf = [_]common.VirtqDescBuffer{common.VirtqDescBuffer{
            .addr = base,
            .len = @sizeOf(Header) + @as(u32, @intCast(data.len)),
            .type = common.VirtqDescBufferType.ReadonlyFromDevice,
        }};

        tq.enqueue(desc_buf[0..1]);

        if (tq.pendingNotifyCount() >= TX_BATCH_THRESHOLD) {
            self.virtio.transport.notifyQueue(tq);
        }
    }

    pub fn receive(self: *Self) void {
        const isr = self.virtio.transport.ackInterrupt() orelse return;
        if (!isr.isQueue()) return;

        lwip.acquire().sys_check_timeouts();
        lwip.release();

        const rq = self.receiveq();
        while (true) {
            while (rq.last_used_idx != rq.used.idx().*) {
                const used_elem = rq.popUsedOne() orelse continue;
                const buf = @as([*]u8, @ptrFromInt(rq.desc[used_elem.id].addr))[0..used_elem.len];
                const packet_buf = buf[@sizeOf(Header)..];

                rx_recv(@as(*u8, @ptrCast(packet_buf.ptr)), @as(u16, @intCast(packet_buf.len)));

                rq.enqueue(([1]common.VirtqDescBuffer{common.VirtqDescBuffer{
                    .addr = rq.desc[used_elem.id].addr,
                    .len = PACKET_MAX_LEN,
                    .type = common.VirtqDescBufferType.WritableFromDevice,
                }})[0..1]);
            }

            if (!rq.event_idx) break;
            const reenable = rq.last_used_idx -% 1;
            rq.avail.used_event().* = reenable;
            asm volatile ("mfence" ::: .{ .memory = true });
            if (rq.last_used_idx == rq.used.idx().*) break;
        }

        if (rq.pendingNotifyCount() > rq.num_descs / 2) {
            self.virtio.transport.notifyQueue(rq);
        }

        self.flushTransmitAfterRx();
    }

    fn flushTransmitAfterRx(self: *Self) void {
        if (!rx_end_tx_kick_enabled) return;
        self.virtio.transport.notifyQueue(self.transmitq());
    }
};

const VirtioNetDeviceConfig = bitpack struct {
    mac: u48,
    status: u16,
    max_virtqueue_pairs: u16,
    mtu: u16,
    speed: u32,
    duplex: u8,
};

const Transport = common.Virtio(VirtioNetDeviceConfig).Transport;

fn findDevice() ?Transport {
    for (pci.devices) |d| {
        var dev = d orelse continue;
        if (dev.config.vendor_id == 0x1af4 and dev.config.device_id == 0x1041) {
            return Transport{ .pci = common.VirtioPciTransport(VirtioNetDeviceConfig).new(&dev) };
        }
    }

    if (mmio.find(mmio.DEVICE_ID_NET)) |dev| {
        const transport = common.VirtioMmioTransport(VirtioNetDeviceConfig).new(&dev) orelse return null;
        return Transport{ .mmio = transport };
    }

    return null;
}

pub fn init() void {
    const transport = findDevice() orelse @panic("virtio net is not found");

    const required_features = common.VIRTIO_F_VERSION_1 | @intFromEnum(VirtioNetDeviceFeature.VIRTIO_NET_F_MAC);
    const optional_features = common.VIRTIO_F_RING_EVENT_IDX;
    const virtio = common.Virtio(VirtioNetDeviceConfig)
        .new(transport, required_features, optional_features, 2, mem.boottime_allocator.?) catch @panic("virtio init failed");

    const virtio_net_slice = mem.boottime_allocator.?.alloc(VirtioNet, 1) catch @panic("virtio net alloc failed");
    virtio_net = @as(*VirtioNet, @ptrCast(virtio_net_slice.ptr));
    virtio_net.?.* = VirtioNet.new(virtio);
    interrupt.registerIrq(virtio_net.?.virtio.transport.irq(), handleIrq);
}

fn handleIrq(frame: *interrupt.InterruptFrame) void {
    _ = frame;
    log.debug.print("interrupt\n");
    virtio_net.?.receive();
}

pub fn setTxDefer(defer_tx: bool) void {
    @atomicStore(bool, &tx_deferred, defer_tx, .release);
}

pub fn isTxDeferred() bool {
    return @atomicLoad(bool, &tx_deferred, .acquire);
}

pub fn flush() void {
    const dev = virtio_net orelse return;
    sync.pushcli();
    defer sync.popcli();
    dev.virtio.transport.notifyQueue(dev.transmitq());
}

pub fn selfTestRxEndTxKick() bool {
    const dev = virtio_net orelse return false;
    const saved = rx_end_tx_kick_enabled;
    rx_end_tx_kick_enabled = true;
    defer rx_end_tx_kick_enabled = saved;

    sync.pushcli();
    defer sync.popcli();

    dev.transmit("Z");
    if (dev.transmitq().pendingNotifyCount() == 0) return false;
    dev.flushTransmitAfterRx();
    return dev.transmitq().pendingNotifyCount() == 0;
}

pub fn selfTestRxEndKickEnabledForRuntime() bool {
    return rx_end_tx_kick_enabled;
}

pub fn selfTestRxEndTxKickDisabledLeavesPending() bool {
    const dev = virtio_net orelse return false;
    const saved = rx_end_tx_kick_enabled;
    rx_end_tx_kick_enabled = false;
    defer rx_end_tx_kick_enabled = saved;

    sync.pushcli();
    defer sync.popcli();

    dev.transmit("Y");
    if (dev.transmitq().pendingNotifyCount() == 0) return false;
    dev.flushTransmitAfterRx();
    return dev.transmitq().pendingNotifyCount() > 0;
}