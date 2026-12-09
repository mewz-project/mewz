// Boot information handed over by the boot loader, in a form that does not
// depend on the boot protocol.
//
// Mewz can be entered in two ways (see boot.S):
//   - Multiboot (QEMU -kernel, GRUB): EBX points to the Multiboot information structure.
//   - 64-bit Linux boot protocol (Firecracker): RSI points to struct boot_params ("zero page").

const std = @import("std");
const multiboot = @import("multiboot.zig");
const util = @import("util.zig");

// Magic that boot.S passes when the kernel is entered through the 64-bit Linux boot protocol.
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

// The zero page holds at most 128 E820 entries (E820_MAX_ENTRIES_ZEROPAGE).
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

// Parse the structure passed by the boot loader.
// The returned command line points into memory owned by the boot loader.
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

// struct boot_params
// https://www.kernel.org/doc/html/latest/arch/x86/zero-page.html
const BOOT_PARAMS_E820_ENTRIES = 0x1e8; // u8
const BOOT_PARAMS_CMD_LINE_PTR = 0x228; // u32, in struct setup_header
const BOOT_PARAMS_E820_TABLE = 0x2d0; // struct boot_e820_entry[128]

// struct boot_e820_entry { u64 addr; u64 size; u32 type; } __attribute__((packed))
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
