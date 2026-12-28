//! The Responses API of OpenAI.

const std = @import("std");
const chat_mod = @import("chat.zig");
const clean = @import("clean.zig");
const client = @import("client.zig");
const provider = @import("provider.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Asks for a summary of the thoughts, which not every account may have. It
/// comes before anything from the conversation.
const with_summary = "\"reasoning\":{\"summary\":\"auto\"},";

pub fn write(arena: Allocator, chat: *const chat_mod.Chat, request: chat_mod.Request) ![]u8 {
    var out: Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginObject();
    if (request.think != null) {
        try js.objectField("reasoning");
        try js.write(.{ .summary = "auto" });
    }
    try js.objectField("model");
    try js.write(request.model);
    try js.objectField("stream");
    try js.write(true);
    // Otherwise they keep the conversation.
    try js.objectField("store");
    try js.write(false);
    try js.objectField("instructions");
    try js.write(request.system);
    if (request.tools) |definitions| if (!request.summarize) {
        try js.objectField("tools");
        try provider.writeTools(&js, arena, definitions, .{ .type = "function", .strict = false }, "parameters");
    };
    try js.objectField("input");
    try js.beginArray();
    for (try chat.steps(arena, .{
        .origin = try provider.origin(.openai, arena, request),
        .calls_in_words = request.summarize,
        .summarize = request.summarize,
    })) |step| switch (step) {
        .user => |user| if (user.images.len == 0) try js.write(.{ .role = "user", .content = user.text }) else {
            try js.beginObject();
            try js.objectField("role");
            try js.write("user");
            try js.objectField("content");
            try js.beginArray();
            for (user.images) |image| try js.write(.{ .type = "input_image", .detail = "auto", .image_url = try image.url(arena) });
            try js.write(.{ .type = "input_text", .text = user.text });
            try js.endArray();
            try js.endObject();
        },
        .reply => |reply| {
            if (reply.raw.len > 0) {
                try client.writeItems(&js, arena, reply.raw);
            } else {
                if (reply.text.len > 0) try js.write(.{ .role = "assistant", .content = reply.text });
                for (reply.calls, 0..) |call, i| try js.write(.{
                    .type = "function_call",
                    .call_id = try reply.callId(arena, i),
                    .name = call.call.name,
                    .arguments = call.call.args,
                });
            }
            for (reply.calls, 0..) |call, i| try js.write(.{
                .type = "function_call_output",
                .call_id = try reply.callId(arena, i),
                .output = call.text.items,
            });
        },
    };
    try js.endArray();
    try js.endObject();
    return out.written();
}

/// The body without asking for thoughts, if that is why it was refused.
pub fn withoutSummary(arena: Allocator, body: []const u8, param: []const u8) !?[]u8 {
    if (!std.mem.startsWith(u8, param, "reasoning")) return null;
    const at = std.mem.indexOf(u8, body[0..@min(body.len, with_summary.len + 1)], with_summary) orelse return null;
    return try std.mem.concat(arena, u8, &.{ body[0..at], body[at + with_summary.len ..] });
}

const Event = struct {
    type: []const u8 = "",
    delta: Value = .null,
    item: Value = .null,
    summary_index: usize = 0,
    message: ?[]const u8 = null,
    response: struct {
        usage: ?struct { input_tokens: usize = 0, output_tokens: usize = 0 } = null,
        incomplete_details: ?struct { reason: ?[]const u8 = null } = null,
        @"error": ?struct { message: ?[]const u8 = null } = null,
    } = .{},
};

/// Reads an event of the reply. Returns whether that was the last one.
pub fn read(turn: *client.Turn, scratch: Allocator, line: []const u8) !bool {
    const event = try std.json.parseFromSliceLeaky(Event, scratch, line, .{ .ignore_unknown_fields = true });
    const is = struct {
        fn is(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.is;
    const delta = if (event.delta == .string) event.delta.string else "";
    if (is(event.type, "response.output_text.delta") or is(event.type, "response.refusal.delta")) {
        try turn.add(scratch, "", delta);
    } else if (is(event.type, "response.reasoning_summary_text.delta")) {
        try turn.add(scratch, delta, "");
    } else if (is(event.type, "response.reasoning_summary_part.added")) {
        if (event.summary_index > 0) try turn.add(scratch, "\n\n", "");
    } else if (is(event.type, "response.output_item.done")) {
        try turn.startBlock(event.item);
    } else if (is(event.type, "error")) {
        return turn.fail(event.message orelse "");
    } else if (is(event.type, "response.failed")) {
        return turn.fail(if (event.response.@"error") |reason| reason.message orelse "" else "");
    } else if (is(event.type, "response.completed") or is(event.type, "response.incomplete")) {
        if (event.response.usage) |usage| {
            turn.prompt_tokens = usage.input_tokens;
            turn.reply_tokens = usage.output_tokens;
        }
        const reason = if (event.response.incomplete_details) |details| details.reason orelse "" else "";
        if (is(reason, "content_filter")) return turn.fail("The answer was stopped by a content filter.");
        if (is(event.type, "response.incomplete")) turn.cut_off = .length;
        try finish(turn, scratch);
        return true;
    }
    return false;
}

fn finish(turn: *client.Turn, scratch: Allocator) !void {
    var complete = turn.cut_off == .none;
    for (turn.blocks.items) |block| {
        if (!std.mem.eql(u8, client.string(block.start, "type"), "function_call")) continue;
        const call = try turn.addCall(scratch, .{
            .id = client.string(block.start, "call_id"),
            .name = client.string(block.start, "name"),
            .args = client.string(block.start, "arguments"),
        });
        if (call == null) complete = false;
    }
    if (complete) turn.raw = try turn.blocksAsJson();
}

pub fn find(lookup: *client.Lookup) !void {
    const arena = lookup.arena.allocator();
    const Model = struct { id: []const u8, created: i64 = 0 };
    const list = try lookup.ask(struct { data: []Model }, "/v1/models", null) orelse return;
    std.mem.sort(Model, list.data, {}, struct {
        fn less(_: void, a: Model, b: Model) bool {
            return if (a.created != b.created) a.created > b.created else std.mem.lessThan(u8, a.id, b.id);
        }
    }.less);
    var names: std.ArrayList([]const u8) = .empty;
    for (list.data) |model| if (canTalk(model.id)) try names.append(arena, try clean.plain(arena, model.id));
    lookup.models = names.items;
    if (!lookup.choose("This API key has no models that can be used here.")) return;
    for (list.data) |model| {
        if (std.mem.eql(u8, model.id, lookup.model)) break;
    } else _ = try lookup.ask(Model, try client.modelPath(arena, "/v1/models/", lookup.model), null) orelse return;
    // The list says nothing about what they can do.
    const old = isOld(lookup.model);
    lookup.traits = .{ .has_tools = true, .thinks = !old, .always_thinks = !old, .context = if (old) 128_000 else 200_000, .context_guessed = true };
}

/// Those that came before all of them did reason.
fn isOld(id: []const u8) bool {
    return std.mem.startsWith(u8, id, "gpt-4") or std.mem.startsWith(u8, id, "gpt-3") or std.mem.indexOf(u8, id, "chat") != null;
}

/// The list also has models for pictures, speech and other things.
fn canTalk(id: []const u8) bool {
    for ([_][]const u8{ "audio", "realtime", "image", "transcribe", "tts", "live", "search", "embedding", "instruct", "moderation", "deep-research" }) |other| {
        if (std.mem.indexOf(u8, id, other) != null) return false;
    }
    if (std.mem.startsWith(u8, id, "gpt-3") or std.mem.eql(u8, id, "gpt-4") or std.mem.startsWith(u8, id, "gpt-4-")) return false;
    const is_o = id.len > 1 and id[0] == 'o' and std.ascii.isDigit(id[1]);
    return is_o or std.mem.startsWith(u8, id, "gpt-") or std.mem.startsWith(u8, id, "chat-");
}

test "models for a conversation" {
    for ([_][]const u8{ "gpt-6.3-astra", "gpt-4.1", "o3", "chat-latest" }) |id| try std.testing.expect(canTalk(id));
    for ([_][]const u8{ "gpt-image-2.5-flare", "gpt-live-1.2", "omni-moderation-latest", "text-embedding-3-large", "gpt-4-0613" }) |id| try std.testing.expect(!canTalk(id));
}
