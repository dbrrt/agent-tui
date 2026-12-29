//! Keeps conversations on disk, to go on with them later. Each is a file of
//! two lines: what a list needs, and the conversation itself.

const std = @import("std");
const chat_mod = @import("chat.zig");
const clean = @import("clean.zig");
const Image = @import("image.zig").Image;
const tools = @import("tools.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Chat = chat_mod.Chat;
const Entry = chat_mod.Entry;

const version = 1;
const suffix = ".json";
const max_file = 256 * 1024 * 1024;
const max_title = 120;

/// What is said here is nobody else's business.
const private_file: Io.File.Permissions = @enumFromInt(0o600);
const private_dir: Io.File.Permissions = @enumFromInt(0o700);

const Head = struct { version: u32, title: []const u8 };

const Body = struct {
    root: []const u8 = "",
    context_used: usize = 0,
    start: usize = 0,
    summary: []const u8 = "",
    /// What Claude Code calls its side of it.
    agent: []const u8 = "",
    entries: []const Saved,
};

const Saved = struct {
    kind: Entry.Kind,
    text: []const u8 = "",
    images: []const Image = &.{},
    thinking: []const u8 = "",
    thinking_ms: i64 = 0,
    name: []const u8 = "",
    args: []const u8 = "",
    id: []const u8 = "",
    raw: []const u8 = "",
    origin: []const u8 = "",
    diff: []const u8 = "",
    state: Entry.State = .ok,
};

pub const Item = struct {
    id: []const u8,
    title: []const u8,
    /// When it was last written, in milliseconds since 1970.
    time_ms: i64,
};

pub const Loaded = struct { chat: Chat, context_used: usize };

/// Where the conversations about a project are.
pub fn folder(arena: Allocator, state: []const u8, root: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(root, &digest, .{});
    return std.fmt.allocPrint(arena, "{s}/conversations/{x}", .{ state, digest[0..12] });
}

/// A name for a new conversation. Later ones sort after earlier ones.
pub fn newId(arena: Allocator, io: Io) ![]const u8 {
    // Two of them may start at the same moment.
    var random: [4]u8 = undefined;
    io.random(&random);
    const time: u64 = @intCast(@max(Io.Clock.real.now(io).toMilliseconds(), 0));
    return std.fmt.allocPrint(arena, "{d:0>14}-{x}", .{ time, &random });
}

/// Replaces a file as a whole, so that there is never half of one.
pub fn writePrivate(io: Io, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| _ = try Io.Dir.cwd().createDirPathStatus(io, dir, private_dir);
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .permissions = private_file, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, data);
    try file.replace(io);
}

pub fn save(gpa: Allocator, io: Io, dir: []const u8, id: []const u8, root: []const u8, chat: *const Chat, context_used: usize) !void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const entries = try arena.alloc(Saved, chat.entries.items.len);
    for (entries, chat.entries.items) |*to, from| to.* = .{
        .kind = from.kind,
        .text = from.text.items,
        .images = from.images,
        .thinking = from.thinking.items,
        .thinking_ms = from.thinking_ms,
        .name = from.call.name,
        .args = from.call.args,
        .id = from.call.id,
        .raw = from.raw,
        .origin = from.origin,
        .diff = from.diff,
        .state = from.state,
    };
    var out: Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(Head{ .version = version, .title = title(chat) }, .{}, &out.writer);
    try out.writer.writeByte('\n');
    try std.json.Stringify.value(Body{
        .root = root,
        .context_used = context_used,
        .start = chat.start,
        .summary = chat.summary,
        .agent = chat.agent,
        .entries = entries,
    }, .{}, &out.writer);
    try out.writer.writeByte('\n');
    try writePrivate(io, try std.fmt.allocPrint(arena, "{s}/{s}" ++ suffix, .{ dir, id }), out.written());
}

