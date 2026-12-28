//! The Messages API of Anthropic.

const std = @import("std");
const chat_mod = @import("chat.zig");
const clean = @import("clean.zig");
const client = @import("client.zig");
const provider = @import("provider.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Enough for a long file, and it does not take too much of the context.
const max_output = 32_000;

pub fn write(arena: Allocator, chat: *const chat_mod.Chat, request: chat_mod.Request) ![]u8 {
    var out: Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginObject();
    try js.objectField("model");
    try js.write(request.model);
    try js.objectField("max_tokens");
    try js.write(if (request.max_output > 0) @min(request.max_output, max_output) else max_output);
    try js.objectField("stream");
    try js.write(true);
    // Each request repeats the conversation, which is much cheaper this way.
    try js.objectField("cache_control");
    try js.write(.{ .type = "ephemeral" });
    if (request.think) |think| {
        try js.objectField("thinking");
        if (think) try js.write(.{ .type = "adaptive", .display = "summarized" }) else try js.write(.{ .type = "disabled" });
    }
    try js.objectField("system");
    try js.write(request.system);
    if (request.tools) |definitions| if (!request.summarize) {
        try js.objectField("tools");
        try provider.writeTools(&js, arena, definitions, .{}, "input_schema");
    };
    try js.objectField("messages");
    try js.beginArray();
    for (try chat.steps(arena, .{
        .origin = try provider.origin(.anthropic, arena, request),
        .unbroken = true,
        .calls_in_words = request.summarize,
        .summarize = request.summarize,
    })) |step| switch (step) {
        .user => |user| if (user.images.len == 0) try js.write(.{ .role = "user", .content = user.text }) else {
            try js.beginObject();
            try js.objectField("role");
            try js.write("user");
            try js.objectField("content");
            try js.beginArray();
            for (user.images) |image| try js.write(.{ .type = "image", .source = .{ .type = "base64", .media_type = image.mime, .data = image.data } });
            try js.write(.{ .type = "text", .text = user.text });
            try js.endArray();
            try js.endObject();
        },
        .reply => |reply| {
            // Text that is only blank is refused.
            const has_text = !isBlank(reply.text);
            if (reply.raw.len == 0 and !has_text and reply.calls.len == 0) continue;
            try js.beginObject();
            try js.objectField("role");
            try js.write("assistant");
            try js.objectField("content");
            if (reply.raw.len > 0) try chat_mod.raw(&js, reply.raw) else {
                try js.beginArray();
                if (has_text) try js.write(.{ .type = "text", .text = reply.text });
                for (reply.calls, 0..) |call, i| try writeCall(&js, try reply.callId(arena, i), call.call.name, call.call.args);
                try js.endArray();
            }
            try js.endObject();
            if (reply.calls.len == 0) continue;
            try js.beginObject();
            try js.objectField("role");
            try js.write("user");
            try js.objectField("content");
            try js.beginArray();
            for (reply.calls, 0..) |call, i| try js.write(.{
                .type = "tool_result",
                .tool_use_id = try reply.callId(arena, i),
                .content = call.text.items,
                .is_error = call.state != .ok,
            });
            try js.endArray();
            try js.endObject();
        },
    };
    try js.endArray();
    try js.endObject();
    return out.written();
}

fn isBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len == 0;
}

fn writeCall(js: *std.json.Stringify, id: []const u8, name: []const u8, args: []const u8) !void {
    try js.beginObject();
    try js.objectField("type");
    try js.write("tool_use");
    try js.objectField("id");
    try js.write(id);
    try js.objectField("name");
    try js.write(name);
    try js.objectField("input");
    try chat_mod.raw(js, args);
    try js.endObject();
}

const Event = struct {
    type: []const u8 = "",
    content_block: Value = .null,
    delta: struct {
        type: []const u8 = "",
        text: []const u8 = "",
        thinking: []const u8 = "",
        signature: []const u8 = "",
        partial_json: []const u8 = "",
        stop_reason: ?[]const u8 = null,
    } = .{},
    message: struct { usage: Usage = .{} } = .{},
    usage: Usage = .{},
    @"error": struct { message: []const u8 = "" } = .{},

    const Usage = struct {
        input_tokens: ?usize = null,
        cache_creation_input_tokens: ?usize = null,
        cache_read_input_tokens: ?usize = null,
        output_tokens: ?usize = null,
    };
};

