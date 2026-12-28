//! Which provider is used, and the API keys, in a file that only the user can
//! read.

const std = @import("std");
const provider = @import("provider.zig");
const store = @import("store.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Kind = provider.Kind;

pub const Account = struct {
    key: []const u8 = "",
    /// The model that was chosen last, or empty.
    model: []const u8 = "",
};

pub const Settings = struct {
    provider: Kind = .ollama,
    accounts: std.EnumArray(Kind, Account) = .initFill(.{}),
};

const File = struct {
    provider: []const u8 = "",
    providers: std.json.ArrayHashMap(Entry) = .{},

    const Entry = struct { api_key: []const u8 = "", model: []const u8 = "" };
};

/// What is in the file, or the defaults if there is none.
pub fn load(arena: Allocator, io: Io, path: []const u8) !Settings {
    var settings: Settings = .{};
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return settings,
        else => return err,
    };
    const file = try std.json.parseFromSliceLeaky(File, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    for (std.enums.values(Kind)) |kind| if (file.providers.map.get(@tagName(kind))) |entry| {
        const key = std.mem.trim(u8, entry.api_key, " \t\r\n");
        settings.accounts.set(kind, .{ .key = if (provider.isKey(key)) key else "", .model = entry.model });
    };
    const chosen = std.meta.stringToEnum(Kind, file.provider) orelse .ollama;
    if (!chosen.needsKey() or settings.accounts.get(chosen).key.len > 0) settings.provider = chosen;
    return settings;
}

/// Writes down the provider in use and one of the accounts. The others stay as
/// they are in the file, which another terminal may have changed.
pub fn save(gpa: Allocator, io: Io, path: []const u8, current: Kind, kind: Kind, account: Account) !void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var settings = try load(arena, io, path);
    settings.accounts.set(kind, account);
    var file: File = .{ .provider = @tagName(current) };
    for (std.enums.values(Kind)) |each| {
        const known = settings.accounts.get(each);
        if (known.key.len + known.model.len > 0) try file.providers.map.put(arena, @tagName(each), .{ .api_key = known.key, .model = known.model });
    }
    const text = try std.json.Stringify.valueAlloc(arena, file, .{ .whitespace = .indent_2 });
    try store.writePrivate(io, path, try std.mem.concat(arena, u8, &.{ text, "\n" }));
}

const testing = std.testing;

test "settings come back, and only the user can read them" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", a), "config", "settings.json" });
    try testing.expectEqual(.ollama, (try load(a, testing.io, path)).provider);

    try save(testing.allocator, testing.io, path, .openai, .openai, .{ .key = "sk-1", .model = "gpt" });
    try save(testing.allocator, testing.io, path, .anthropic, .anthropic, .{ .key = "sk-2" });
    const stat = try Io.Dir.cwd().statFile(testing.io, path, .{});
    try testing.expectEqual(0o600, @intFromEnum(stat.permissions) & 0o777);
    const settings = try load(a, testing.io, path);
    try testing.expectEqual(.anthropic, settings.provider);
    try testing.expectEqualStrings("sk-1", settings.accounts.get(.openai).key);
    try testing.expectEqualStrings("gpt", settings.accounts.get(.openai).model);
    try testing.expectEqualStrings("sk-2", settings.accounts.get(.anthropic).key);

    // Without its key it cannot be used.
    try save(testing.allocator, testing.io, path, .anthropic, .anthropic, .{});
    try testing.expectEqual(.ollama, (try load(a, testing.io, path)).provider);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config/settings.json", .data = "{" });
    try testing.expectError(error.UnexpectedEndOfInput, save(testing.allocator, testing.io, path, .ollama, .ollama, .{}));
}