/// The first line of the first question.
fn title(chat: *const Chat) []const u8 {
    for (chat.entries.items) |entry| {
        if (entry.kind != .user) continue;
        const text = entry.text.items;
        const line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        var end = @min(line.len, max_title);
        while (end > 0 and end < line.len and line[end] & 0xc0 == 0x80) end -= 1;
        return line[0..end];
    }
    return "";
}

/// The conversations in a directory, the latest first. Files that are
/// something else are left out.
pub fn list(arena: Allocator, io: Io, dir_path: []const u8) ![]Item {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);
    var items: std.ArrayList(Item) = .empty;
    var files = dir.iterate();
    while (try files.next(io)) |file| {
        if (file.kind != .file or !std.mem.endsWith(u8, file.name, suffix)) continue;
        const stat = dir.statFile(io, file.name, .{}) catch continue;
        // A character takes at most six bytes in JSON.
        var buffer: [max_title * 6 + 256]u8 = undefined;
        const start = dir.readFile(io, file.name, &buffer) catch continue;
        const end = std.mem.indexOfScalar(u8, start, '\n') orelse continue;
        const head = std.json.parseFromSliceLeaky(Head, arena, start[0..end], .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
        if (head.version != version) continue;
        try items.append(arena, .{
            .id = try arena.dupe(u8, file.name[0 .. file.name.len - suffix.len]),
            .title = try clean.withoutTabs(arena, try clean.plain(arena, head.title)),
            .time_ms = stat.mtime.toMilliseconds(),
        });
    }
    std.mem.sort(Item, items.items, {}, struct {
        fn less(_: void, a: Item, b: Item) bool {
            return if (a.time_ms != b.time_ms) a.time_ms > b.time_ms else std.mem.lessThan(u8, b.id, a.id);
        }
    }.less);
    return items.items;
}

pub fn load(gpa: Allocator, io: Io, dir: []const u8, id: []const u8) !Loaded {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const path = try std.fmt.allocPrint(arena, "{s}/{s}" ++ suffix, .{ dir, id });
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file));
    const end = std.mem.indexOfScalar(u8, bytes, '\n') orelse return error.NotAConversation;
    const body = try std.json.parseFromSliceLeaky(Body, arena, bytes[end + 1 ..], .{ .ignore_unknown_fields = true });

    var chat: Chat = .init(gpa);
    errdefer chat.deinit();
    for (body.entries) |saved| {
        const own = chat.arena.allocator();
        if (saved.kind == .tool) {
            // They go into a request as they are.
            const value = std.json.parseFromSliceLeaky(std.json.Value, arena, saved.args, .{}) catch .null;
            try chat.addCall(.{ .name = saved.name, .args = if (value == .object) saved.args else "{}", .id = saved.id });
            const entry = chat.last().?;
            entry.diff = try own.dupe(u8, saved.diff);
            entry.state = saved.state;
            if (entry.isOpen()) {
                try chat.finishCall(entry, .rejected, "Interrupted. It may have been done in part.");
            } else try chat.finishCall(entry, saved.state, saved.text);
        } else {
            const entry = try chat.add(saved.kind, saved.text);
            try entry.thinking.appendSlice(own, saved.thinking);
            entry.thinking_ms = saved.thinking_ms;
            const images = try own.alloc(Image, saved.images.len);
            for (images, saved.images) |*to, from| to.* = try from.dupe(own);
            entry.images = images;
            const raw = if (saved.raw.len > 0) std.json.parseFromSliceLeaky(std.json.Value, arena, saved.raw, .{}) catch .null else .null;
            if (raw == .array) {
                entry.raw = try own.dupe(u8, saved.raw);
                entry.origin = try own.dupe(u8, saved.origin);
            }
        }
    }
    chat.summary = try chat.arena.allocator().dupe(u8, body.summary);
    chat.agent = try chat.arena.allocator().dupe(u8, body.agent);
    chat.start = @min(body.start, chat.entries.items.len);
    return .{ .chat = chat, .context_used = body.context_used };
}

