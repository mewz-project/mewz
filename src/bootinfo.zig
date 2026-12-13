const std = @import("std");
const multiboot = @import("multiboot.zig");
const util = @import("util.zig");

// Set by boot.S for the Linux boot protocol.
pub const LINUX_BOOT_MAGIC: u32 = 0xb002b002;

pub const Protocol = enum {
    multiboot,
    linux,
};

pub const MemoryRegion = struct {
    base: u64,
    length: u64,
    available: bool,
};

// E820_MAX_ENTRIES_ZEROPAGE
const MAX_MEMORY_REGIONS = 128;

pub const BootInfo = struct {
    protocol: Protocol,
    cmdline: []const u8,
    regions: [MAX_MEMORY_REGIONS]MemoryRegion,
    num_regions: usize,

    const Self = @This();

    pub fn memoryRegions(self: *const Self) []const MemoryRegion {
        return self.regions[0..self.num_regions];
    }

    fn addRegion(self: *Self, region: MemoryRegion) void {
        if (self.num_regions >= MAX_MEMORY_REGIONS) {
            return;
        }
        self.regions[self.num_regions] = region;
        self.num_regions += 1;
    }
};

var boot_info: BootInfo = undefined;

pub fn init(magic: u32, addr: u32) *const BootInfo {
    boot_info.cmdline = "";
    boot_info.num_regions = 0;

    if (magic == LINUX_BOOT_MAGIC) {
        boot_info.protocol = .linux;
        parseLinuxBootParams(addr);
    } else {
        boot_info.protocol = .multiboot;
        parseMultiboot(addr);
    }

    return &boot_info;
}

fn parseMultiboot(addr: u32) void {
    // disable alignment checks for mmaps
    @setRuntimeSafety(false);

    const info = @as(*multiboot.BootInfo, @ptrFromInt(addr));
    boot_info.cmdline = util.getString(info.cmdline);

    var off: usize = 0;
    while (off < info.mmap_length) {
        const mmap = @as(*multiboot.MemoryMap, @ptrFromInt(off + info.mmap_addr));
        boot_info.addRegion(.{
            .base = mmap.base,
            .length = mmap.length,
            .available = mmap.type == multiboot.MemoryType.available,
        });
        off += mmap.size + @sizeOf(u32);
    }
}

// https://www.kernel.org/doc/html/latest/arch/x86/zero-page.html
const BOOT_PARAMS_E820_ENTRIES = 0x1e8;
const BOOT_PARAMS_CMD_LINE_PTR = 0x228;
const BOOT_PARAMS_E820_TABLE = 0x2d0;
const E820_ENTRY_SIZE = 20;
const E820_TYPE_RAM = 1;

fn parseLinuxBootParams(addr: u32) void {
    const params = @as([*]const u8, @ptrFromInt(addr));

    const cmdline_ptr = std.mem.readInt(u32, params[BOOT_PARAMS_CMD_LINE_PTR..][0..4], .little);
    if (cmdline_ptr != 0) {
        boot_info.cmdline = util.getString(cmdline_ptr);
    }

    const num_entries = params[BOOT_PARAMS_E820_ENTRIES];
    for (0..num_entries) |i| {
        const entry = params[BOOT_PARAMS_E820_TABLE + i * E820_ENTRY_SIZE ..];
        boot_info.addRegion(.{
            .base = std.mem.readInt(u64, entry[0..8], .little),
            .length = std.mem.readInt(u64, entry[8..16], .little),
            .available = std.mem.readInt(u32, entry[16..20], .little) == E820_TYPE_RAM,
        });
    }
}
