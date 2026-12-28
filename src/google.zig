//! The Interactions API of Gemini.

const std = @import("std");
const chat_mod = @import("chat.zig");
const clean = @import("clean.zig");
const client = @import("client.zig");
const provider = @import("provider.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn write(arena: Allocator, chat: *const chat_mod.Chat, request: chat_mod.Request) ![]u8 {
    var out: Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginObject();
    try js.objectField("model");
    try js.write(request.model);
    try js.objectField("stream");
    try js.write(true);
    try js.objectField("store");
    try js.write(false);
    if (request.think != null) {
        try js.objectField("generation_config");
        try js.write(.{ .thinking_summaries = "auto" });
    }
    try js.objectField("system_instruction");
    try js.write(request.system);
    if (request.tools) |definitions| if (!request.summarize) {
        try js.objectField("tools");
        try provider.writeTools(&js, arena, definitions, .{ .type = "function" }, "parameters");
    };
    try js.objectField("input");
    try js.beginArray();
    for (try chat.steps(arena, .{
        .origin = try provider.origin(.google, arena, request),
        // A call without the thought that led to it may be refused.
        .calls_in_words = true,
        .summarize = request.summarize,
    })) |step| switch (step) {
        .user => |user| if (user.images.len == 0) try writeText(&js, "user_input", user.text) else {
            try js.beginObject();
            try js.objectField("type");
            try js.write("user_input");
            try js.objectField("content");
            try js.beginArray();
            for (user.images) |image| try js.write(.{ .type = "image", .mime_type = image.mime, .data = image.data });
            try js.write(Text{ .text = user.text });
            try js.endArray();
            try js.endObject();
        },
        .reply => |reply| {
            if (reply.raw.len == 0) {
                try writeText(&js, "model_output", reply.text);
                continue;
            }
            try client.writeItems(&js, arena, reply.raw);
            for (reply.calls, 0..) |call, i| try js.write(.{
                .type = "function_result",
                .name = call.call.name,
                .call_id = try reply.callId(arena, i),
                .result = [_]Text{.{ .text = if (call.text.items.len > 0) call.text.items else "(nothing)" }},
            });
        },
    };
    try js.endArray();
    try js.endObject();
    return out.written();
}

const Text = struct { type: []const u8 = "text", text: []const u8 };

fn writeText(js: *std.json.Stringify, step: []const u8, text: []const u8) !void {
    try js.write(.{ .type = step, .content = [_]Text{.{ .text = text }} });
}

const Event = struct {
    event_type: []const u8 = "",
    index: usize = 0,
    step: Value = .null,
    delta: struct {
        type: []const u8 = "",
        text: ?[]const u8 = null,
        signature: ?[]const u8 = null,
        arguments: Value = .null,
        content: Value = .null,
    } = .{},
    interaction: struct {
        status: []const u8 = "",
        usage: ?struct {
            total_input_tokens: usize = 0,
            total_output_tokens: usize = 0,
            total_thought_tokens: usize = 0,
        } = null,
    } = .{},
    @"error": struct { message: ?[]const u8 = null } = .{},
};

