//! Which provider is used, the API keys and the sizes of contexts, in a file that only the user can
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

/// The size that the user wants for the context of a model.
pub const Context = struct {
    kind: Kind,
    model: []const u8,
    tokens: usize,

    pub const min = 4096;
    pub const max = 16 * 1024 * 1024;
};

pub const Settings = struct {
    provider: Kind = .ollama,
    accounts: std.EnumArray(Kind, Account) = .initFill(.{}),
    contexts: []const Context = &.{},
};

const File = struct {
    provider: []const u8 = "",
    providers: std.json.ArrayHashMap(Entry) = .{},

    const Entry = struct {
        api_key: []const u8 = "",
        model: []const u8 = "",
        /// Tokens by the name of the model.
        contexts: ?std.json.ArrayHashMap(usize) = null,
    };
};

/// What is in the file, or the defaults if there is none.
pub fn load(arena: Allocator, io: Io, path: []const u8) !Settings {
    var settings: Settings = .{};
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return settings,
        else => return err,
    };
    const file = try std.json.parseFromSliceLeaky(File, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    var contexts: std.ArrayList(Context) = .empty;
    for (std.enums.values(Kind)) |kind| if (file.providers.map.get(@tagName(kind))) |entry| {
        const key = std.mem.trim(u8, entry.api_key, " \t\r\n");
        settings.accounts.set(kind, .{ .key = if (provider.isKey(key)) key else "", .model = entry.model });
        const sizes = entry.contexts orelse continue;
        for (sizes.map.keys(), sizes.map.values()) |model, tokens| {
            if (tokens >= Context.min and tokens <= Context.max) try contexts.append(arena, .{ .kind = kind, .model = model, .tokens = tokens });
        }
    };
    settings.contexts = contexts.items;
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
    settings.provider = current;
    settings.accounts.set(kind, account);
    try write(arena, io, path, settings);
}

/// Writes down the size of the context of one model, or that it has none of
/// its own.
pub fn saveContext(gpa: Allocator, io: Io, path: []const u8, kind: Kind, model: []const u8, tokens: ?usize) !void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var settings = try load(arena, io, path);
    var contexts: std.ArrayList(Context) = .empty;
    for (settings.contexts) |context| {
        if (context.kind != kind or !std.mem.eql(u8, context.model, model)) try contexts.append(arena, context);
    }
    if (tokens) |n| try contexts.append(arena, .{ .kind = kind, .model = model, .tokens = n });
    settings.contexts = contexts.items;
    try write(arena, io, path, settings);
}

fn write(arena: Allocator, io: Io, path: []const u8, settings: Settings) !void {
    var file: File = .{ .provider = @tagName(settings.provider) };
    for (std.enums.values(Kind)) |each| {
        const known = settings.accounts.get(each);
        var sizes: std.json.ArrayHashMap(usize) = .{};
        for (settings.contexts) |context| if (context.kind == each) try sizes.map.put(arena, context.model, context.tokens);
        const has_sizes = sizes.map.count() > 0;
        if (known.key.len + known.model.len > 0 or has_sizes)
            try file.providers.map.put(arena, @tagName(each), .{ .api_key = known.key, .model = known.model, .contexts = if (has_sizes) sizes else null });
    }
    const text = try std.json.Stringify.valueAlloc(arena, file, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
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

    // The sizes stay when the account changes, and the other way around.
    try saveContext(testing.allocator, testing.io, path, .openai, "gpt", 64_000);
    try saveContext(testing.allocator, testing.io, path, .ollama, "tiny:1b", 8192);
    try saveContext(testing.allocator, testing.io, path, .openai, "gpt", 100_000);
    try save(testing.allocator, testing.io, path, .anthropic, .openai, .{ .key = "sk-3" });
    const sized = try load(a, testing.io, path);
    try testing.expectEqual(.anthropic, sized.provider);
    try testing.expectEqualStrings("sk-3", sized.accounts.get(.openai).key);
    try testing.expectEqual(2, sized.contexts.len);
    try testing.expectEqualStrings("tiny:1b", sized.contexts[0].model);
    try testing.expectEqual(100_000, sized.contexts[1].tokens);
    try saveContext(testing.allocator, testing.io, path, .openai, "gpt", null);
    try testing.expectEqual(1, (try load(a, testing.io, path)).contexts.len);

    // Without its key it cannot be used.
    try save(testing.allocator, testing.io, path, .anthropic, .anthropic, .{});
    try testing.expectEqual(.ollama, (try load(a, testing.io, path)).provider);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config/settings.json", .data = "{" });
    try testing.expectError(error.UnexpectedEndOfInput, save(testing.allocator, testing.io, path, .ollama, .ollama, .{}));
}
