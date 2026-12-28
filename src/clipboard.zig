//! The clipboard of the desktop, through the programs that come with it. Not
//! every terminal lets an application write to the clipboard, and hardly any
//! lets it read.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const max_text = 4 * 1024 * 1024;
const Argv = []const []const u8;

/// Commands to try in this order. None by default, so that nothing but the
/// real program touches the clipboard of the user.
pub const Clipboard = struct {
    writers: []const Argv = &.{},
    readers: []const Argv = &.{},

    fn isSet(env: *const std.process.Environ.Map, name: []const u8) bool {
        const value = env.get(name) orelse return false;
        return value.len > 0;
    }

    pub fn detect(arena: Allocator, env: *const std.process.Environ.Map) !Clipboard {
        if (builtin.os.tag == .macos) return .{ .writers = &.{&.{"pbcopy"}}, .readers = &.{&.{"pbpaste"}} };
        var writers: std.ArrayList(Argv) = .empty;
        var readers: std.ArrayList(Argv) = .empty;
        if (isSet(env, "WAYLAND_DISPLAY")) {
            try writers.append(arena, &.{ "wl-copy", "--type", "text/plain;charset=utf-8" });
            try readers.append(arena, &.{ "wl-paste", "--no-newline", "--type", "text" });
        }
        if (isSet(env, "DISPLAY")) {
            try writers.appendSlice(arena, &.{ &.{ "xclip", "-selection", "clipboard", "-in" }, &.{ "xsel", "--clipboard", "--input" } });
            try readers.appendSlice(arena, &.{ &.{ "xclip", "-selection", "clipboard", "-out" }, &.{ "xsel", "--clipboard", "--output" } });
        }
        return .{ .writers = writers.items, .readers = readers.items };
    }

    /// Whether one of the programs took the text.
    pub fn write(self: Clipboard, io: Io, text: []const u8) bool {
        for (self.writers) |argv| if (tryWrite(io, argv, text) catch false) return true;
        return false;
    }

    fn tryWrite(io: Io, argv: Argv, text: []const u8) !bool {
        // Some stay in the background for as long as they own the clipboard.
        // They must not hold on to the terminal, or end with it.
        var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore, .pgid = 0 });
        defer child.kill(io);
        try child.stdin.?.writeStreamingAll(io, text);
        child.stdin.?.close(io);
        child.stdin = null;
        const term = try child.wait(io);
        return term == .exited and term.exited == 0;
    }

    /// The text on the clipboard, or null if there is none or no way to it.
    pub fn read(self: Clipboard, arena: Allocator, io: Io) ?[]const u8 {
        for (self.readers) |argv| {
            // The program that owns the clipboard may not answer.
            const result = std.process.run(arena, io, .{
                .argv = argv,
                .stdout_limit = .limited(max_text),
                .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
            }) catch continue;
            if (result.term == .exited and result.term.exited == 0 and result.stdout.len > 0) return result.stdout;
        }
        return null;
    }
};

const testing = std.testing;

test "programs that are missing or fail are passed over" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", a), "held" });
    const clipboard: Clipboard = .{
        .writers = &.{ &.{"agent-tui-no-such-program"}, &.{ "sh", "-c", "exit 1" }, &.{ "sh", "-c", "cat > \"$1\"", "sh", path } },
        .readers = &.{ &.{"agent-tui-no-such-program"}, &.{ "sh", "-c", "echo no; exit 1" }, &.{ "cat", path } },
    };
    try testing.expectEqual(null, clipboard.read(a, testing.io));
    try testing.expect(clipboard.write(testing.io, "one\ntwo"));
    try testing.expectEqualStrings("one\ntwo", clipboard.read(a, testing.io).?);
    try testing.expect(!(Clipboard{}).write(testing.io, "x"));
}

test "the programs fit the desktop" {
    if (builtin.os.tag == .macos) return;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(arena.allocator());
    try testing.expectEqual(0, (try Clipboard.detect(arena.allocator(), &env)).writers.len);
    try env.put("DISPLAY", ":0");
    try testing.expectEqualStrings("xclip", (try Clipboard.detect(arena.allocator(), &env)).readers[0][0]);
    try env.put("WAYLAND_DISPLAY", "wayland-0");
    try testing.expectEqualStrings("wl-paste", (try Clipboard.detect(arena.allocator(), &env)).readers[0][0]);
}
