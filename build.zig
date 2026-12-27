const std = @import("std");
const Build = @import("std").Build;
const Target = @import("std").Target;
const Query = @import("std").Target.Query;
const Feature = @import("std").Target.Cpu.Feature;

const TEST_DIR_PATH = "build/test";

const BuildParams = struct {
    obj_path: ?[]const u8 = undefined,
    dir_path: ?[]const u8 = undefined,
    mount_path: ?[]const u8 = undefined,
    guest_args: ?[]const u8 = undefined,
    is_test: bool = undefined,
    log_level: []const u8 = undefined,
    tx_policy: []const u8 = undefined,
    notify_diag: bool = undefined,
    notify_force_kick: bool = undefined,
    notify_idle_kick: bool = undefined,

    const Self = @This();

    fn new(b: *Build) Self {
        var params = BuildParams{};

        const obj_path_option = b.option([]const u8, "app-obj", "object file of application");
        if (obj_path_option) |p| {
            params.obj_path = p;
        } else {
            params.obj_path = null;
        }

        const log_level_option = b.option([]const u8, "log-level", "log level");
        if (log_level_option) |l| {
            params.log_level = l;
        } else {
            params.log_level = "fatal";
        }

        const dir_path_option = b.option([]const u8, "dir", "path to directory");
        if (dir_path_option) |p| {
            std.debug.print("building fs: {s}\n", .{p});
            params.dir_path = p;
        } else {
            params.dir_path = null;
        }

        const mount_path_option = b.option([]const u8, "mount", "path to directory for virtio-fs mount");
        if (mount_path_option) |p| {
            params.mount_path = p;
        } else {
            params.mount_path = null;
        }

        const guest_args_option = b.option([]const u8, "args", "guest command-line arguments passed to the Wasm application");
        if (guest_args_option) |a| {
            params.guest_args = a;
        } else {
            params.guest_args = null;
        }

        const test_option = b.option(bool, "test", "run tests");
        if (test_option) |t| {
            params.is_test = t;
            if (t) {
                createTestDir(b) catch unreachable;
                b.graph.poisonCache();
                params.dir_path = TEST_DIR_PATH;
            }
        } else {
            params.is_test = false;
        }

        const tx_policy_option = b.option([]const u8, "tx-policy", "send-side policy: p2 or p4");
        if (tx_policy_option) |p| {
            params.tx_policy = p;
        } else {
            params.tx_policy = "p4";
        }

        const notify_diag_option = b.option(bool, "notify-diag", "print virtqueue counters once per second");
        if (notify_diag_option) |d| {
            params.notify_diag = d;
        } else {
            params.notify_diag = false;
        }

        const notify_force_kick_option = b.option(bool, "notify-force-kick", "never suppress virtqueue kicks");
        if (notify_force_kick_option) |d| {
            params.notify_force_kick = d;
        } else {
            params.notify_force_kick = false;
        }

        const notify_idle_kick_option = b.option(bool, "notify-idle-kick", "kick EVENT_IDX when the device published idle and avail moved");
        if (notify_idle_kick_option) |d| {
            params.notify_idle_kick = d;
        } else {
            params.notify_idle_kick = false;
        }

        return params;
    }

    fn setOptions(self: *const Self, b: *Build) *Build.Step.Options {
        const options = b.addOptions();

        options.addOption(bool, "is_test", self.is_test);
        options.addOption([]const u8, "log_level", self.log_level);
        options.addOption([]const u8, "tx_policy", self.tx_policy);
        options.addOption(bool, "notify_diag", self.notify_diag);
        options.addOption(bool, "notify_force_kick", self.notify_force_kick);
        options.addOption(bool, "notify_idle_kick", self.notify_idle_kick);

        if (self.obj_path) |_| {
            options.addOption(bool, "has_wasm", true);
        } else {
            options.addOption(bool, "has_wasm", false);
        }

        if (self.dir_path) |_| {
            options.addOption(bool, "has_fs", true);
        } else {
            options.addOption(bool, "has_fs", false);
        }

        return options;
    }
};

