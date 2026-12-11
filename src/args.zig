const std = @import("std");

const max_argc = 64;
// Same as COMMAND_LINE_SIZE on x86 Linux.
const max_cmdline_len = 2048;

var cmdline_storage: [max_cmdline_len]u8 = undefined;
var argv_storage: [max_argc][]const u8 = undefined;
var argc: usize = 0;

/// Parse guest command-line arguments from the multiboot cmdline.
///
/// Only tokens after a `--` separator become guest argv. Kernel parameters
/// (`ip=10.0.2.15/24`, etc.) must appear before `--`. A token in double or single quotes may contain spaces.
pub fn init(boot_cmdline: []const u8) void {
    const cmdline_len = @min(boot_cmdline.len, max_cmdline_len);
    @memcpy(cmdline_storage[0..cmdline_len], boot_cmdline[0..cmdline_len]);
    const cmdline = cmdline_storage[0..cmdline_len];
    argc = 0;
    var after_separator = false;
    var i: usize = 0;
    while (i < cmdline.len) {
        if (cmdline[i] == ' ') {
            i += 1;
            continue;
        }
        var part: []const u8 = undefined;
        if (cmdline[i] == '"' or cmdline[i] == '\'') {
            const end = std.mem.indexOfScalarPos(u8, cmdline, i + 1, cmdline[i]) orelse cmdline.len;
            part = cmdline[i + 1 .. end];
            i = end + 1;
        } else {
            const end = std.mem.indexOfScalarPos(u8, cmdline, i, ' ') orelse cmdline.len;
            part = cmdline[i..end];
            i = end;
        }
        if (!after_separator and std.mem.eql(u8, part, "--")) {
            after_separator = true;
            continue;
        }
        if (!after_separator) continue;
        if (argc >= max_argc) break;
        argv_storage[argc] = part;
        argc += 1;
    }
}

pub fn getArgc() usize {
    return argc;
}

pub fn getArgv() []const []const u8 {
    return argv_storage[0..argc];
}

pub fn argvBufSize() usize {
    var size: usize = 0;
    for (getArgv()) |arg| {
        size += arg.len + 1;
    }
    return size;
}