const testing = std.testing;

test "a conversation comes back as it was" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const dir = try folder(a, state, "/some/project");
    try testing.expectEqual(0, (try list(a, testing.io, dir)).len);

    var chat: Chat = .init(testing.allocator);
    defer chat.deinit();
    _ = try chat.add(.user, "before");
    try chat.compact("the summary");
    (try chat.add(.user, "do \"it\"\tnow")).images = &.{.{ .marker = "[a.png]", .mime = "image/png", .data = "AAAA" }};
    const said = try chat.add(.assistant, "Sure.");
    try said.thinking.appendSlice(chat.arena.allocator(), "hm");
    said.thinking_ms = 1500;
    said.raw = "[{\"type\":\"text\"}]";
    said.origin = "someone";
    try chat.addCall(.{ .name = "edit_file", .args = "{\"path\":\"a\"}", .id = "call-1" });
    chat.last().?.diff = "@@ -1 +1 @@\n-a\n+b\n";
    try chat.finishCall(chat.last().?, .ok, "The file was changed.");
    try chat.addCall(.{ .name = "bash", .args = "{\"command\":\"ls\"}" });
    chat.last().?.state = .running;
    try save(testing.allocator, testing.io, dir, "1", "/some/project", &chat, 321);

    const items = try list(a, testing.io, dir);
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("before", items[0].title);
    const path = try std.fmt.allocPrint(a, "{s}/1.json", .{dir});
    const stat = try Io.Dir.cwd().statFile(testing.io, path, .{});
    try testing.expectEqual(0o600, @intFromEnum(stat.permissions) & 0o777);

    var loaded = try load(testing.allocator, testing.io, dir, items[0].id);
    defer loaded.chat.deinit();
    try testing.expectEqual(321, loaded.context_used);
    // Nobody waits for the open call any more.
    try chat.finishCall(chat.last().?, .rejected, "Interrupted. It may have been done in part.");
    const request: chat_mod.Request = .{ .model = "m", .system = "S", .context = 4096, .think = true, .tools = null };
    try testing.expectEqualStrings(try chat.write(a, request), try loaded.chat.write(a, request));
    const image = loaded.chat.entries.items[1].images[0];
    try testing.expectEqualStrings("[a.png]", image.marker);
    try testing.expectEqualStrings("image/png", image.mime);
    const edit = loaded.chat.entries.items[3];
    try testing.expectEqualStrings("a", edit.subject);
    try testing.expectEqualStrings("call-1", edit.call.id);
    try testing.expectEqualStrings("[{\"type\":\"text\"}]", loaded.chat.entries.items[2].raw);
    try testing.expectEqualStrings("someone", loaded.chat.entries.items[2].origin);
    try testing.expectEqualStrings("@@ -1 +1 @@\n-a\n+b\n", edit.diff);
    try testing.expectEqual(.rejected, loaded.chat.last().?.state);
    try testing.expectEqual(1500, loaded.chat.entries.items[2].thinking_ms);
}

test "files that are no conversations" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    for ([_][2][]const u8{
        .{ "empty.json", "" },
        .{ "text.json", "hello\nthere\n" },
        .{ "later.json", "{\"version\":2,\"title\":\"x\"}\n{}\n" },
        .{ "notes.txt", "{\"version\":1,\"title\":\"x\"}\n{}\n" },
        .{ "cut.json", "{\"version\":1,\"title\":\"cut\"}\n{\"entries\":[" },
    }) |file| try tmp.dir.writeFile(testing.io, .{ .sub_path = file[0], .data = file[1] });
    const items = try list(a, testing.io, dir);
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("cut", items[0].title);
    try testing.expectError(error.UnexpectedEndOfInput, load(testing.allocator, testing.io, dir, "cut"));
    try testing.expectError(error.FileNotFound, load(testing.allocator, testing.io, dir, "none"));
}