/// Reads an event of the reply. Returns whether that was the last one.
pub fn read(turn: *client.Turn, scratch: Allocator, line: []const u8) !bool {
    const event = try std.json.parseFromSliceLeaky(Event, scratch, line, .{ .ignore_unknown_fields = true });
    const is = struct {
        fn is(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.is;
    if (is(event.type, "error")) return turn.fail(event.@"error".message);
    if (is(event.type, "message_start")) {
        const usage = event.message.usage;
        turn.prompt_tokens = (usage.input_tokens orelse 0) + (usage.cache_creation_input_tokens orelse 0) + (usage.cache_read_input_tokens orelse 0);
    } else if (is(event.type, "content_block_start")) {
        try turn.startBlock(event.content_block);
        const kind = client.string(event.content_block, "type");
        if (is(kind, "text")) try turn.add(scratch, "", client.string(event.content_block, "text"));
    } else if (is(event.type, "content_block_delta")) {
        const arena = turn.arena.allocator();
        const block = turn.lastBlock() orelse return error.UnexpectedToken;
        try block.text.appendSlice(arena, event.delta.text);
        try block.text.appendSlice(arena, event.delta.thinking);
        try block.text.appendSlice(arena, event.delta.partial_json);
        try block.signature.appendSlice(arena, event.delta.signature);
        try turn.add(scratch, event.delta.thinking, event.delta.text);
    } else if (is(event.type, "message_delta")) {
        if (event.usage.output_tokens) |tokens| turn.reply_tokens = tokens;
        const reason = event.delta.stop_reason orelse "";
        if (is(reason, "max_tokens")) turn.cut_off = .length;
        if (is(reason, "model_context_window_exceeded")) turn.cut_off = .context;
        if (is(reason, "refusal")) return turn.fail("The model declined to answer this.");
    } else if (is(event.type, "message_stop")) {
        try finish(turn, scratch);
        return true;
    }
    return false;
}

/// Puts the blocks together again as they have to go back.
fn finish(turn: *client.Turn, scratch: Allocator) !void {
    var out: Io.Writer.Allocating = .init(turn.arena.allocator());
    var js: std.json.Stringify = .{ .writer = &out.writer };
    var complete = true;
    try js.beginArray();
    for (turn.blocks.items) |block| {
        const kind = client.string(block.start, "type");
        if (std.mem.eql(u8, kind, "text")) {
            const text = try std.mem.concat(scratch, u8, &.{ client.string(block.start, "text"), block.text.items });
            if (!isBlank(text)) try js.write(.{ .type = "text", .text = text });
        } else if (std.mem.eql(u8, kind, "thinking")) {
            try js.write(.{
                .type = "thinking",
                .thinking = try std.mem.concat(scratch, u8, &.{ client.string(block.start, "thinking"), block.text.items }),
                .signature = try std.mem.concat(scratch, u8, &.{ client.string(block.start, "signature"), block.signature.items }),
            });
        } else if (std.mem.eql(u8, kind, "tool_use")) {
            const args = if (block.text.items.len > 0) block.text.items else "{}";
            const call = try turn.addCall(scratch, .{
                .id = client.string(block.start, "id"),
                .name = client.string(block.start, "name"),
                .args = args,
            }) orelse {
                complete = false;
                continue;
            };
            try writeCall(&js, call.id, call.name, call.args);
        } else try js.write(block.start);
    }
    try js.endArray();
    if (complete) turn.raw = out.written();
}

/// The word that says which kind of Claude a model is, such as "sonnet". It
/// comes before the version, or after it in older names. Empty if there is none.
pub fn family(model: []const u8) []const u8 {
    const prefix = "claude-";
    if (!std.mem.startsWith(u8, model, prefix)) return "";
    var parts = std.mem.splitScalar(u8, model[prefix.len..], '-');
    while (parts.next()) |part| if (part.len > 0 and std.ascii.isAlphabetic(part[0])) return part;
    return "";
}

pub fn find(lookup: *client.Lookup) !void {
    const arena = lookup.arena.allocator();
    const Supported = struct { supported: bool = false };
    const Model = struct {
        id: []const u8,
        max_input_tokens: ?usize = null,
        max_tokens: ?usize = null,
        capabilities: ?struct {
            thinking: struct {
                types: struct { adaptive: Supported = .{}, disabled: Supported = .{} } = .{},
            } = .{},
        } = null,
    };
    // The latest come first.
    const list = try lookup.ask(struct { data: []const Model }, "/v1/models?limit=1000", null) orelse return;
    const names = try arena.alloc([]const u8, list.data.len);
    for (names, list.data) |*name, model| name.* = try clean.plain(arena, model.id);
    lookup.models = names;
    if (!lookup.choose("This API key has no models.")) return;
    const model = for (list.data) |model| {
        if (std.mem.eql(u8, model.id, lookup.model)) break model;
    } else try lookup.ask(Model, try client.modelPath(arena, "/v1/models/", lookup.model), null) orelse return;
    lookup.traits = .{ .has_tools = true, .context = model.max_input_tokens orelse 0, .max_output = model.max_tokens orelse 0 };
    if (model.capabilities) |capabilities| {
        const types = capabilities.thinking.types;
        lookup.traits.thinks = types.adaptive.supported;
        lookup.traits.always_thinks = types.adaptive.supported and !types.disabled.supported;
    }
}
