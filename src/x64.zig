const std = @import("std");

pub const EFLAGS_IF = 0x00000200;

pub fn init() void {
    enableSSE();
    enableAVX();
}

pub fn in(comptime Type: type, port: u16) Type {
    return switch (Type) {
        u8 => asm volatile ("inb %[port], %[result]"
            : [result] "={al}" (-> Type),
            : [port] "{dx}" (port),
        ),
        u16 => asm volatile ("inw %[port], %[result]"
            : [result] "={ax}" (-> Type),
            : [port] "{dx}" (port),
        ),
        u32 => asm volatile ("inl %[port], %[result]"
            : [result] "={eax}" (-> Type),
            : [port] "{dx}" (port),
        ),
        else => @compileError("Invalid data type. Only u8, u16 or u32, found: " ++ @typeName(Type)),
    };
}

pub fn insl(port: u16, addr: usize, cnt: u32) void {
    asm volatile ("cld; rep insl"
        : [a] "=D" (addr),
          [b] "=c" (cnt),
        : [c] "d" (port),
          [d] "0" (addr),
          [e] "1" (cnt),
        : .{ .memory = true, .cc = true });
}

pub fn out(port: u16, data: anytype) void {
    switch (@TypeOf(data)) {
        u8 => asm volatile ("outb %[data], %[port]"
            :
            : [port] "{dx}" (port),
              [data] "{al}" (data),
        ),
        u16 => asm volatile ("outw %[data], %[port]"
            :
            : [port] "{dx}" (port),
              [data] "{ax}" (data),
        ),
        u32 => asm volatile ("outl %[data], %[port]"
            :
            : [port] "{dx}" (port),
              [data] "{eax}" (data),
        ),
        else => @compileError("Invalid data type. Only u8, u16 or u32, found: " ++ @typeName(@TypeOf(data))),
    }
}

pub fn outsl(port: u16, addr: usize, cnt: u32) void {
    asm volatile ("cld; rep outsl"
        : [a] "=S" (addr),
          [b] "=c" (cnt),
        : [c] "d" (port),
          [d] "0" (addr),
          [f] "1" (cnt),
        : .{ .memory = true, .cc = true });
}

pub fn lgdt(p: usize, size: u16) void {
    const pd = [3]u16{
        size - 1, @as(u16, @intCast(p & 0xffff)), @as(u16, @intCast(p >> 16)),
    };

    asm volatile ("lgdt (%%eax)"
        :
        : [pd] "{eax}" (@intFromPtr(&pd)),
        : .{ .memory = true });
}

pub fn lidt(p: usize, size: u16) void {
    const pd = [5]u16{
        size - 1,
        @as(u16, @intCast(p & 0xffff)),
        @as(u16, @intCast((p >> 16) & 0xffff)),
        @as(u16, @intCast((p >> 32) & 0xffff)),
        @as(u16, @intCast(p >> 48)),
    };

    asm volatile ("lidt (%%eax)"
        :
        : [pd] "{eax}" (@intFromPtr(&pd)),
        : .{ .memory = true });
}

pub fn cr2() u64 {
    const val = asm volatile ("movq %%cr2, %[cr2]"
        : [cr2] "={rax}" (-> u64),
    );

    return val;
}

pub fn lcr3(addr: usize) void {
    asm volatile ("movl %[addr], %%cr3"
        :
        : [addr] "{eax}" (addr),
    );
}

pub fn readeflags() u32 {
    const val = asm volatile ("pushfq; popq %[eflags]"
        : [eflags] "={rax}" (-> u64),
    );

    return @as(u32, @intCast(val));
}

pub fn cli() void {
    asm volatile ("cli");
}

pub fn sti() void {
    asm volatile ("sti");
}

pub fn xchg(addr: *u32, newval: u32) u32 {
    return asm volatile ("lock; xchgl (%[addr]), %[newval]"
        : [result] "={eax}" (-> u32),
        : [addr] "r" (addr),
          [newval] "{eax}" (newval),
        : .{ .memory = true });
}

pub fn shutdown(status: u16) noreturn {
    // QEMU shutdown
    out(0x501, status);

    // Firecracker shutdown. The reset is handled asynchronously by the VMM.
    out(0x64, @as(u8, 0xfe));

    cli();
    while (true) {
        asm volatile ("hlt");
    }
}

pub const CpuidResult = struct {
    eax: u32,
    ebx: u32,
    ecx: u32,
    edx: u32,
};

pub fn cpuid(leaf: u32, subleaf: u32) CpuidResult {
    var eax: u32 = leaf;
    var ebx: u32 = undefined;
    var ecx: u32 = subleaf;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [eax] "+{eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "+{ecx}" (ecx),
          [edx] "={edx}" (edx),
    );
    return .{
        .eax = eax,
        .ebx = ebx,
        .ecx = ecx,
        .edx = edx,
    };
}

pub fn rdtsc() u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
    );
    return (@as(u64, hi) << 32) | lo;
}

pub fn wrmsr(msr: u32, value: u64) void {
    asm volatile ("wrmsr"
        :
        : [msr] "{ecx}" (msr),
          [lo] "{eax}" (@as(u32, @truncate(value))),
          [hi] "{edx}" (@as(u32, @truncate(value >> 32))),
    );
}

