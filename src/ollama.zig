//! Ollama's own API. The body of a request is written by `Chat.write`.

const std = @import("std");
const clean = @import("clean.zig");
const client = @import("client.zig");
const Allocator = std.mem.Allocator;

/// The address of a server as `OLLAMA_HOST` allows it, such as `mac:11434`.
pub fn baseUrl(arena: Allocator, host: []const u8) ![]const u8 {
    const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, host, " "), "/");
    const with_scheme = if (std.mem.indexOf(u8, trimmed, "://") != null) trimmed else try std.fmt.allocPrint(arena, "http://{s}", .{trimmed});
    const uri = try std.Uri.parse(with_scheme);
    const name = (uri.host orelse return error.MissingHost).percent_encoded;
    if (name.len == 0) return error.MissingHost;
    if (uri.port != null or std.mem.eql(u8, uri.scheme, "https")) return with_scheme;
    // What the server listens on is no address to connect to.
    const reachable = if (std.mem.eql(u8, name, "0.0.0.0")) "127.0.0.1" else name;
    return std.fmt.allocPrint(arena, "{s}://{s}:11434{s}", .{ uri.scheme, reachable, uri.path.percent_encoded });
}

const Chunk = struct {
    message: struct {
        thinking: ?[]const u8 = null,
        content: ?[]const u8 = null,
        tool_calls: ?[]const struct {
            function: struct { name: []const u8, arguments: std.json.Value = .null },
        } = null,
    } = .{},
    done: bool = false,
    done_reason: ?[]const u8 = null,
    prompt_eval_count: usize = 0,
    eval_count: usize = 0,
    @"error": ?[]const u8 = null,
};

/// Reads a line of the reply. Returns whether that was the last one.
pub fn read(turn: *client.Turn, scratch: Allocator, line: []const u8) !bool {
    const chunk = try std.json.parseFromSliceLeaky(Chunk, scratch, line, .{ .ignore_unknown_fields = true });
    if (chunk.@"error") |message| return turn.fail(message);
    try turn.add(scratch, chunk.message.thinking orelse "", chunk.message.content orelse "");
    for (chunk.message.tool_calls orelse &.{}) |call| {
        const args = switch (call.function.arguments) {
            .object => try std.json.Stringify.valueAlloc(scratch, call.function.arguments, .{}),
            // Some models give the object as text.
            .string => |text| text,
            else => "{}",
        };
        _ = try turn.addCall(scratch, .{ .name = call.function.name, .args = args });
    }
    if (!chunk.done) return false;
    turn.prompt_tokens = chunk.prompt_eval_count;
    turn.reply_tokens = chunk.eval_count;
    if (std.mem.eql(u8, chunk.done_reason orelse "", "length")) turn.cut_off = .context;
    return true;
}

pub fn find(lookup: *client.Lookup) !void {
    const arena = lookup.arena.allocator();
    const Tags = struct { models: []const struct { name: []const u8 } };
    const tags = try lookup.ask(Tags, "/api/tags", null) orelse return;
    const names = try arena.alloc([]const u8, tags.models.len);
    for (names, tags.models) |*name, model| name.* = try clean.plain(arena, model.name);
    lookup.models = names;
    if (!lookup.choose("Ollama has no models yet. Get one with: ollama pull <model>")) return;
    const Show = struct { capabilities: []const []const u8 = &.{} };
    const body = try std.json.Stringify.valueAlloc(arena, .{ .model = lookup.model }, .{});
    const show = try lookup.ask(Show, "/api/show", body) orelse return;
    // Older versions do not tell.
    lookup.traits.blind = show.capabilities.len > 0;
    for (show.capabilities) |capability| {
        if (std.mem.eql(u8, capability, "vision")) lookup.traits.blind = false;
        if (std.mem.eql(u8, capability, "thinking")) lookup.traits.thinks = true;
        if (std.mem.eql(u8, capability, "tools")) lookup.traits.has_tools = true;
    }
}

const testing = std.testing;

test "addresses" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "127.0.0.1", "http://127.0.0.1:11434" },
        .{ "mac:1234", "http://mac:1234" },
        .{ "0.0.0.0", "http://127.0.0.1:11434" },
        .{ "http://mac/", "http://mac:11434" },
        .{ "https://example.com", "https://example.com" },
    }) |case| try testing.expectEqualStrings(case[1], try baseUrl(arena.allocator(), case[0]));
    try testing.expectError(error.InvalidFormat, baseUrl(arena.allocator(), ""));
}