/// Reads an event of the reply. Returns whether that was the last one.
pub fn read(turn: *client.Turn, scratch: Allocator, line: []const u8) !bool {
    const event = try std.json.parseFromSliceLeaky(Event, scratch, line, .{ .ignore_unknown_fields = true });
    const is = struct {
        fn is(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.is;
    if (is(event.event_type, "error")) return turn.fail(event.@"error".message orelse "");
    if (is(event.event_type, "step.start")) {
        try turn.startBlock(event.step);
        turn.lastBlock().?.index = event.index;
        const text = try startText(scratch, event.step);
        if (is(client.string(event.step, "type"), "thought")) try turn.add(scratch, text, "") else try turn.add(scratch, "", text);
    } else if (is(event.event_type, "step.delta")) {
        const arena = turn.arena.allocator();
        const block = for (turn.blocks.items) |*block| {
            if (block.index == event.index) break block;
        } else return error.UnexpectedToken;
        const delta = event.delta;
        if (is(delta.type, "text")) {
            try block.text.appendSlice(arena, delta.text orelse "");
            try turn.add(scratch, "", delta.text orelse "");
        } else if (is(delta.type, "thought_summary")) {
            const text = client.string(delta.content, "text");
            try block.text.appendSlice(arena, text);
            try turn.add(scratch, text, "");
        } else if (is(delta.type, "thought_signature")) {
            try block.signature.appendSlice(arena, delta.signature orelse "");
        } else if (is(delta.type, "arguments_delta")) switch (delta.arguments) {
            .string => |text| try block.text.appendSlice(arena, text),
            .object => try block.text.appendSlice(arena, try std.json.Stringify.valueAlloc(scratch, delta.arguments, .{})),
            else => {},
        };
    } else if (is(event.event_type, "interaction.completed")) {
        if (event.interaction.usage) |usage| {
            turn.prompt_tokens = usage.total_input_tokens;
            turn.reply_tokens = usage.total_output_tokens + usage.total_thought_tokens;
        }
        if (is(event.interaction.status, "failed") or is(event.interaction.status, "cancelled")) return turn.fail("");
        if (is(event.interaction.status, "incomplete")) turn.cut_off = .length;
        try finish(turn, scratch);
        return true;
    }
    return false;
}

/// The text that a step begins with.
fn startText(arena: Allocator, step: Value) ![]const u8 {
    if (step != .object) return "";
    const parts = step.object.get("content") orelse step.object.get("summary") orelse return "";
    if (parts != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (parts.array.items) |part| try out.appendSlice(arena, client.string(part, "text"));
    return out.items;
}

/// Puts the steps together again as they have to go back.
fn finish(turn: *client.Turn, scratch: Allocator) !void {
    var out: Io.Writer.Allocating = .init(turn.arena.allocator());
    var js: std.json.Stringify = .{ .writer = &out.writer };
    var complete = true;
    try js.beginArray();
    for (turn.blocks.items) |*block| {
        const kind = client.string(block.start, "type");
        const text = try std.mem.concat(scratch, u8, &.{ try startText(scratch, block.start), block.text.items });
        if (std.mem.eql(u8, kind, "thought")) {
            const summary: []const Text = if (text.len > 0) &.{.{ .text = text }} else &.{};
            const started = client.string(block.start, "signature");
            try js.write(.{
                .type = "thought",
                .signature = if (block.signature.items.len > 0) block.signature.items else started,
                .summary = summary,
            });
        } else if (std.mem.eql(u8, kind, "model_output")) {
            if (text.len > 0) try writeText(&js, "model_output", text);
        } else if (std.mem.eql(u8, kind, "function_call")) {
            const started = block.start.object.get("arguments") orelse Value.null;
            const args = if (block.text.items.len > 0)
                block.text.items
            else if (started == .object)
                try std.json.Stringify.valueAlloc(scratch, started, .{})
            else
                "{}";
            const call = try turn.addCall(scratch, .{
                .id = client.string(block.start, "id"),
                .name = client.string(block.start, "name"),
                .args = args,
            }) orelse {
                complete = false;
                continue;
            };
            try js.beginObject();
            try js.objectField("type");
            try js.write("function_call");
            try js.objectField("id");
            try js.write(call.id);
            try js.objectField("name");
            try js.write(call.name);
            try js.objectField("arguments");
            try chat_mod.raw(&js, call.args);
            try js.endObject();
        } else try js.write(block.start);
    }
    try js.endArray();
    if (complete) turn.raw = out.written();
}

pub const family_prefix = "gemini-";

/// The word that says which kind of Gemini a model is, such as "pro". The
/// small ones are a family of their own, "flash-lite". Empty if there is none.
pub fn family(model: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, model, family_prefix)) return "";
    const lite = "-lite";
    var parts = std.mem.splitScalar(u8, model[family_prefix.len..], '-');
    while (true) {
        const rest = parts.rest();
        const part = parts.next() orelse return "";
        if (part.len == 0 or !std.ascii.isAlphabetic(part[0])) continue;
        const after = rest[part.len..];
        const is_lite = std.mem.startsWith(u8, after, lite) and (after.len == lite.len or after[lite.len] == '-');
        return if (is_lite) rest[0 .. part.len + lite.len] else part;
    }
}

pub fn find(lookup: *client.Lookup) !void {
    const arena = lookup.arena.allocator();
    const Model = struct {
        name: []const u8,
        inputTokenLimit: usize = 0,
        thinking: bool = false,
        supportedGenerationMethods: []const []const u8 = &.{},
    };
    const list = try lookup.ask(struct { models: []Model = &.{} }, "/v1beta/models?pageSize=1000", null) orelse return;
    // Which mostly puts the latest first.
    std.mem.sort(Model, list.models, {}, struct {
        fn less(_: void, a: Model, b: Model) bool {
            return std.mem.lessThan(u8, b.name, a.name);
        }
    }.less);
    const prefix = "models/";
    var names: std.ArrayList([]const u8) = .empty;
    for (list.models) |model| {
        const name = if (std.mem.startsWith(u8, model.name, prefix)) model.name[prefix.len..] else model.name;
        const generates = for (model.supportedGenerationMethods) |method| {
            if (std.mem.eql(u8, method, "generateContent")) break true;
        } else false;
        if (generates and canTalk(name)) try names.append(arena, try clean.plain(arena, name));
    }
    lookup.models = names.items;
    if (!lookup.choose("This API key has no models that can be used here.")) return;
    const model = for (list.models) |model| {
        if (std.mem.endsWith(u8, model.name, lookup.model) and model.name.len == prefix.len + lookup.model.len) break model;
    } else try lookup.ask(Model, try client.modelPath(arena, "/v1beta/models/", lookup.model), null) orelse return;
    lookup.traits = .{ .has_tools = true, .thinks = model.thinking, .always_thinks = model.thinking, .context = model.inputTokenLimit };
}

/// The list also has models for pictures, speech and other things.
fn canTalk(name: []const u8) bool {
    for ([_][]const u8{ "image", "banana", "tts", "live", "audio", "transcribe", "embedding", "robotics", "computer-use" }) |other| {
        if (std.mem.indexOf(u8, name, other) != null) return false;
    }
    return std.mem.startsWith(u8, name, family_prefix);
}