const kvm_cpuid_signature: u32 = 0x4000_0000;
const kvm_cpuid_features: u32 = 0x4000_0001;
const kvm_cpuid_timing_info: u32 = 0x4000_0010;
const kvm_signature_ebx: u32 = 0x4b4d_564b; // "KVMK"
const kvm_signature_ecx: u32 = 0x564b_4d56; // "VMKV"
const kvm_signature_edx: u32 = 0x0000_004d; // "M"

const kvm_feature_clocksource: u32 = 1 << 0;
const kvm_feature_clocksource2: u32 = 1 << 3;
const msr_kvm_system_time: u32 = 0x12;
const msr_kvm_system_time_new: u32 = 0x4b56_4d01;

/// Returns the largest KVM CPUID leaf, or null when not running on KVM.
fn kvmCpuidMaxLeaf() ?u32 {
    const signature = cpuid(kvm_cpuid_signature, 0);
    if (signature.ebx != kvm_signature_ebx or
        signature.ecx != kvm_signature_ecx or
        signature.edx != kvm_signature_edx)
    {
        return null;
    }
    return signature.eax;
}

/// Returns TSC frequency in Hz from the KVM PV timing CPUID leaf (0x40000010).
/// EAX holds the virtual TSC frequency in kHz.
pub fn kvmTscFrequencyHz() ?u64 {
    const max_leaf = kvmCpuidMaxLeaf() orelse return null;
    if (max_leaf < kvm_cpuid_timing_info) {
        return null;
    }

    const timing = cpuid(kvm_cpuid_timing_info, 0);
    if (timing.eax == 0) {
        return null;
    }

    return @as(u64, timing.eax) * 1000;
}

// struct pvclock_vcpu_time_info
const PvclockVcpuTimeInfo = extern struct {
    version: u32,
    pad0: u32,
    tsc_timestamp: u64,
    system_time: u64,
    tsc_to_system_mul: u32,
    tsc_shift: i8,
    flags: u8,
    pad: [2]u8,
};

// Must not cross a page boundary. Physical address = virtual address.
var kvmclock_time_info: PvclockVcpuTimeInfo align(64) = undefined;

/// Returns TSC frequency in Hz from the kvmclock scale factors, as Linux does (pvclock_tsc_khz).
/// For hypervisors without the timing leaf, such as Firecracker.
pub fn kvmclockTscFrequencyHz() ?u64 {
    const max_leaf = kvmCpuidMaxLeaf() orelse return null;
    if (max_leaf < kvm_cpuid_features) {
        return null;
    }

    const features = cpuid(kvm_cpuid_features, 0).eax;
    const msr = if (features & kvm_feature_clocksource2 != 0)
        msr_kvm_system_time_new
    else if (features & kvm_feature_clocksource != 0)
        msr_kvm_system_time
    else
        return null;

    const info: *volatile PvclockVcpuTimeInfo = &kvmclock_time_info;
    info.version = 0;
    info.tsc_to_system_mul = 0;
    // KVM fills in the structure before the vCPU runs again.
    wrmsr(msr, @intFromPtr(&kvmclock_time_info) | 1);

    const version = info.version;
    const mul = info.tsc_to_system_mul;
    const shift = info.tsc_shift;
    const consistent = version & 1 == 0 and version == info.version;
    wrmsr(msr, 0);
    if (!consistent or mul == 0 or shift < -32 or shift > 32) {
        return null;
    }

    // tsc_to_system_mul converts TSC ticks to nanoseconds: ns = ((tsc << shift) * mul) >> 32.
    const hz: u64 = (@as(u64, 1_000_000_000) << 32) / mul;
    if (shift < 0) {
        return std.math.shlExact(u64, hz, @intCast(-@as(i16, shift))) catch null;
    }
    return hz >> @intCast(shift);
}

fn enableSSE() void {
    asm volatile (
        \\.intel_syntax noprefix
        \\mov rax, cr0
        \\and ax, 0xFFFB
        \\or ax, 0x2
        \\mov cr0, rax
        \\mov rax, cr4
        \\or rax, 643 << 9
        \\mov cr4, rax
        ::: .{ .rax = true });
}

fn enableAVX() void {
    // Enable AVX and AVX-512 state in XCR0:
    //   Bit 0: X87 FPU
    //   Bit 1: SSE (XMM)
    //   Bit 2: AVX (YMM upper 128-bit)
    //   Bit 5: Opmask (k0-k7)
    //   Bit 6: ZMM_Hi256 (upper 256-bit of ZMM0-15)
    //   Bit 7: Hi16_ZMM (full ZMM16-31)
    asm volatile (
        \\.intel_syntax noprefix
        \\
        \\ // Query CPU-supported XCR0 bits via CPUID leaf 0Dh
        \\mov eax, 0x0d
        \\xor ecx, ecx
        \\cpuid
        \\mov ebx, eax
        \\
        \\ // Read current XCR0
        \\xor ecx, ecx
        \\xgetbv
        \\ // Set desired bits, masked by CPU-supported bits
        \\and ebx, 0xe7
        \\or eax, ebx
        \\xsetbv
        ::: .{ .rax = true, .rbx = true, .rcx = true, .rdx = true, .cc = true });
}
