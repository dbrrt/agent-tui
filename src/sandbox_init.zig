//! What runs first in the sandbox: gives up the rest of its rights, opens the
//! port that leads to the proxy, and starts the command.

const std = @import("std");
const builtin = @import("builtin");
const sandbox = @import("sandbox.zig");
const linux = std.os.linux;
const Io = std.Io;

/// Returns the exit code of the command.
pub fn run(io: Io, argv: []const []const u8) !u8 {
    if (builtin.os.tag != .linux or argv.len == 0) return 2;
    try restrict();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(sandbox.port) };
    var server = try address.listen(io, .{ .reuse_address = true });
    var forwarder = try io.concurrent(forward, .{ io, &server });
    defer forwarder.cancel(io);
    var child = std.process.spawn(io, .{ .argv = argv }) catch |err| {
        std.debug.print("{s}: {t}\n", .{ argv[0], err });
        return 127;
    };
    return switch (try child.wait(io)) {
        .exited => |code| code,
        .signal => |signal| 128 +| @as(u8, @truncate(@intFromEnum(signal))),
        else => 1,
    };
}

fn forward(io: Io, server: *Io.net.Server) void {
    var connections: Io.Group = .init;
    defer connections.cancel(io);
    while (true) {
        const client = server.accept(io) catch |err| switch (err) {
            error.Canceled => return,
            else => {
                io.sleep(.fromMilliseconds(100), .awake) catch return;
                continue;
            },
        };
        connections.concurrent(io, connect, .{ io, client }) catch client.close(io);
    }
}

fn connect(io: Io, client: Io.net.Stream) Io.Cancelable!void {
    defer client.close(io);
    const address = Io.net.UnixAddress.init(sandbox.inside_socket) catch return;
    const proxy = address.connect(io) catch |err| return if (err == error.Canceled) error.Canceled;
    defer proxy.close(io);
    var buffer: [16 * 1024]u8 = undefined;
    var reader = client.reader(io, &buffer);
    sandbox.relay(io, client, &reader.interface, proxy) catch {};
}

// --- System calls ---

/// One instruction of a filter, as the kernel wants it.
const Instruction = extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 };
const Program = extern struct { len: u16, filter: [*]const Instruction };

const load = 0x20;
const jump_equal = 0x15;
const jump_at_least = 0x35;
const jump_any_bit = 0x45;
const give = 0x06;

const allow = 0x7fff_0000;
const kill = 0x8000_0000;
const fail = 0x0005_0000;

/// What a tool for development has no use for, and what holes in the kernel
/// are often found in. Those that a system does not have are left out.
const denied = [_][]const u8{
    "init_module",       "finit_module",      "delete_module",    "kexec_load",        "kexec_file_load",
    "bpf",               "perf_event_open",   "mount",            "umount2",           "pivot_root",
    "chroot",            "open_tree",         "move_mount",       "fsopen",            "fsconfig",
    "fsmount",           "fspick",            "mount_setattr",    "swapon",            "swapoff",
    "reboot",            "settimeofday",      "clock_settime",    "clock_adjtime",     "adjtimex",
    "setns",             "unshare",           "acct",             "add_key",           "request_key",
    "keyctl",            "iopl",              "ioperm",           "quotactl",          "quotactl_fd",
    "kcmp",              "process_vm_writev", "process_vm_readv", "lookup_dcookie",    "name_to_handle_at",
    "open_by_handle_at", "io_uring_setup",    "io_uring_enter",   "io_uring_register", "userfaultfd",
};

const architecture: u32 = switch (builtin.cpu.arch) {
    .x86_64 => 0xc000_003e,
    .aarch64 => 0xc000_00b7,
    else => 0,
};

const filter = filter: {
    @setEvalBranchQuota(200_000);
    const nr = 0;
    const arch = 4;
    const arg0 = 16;
    const arg1 = 24;
    const new_user_namespace = 0x1000_0000;
    const push_input = 0x5412;
    var list: []const Instruction = &.{
        .{ .code = load, .k = arch },
        .{ .code = jump_equal, .jt = 1, .k = architecture },
        .{ .code = give, .k = kill },
        .{ .code = load, .k = nr },
    };
    // The same calls under other numbers.
    if (builtin.cpu.arch == .x86_64) list = list ++ [_]Instruction{ .{ .code = jump_at_least, .jf = 1, .k = 0x4000_0000 }, .{ .code = give, .k = kill } };
    for (denied) |name| if (@hasField(linux.SYS, name)) {
        list = list ++ [_]Instruction{ .{ .code = jump_equal, .jf = 1, .k = @intFromEnum(@field(linux.SYS, name)) }, .{ .code = give, .k = fail | @as(u32, @intFromEnum(linux.E.PERM)) } };
    };
    list = list ++ [_]Instruction{
        // Its flags cannot be seen here. Without it, programs use `clone`.
        .{ .code = jump_equal, .jf = 1, .k = @intFromEnum(linux.SYS.clone3) },
        .{ .code = give, .k = fail | @as(u32, @intFromEnum(linux.E.NOSYS)) },
        .{ .code = jump_equal, .jf = 3, .k = @intFromEnum(linux.SYS.clone) },
        .{ .code = load, .k = arg0 },
        .{ .code = jump_any_bit, .jf = 4, .k = new_user_namespace },
        .{ .code = give, .k = fail | @as(u32, @intFromEnum(linux.E.PERM)) },
        // Types into the terminal of the user.
        .{ .code = jump_equal, .jf = 2, .k = @intFromEnum(linux.SYS.ioctl) },
        .{ .code = load, .k = arg1 },
        .{ .code = jump_equal, .jt = 1, .k = push_input },
        .{ .code = give, .k = allow },
        .{ .code = give, .k = fail | @as(u32, @intFromEnum(linux.E.PERM)) },
    };
    break :filter list[0..list.len].*;
};

fn restrict() !void {
    if (architecture == 0) return error.UnsupportedArchitecture;
    const no_new_rights = linux.prctl(@intFromEnum(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0);
    if (linux.errno(no_new_rights) != .SUCCESS) return error.CannotRestrict;
    const program: Program = .{ .len = filter.len, .filter = &filter };
    // Also for the threads that run already.
    const for_all_threads = 1;
    const result = linux.seccomp(1, for_all_threads, &program);
    if (result != 0) return error.CannotRestrict;
}