pub fn build(b: *Build) !void {
    const params = BuildParams.new(b);
    if (!std.mem.eql(u8, params.tx_policy, "p2") and !std.mem.eql(u8, params.tx_policy, "p4")) {
        std.debug.print("tx-policy must be p2 or p4\n", .{});
        return error.InvalidTxPolicy;
    }
    const options = params.setOptions(b);

    const optimize = b.standardOptimizeOption(.{});

    const newlib_build_cmd = b.addSystemCommand(&[_][]const u8{"./scripts/build-newlib.sh"});
    const lwip_build_cmd = b.addSystemCommand(&[_][]const u8{"./scripts/build-lwip.sh"});

    const target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .freestanding,
        .abi = .none,
        .ofmt = .elf,
    });

    const kernelModule = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .optimize = optimize,
        .target = target,
        .code_model = .kernel,
    });
    const kernel = b.addExecutable(.{
        .name = "mewz.elf",
        .root_module = kernelModule,
        .linkage = .static,
        .use_llvm = true, // Needed for inline assembly due to a Zig compiler's bug
    });

    kernel.linker_script = b.path("src/x64.ld");
    kernel.root_module.addAssemblyFile(b.path("src/boot.S"));
    kernel.root_module.addAssemblyFile(b.path("src/interrupt.S"));
    kernel.root_module.addObjectFile(b.path("build/newlib/libc.a"));
    kernel.root_module.addObjectFile(b.path("build/lwip/libtcpip.a"));
    kernel.root_module.addObjectFile(b.path("build/lwip/liblwipcore.a"));
    kernel.root_module.addObjectFile(b.path("build/lwip/liblwipallapps.a"));
    kernel.root_module.addCSourceFile(.{ .file = b.path("src/c/newlib_support.c"), .flags = &.{ "-I", "submodules/newlib/newlib/libc/include" } });
    kernel.root_module.addCSourceFile(.{ .file = b.path("src/c/lwip_support.c"), .flags = &.{ "-I", "submodules/newlib/newlib/libc/include" } });
    if (params.obj_path) |p| {
        kernel.root_module.addObjectFile(b.path(p));
    }
    if (params.dir_path) |_| {
        kernel.root_module.addObjectFile(b.path("build/disk.o"));
    }
    kernel.root_module.addOptions("options", options);
    kernel.entry = .{ .symbol_name = "boot" };
    b.installArtifact(kernel);

    const kernel_step = b.step("kernel", "Build the kernel");
    kernel.step.dependOn(&newlib_build_cmd.step);
    kernel.step.dependOn(&lwip_build_cmd.step);
    if (params.dir_path) |p| {
        const fs_build_cmd = b.addSystemCommand(&[_][]const u8{ "./scripts/build-fs.sh", p });
        kernel.step.dependOn(&fs_build_cmd.step);
    }
    kernel_step.dependOn(&kernel.step);

    const rewrite_kernel_cmd = b.addSystemCommand(&[_][]const u8{"./scripts/rewrite-kernel.sh"});
    rewrite_kernel_cmd.step.dependOn(b.getInstallStep());

    const run_cmd_str = if (params.is_test)
        [_][]const u8{"./scripts/integration-test.sh"}
    else
        [_][]const u8{"./scripts/run-qemu.sh"};

    const run_cmd = b.addSystemCommand(&run_cmd_str);
    if (!params.is_test) {
        if (params.mount_path) |p| {
            run_cmd.addArg("--virtiofs");
            run_cmd.addArg(p);
        }
        if (params.guest_args) |a| {
            run_cmd.addArg("--args");
            run_cmd.addArg(a);
        }
    }
    run_cmd.step.dependOn(&rewrite_kernel_cmd.step);

    const run_step = b.step("run", "Run the kernel");
    run_step.dependOn(&run_cmd.step);

    const debug_cmd_str = run_cmd_str ++ [_][]const u8{
        "--debug",
    };

    const debug_cmd = b.addSystemCommand(&debug_cmd_str);
    if (!params.is_test) {
        if (params.mount_path) |p| {
            debug_cmd.addArg("--virtiofs");
            debug_cmd.addArg(p);
        }
        if (params.guest_args) |a| {
            debug_cmd.addArg("--args");
            debug_cmd.addArg(a);
        }
    }
    debug_cmd.step.dependOn(&rewrite_kernel_cmd.step);

    const debug_step = b.step("debug", "Debug the kernel");
    debug_step.dependOn(&debug_cmd.step);

    // Firecracker boots mewz.elf without rewrite-kernel.sh.
    const firecracker_cmd_str = if (params.is_test)
        [_][]const u8{"./scripts/integration-test-firecracker.sh"}
    else
        [_][]const u8{"./scripts/run-firecracker.sh"};

    const firecracker_cmd = b.addSystemCommand(&firecracker_cmd_str);
    if (!params.is_test) {
        if (params.guest_args) |a| {
            firecracker_cmd.addArg("--args");
            firecracker_cmd.addArg(a);
        }
    }
    firecracker_cmd.step.dependOn(b.getInstallStep());

    const firecracker_step = b.step("run-firecracker", "Run the kernel on Firecracker");
    if (params.mount_path != null) {
        const fail = b.addFail("-Dmount is not supported on Firecracker: it has no virtio-fs device");
        firecracker_step.dependOn(&fail.step);
    } else {
        firecracker_step.dependOn(&firecracker_cmd.step);
    }
}

fn createTestDir(b: *Build) !void {
    const io = b.graph.io;
    const cwd: std.Io.Dir = .cwd();
    cwd.createDirPath(io, TEST_DIR_PATH) catch {};
    var file = try cwd.createFile(io, TEST_DIR_PATH ++ "/test.txt", .{});
    defer file.close(io);
    try file.writeStreamingAll(io, "fd_read test");
}
