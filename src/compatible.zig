//! The Chat Completions API, which OpenAI had first and most other providers
//! have too. They differ in what they add to it, mostly for thoughts.

const std = @import("std");
const chat_mod = @import("chat.zig");
const clean = @import("clean.zig");
const client = @import("client.zig");
const provider = @import("provider.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const string = client.string;

/// Longer replies are not asked for, since some count it as used up front.
const max_output = 32_000;
/// For models whose context the provider does not tell.
const usual_context = 128_000;

pub fn write(kind: provider.Kind, arena: Allocator, chat: *const chat_mod.Chat, request: chat_mod.Request) ![]u8 {
    var out: Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginObject();
    try js.objectField("model");
    try js.write(request.model);
    try js.objectField("stream");
    try js.write(true);
    // Mistral refuses fields it does not know, and tells the usage anyway.
    if (kind != .mistral) {
        try js.objectField("stream_options");
        try js.write(.{ .include_usage = true });
    }
    // Without it, some stop after a few hundred.
    if (request.max_output > 0) {
        try js.objectField("max_tokens");
        try js.write(request.max_output);
    }
    if (request.tools) |definitions| if (!request.summarize) {
        try js.objectField("tools");
        try chat_mod.raw(&js, definitions);
    };
    try js.objectField("messages");
    try js.beginArray();
    try js.write(.{ .role = "system", .content = request.system });
    for (try chat.steps(arena, .{
        .origin = try provider.origin(kind, arena, request),
        // Some refuse calls without the thoughts that led to them, and each
        // has its own rules for what an id looks like.
        .calls_in_words = true,
        .summarize = request.summarize,
    })) |step| switch (step) {
        .user => |user| if (user.images.len == 0) try js.write(.{ .role = "user", .content = user.text }) else {
            try js.beginObject();
            try js.objectField("role");
            try js.write("user");
            try js.objectField("content");
            try js.beginArray();
            for (user.images) |image| try js.write(.{ .type = "image_url", .image_url = .{ .url = try image.url(arena) } });
            try js.write(.{ .type = "text", .text = user.text });
            try js.endArray();
            try js.endObject();
        },
        .reply => |reply| {
            if (reply.raw.len > 0) {
                try client.writeItems(&js, arena, reply.raw);
            } else try js.write(.{ .role = "assistant", .content = reply.text });
            for (reply.calls, 0..) |call, i| try js.write(.{
                .role = "tool",
                .tool_call_id = try reply.callId(arena, i),
                .content = call.text.items,
            });
        },
    };
    try js.endArray();
    try js.endObject();
    return out.written();
}

/// What came in of a reply so far.
pub const State = struct {
    /// The reason to stop was given. Only the usage may follow.
    finished: bool = false,
    /// The text with everything in it, as some want it back.
    text: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    /// The field that thoughts came in, and go back in.
    reasoning_field: []const u8 = "",
    details: std.ArrayList(Detail) = .empty,
    part: enum { start, thoughts, answer } = .start,
    /// Text that may be the first part of a tag.
    held: std.ArrayList(u8) = .empty,

    /// A part of the thoughts, with signatures or encrypted.
    const Detail = struct {
        start: Value,
        text: std.ArrayList(u8) = .empty,
        summary: std.ArrayList(u8) = .empty,
        signature: []const u8 = "",
    };
};

const Chunk = struct {
    choices: ?[]const struct {
        delta: ?Value = null,
        finish_reason: ?[]const u8 = null,
    } = null,
    usage: ?struct { prompt_tokens: ?usize = null, completion_tokens: ?usize = null } = null,
    @"error": Value = .null,
};

/// Reads an event of the reply. Returns whether that was the last one.
pub fn read(turn: *client.Turn, scratch: Allocator, line: []const u8) !bool {
    const state = &turn.compatible;
    if (std.mem.eql(u8, line, "[DONE]")) {
        try finish(turn, scratch);
        return true;
    }
    const chunk = try std.json.parseFromSliceLeaky(Chunk, scratch, line, .{ .ignore_unknown_fields = true });
    switch (chunk.@"error") {
        .null => {},
        .string => |message| return turn.fail(message),
        else => return turn.fail(string(chunk.@"error", "message")),
    }
    if (chunk.usage) |usage| {
        turn.prompt_tokens = usage.prompt_tokens orelse turn.prompt_tokens;
        turn.reply_tokens = usage.completion_tokens orelse turn.reply_tokens;
    }
    const choices = chunk.choices orelse return false;
    if (choices.len == 0) return false;
    if (choices[0].delta) |delta| if (delta == .object) try readDelta(turn, scratch, delta);
    const reason = choices[0].finish_reason orelse return false;
    if (reason.len == 0) return false;
    state.finished = true;
    if (std.mem.eql(u8, reason, "content_filter")) return turn.fail("The answer was stopped by a content filter.");
    if (std.mem.eql(u8, reason, "error")) return turn.fail("");
    if (std.mem.eql(u8, reason, "length")) turn.cut_off = .length;
    return false;
}

/// The connection was closed. Returns whether the reply is complete, as not
/// all of them say so at the end.
pub fn end(turn: *client.Turn, scratch: Allocator) !bool {
    if (!turn.compatible.finished) return false;
    try finish(turn, scratch);
    return true;
}

fn readDelta(turn: *client.Turn, scratch: Allocator, delta: Value) !void {
    const state = &turn.compatible;
    const arena = turn.arena.allocator();
    // Some send the same in both.
    for ([_][]const u8{ "reasoning_content", "reasoning" }) |field| {
        const thought = string(delta, field);
        if (thought.len == 0) continue;
        state.reasoning_field = field;
        try state.reasoning.appendSlice(arena, thought);
        try turn.add(scratch, thought, "");
        break;
    }
    if (delta.object.get("reasoning_details")) |details| if (details == .array) {
        for (details.array.items) |detail| if (detail == .object) try addDetail(turn, scratch, detail);
    };
    if (delta.object.get("content")) |content| switch (content) {
        .string => |text| try addText(turn, scratch, text),
        // Mistral sends parts when it thinks.
        .array => |parts| for (parts.items) |part| {
            try addText(turn, scratch, string(part, "text"));
            if (part != .object) continue;
            const thoughts = part.object.get("thinking") orelse continue;
            if (thoughts == .array) for (thoughts.array.items) |thought| try turn.add(scratch, string(thought, "text"), "");
        },
        else => {},
    };
    if (delta.object.get("tool_calls")) |calls| if (calls == .array) {
        for (calls.array.items) |call| if (call == .object) try addCallPart(turn, scratch, call);
    };
}

fn integer(value: Value, field: []const u8) ?usize {
    if (value != .object) return null;
    const found = value.object.get(field) orelse return null;
    return if (found == .integer) std.math.cast(usize, found.integer) else null;
}

fn addDetail(turn: *client.Turn, scratch: Allocator, detail: Value) !void {
    const arena = turn.arena.allocator();
    const list = &turn.compatible.details;
    const goes_on = if (list.items.len == 0) false else same: {
        const last = list.items[list.items.len - 1].start;
        break :same std.mem.eql(u8, string(last, "type"), string(detail, "type")) and
            integer(last, "index") == integer(detail, "index") and string(detail, "data").len == 0;
    };
    if (!goes_on) {
        const copy = try std.json.Stringify.valueAlloc(arena, detail, .{});
        try list.append(arena, .{ .start = try std.json.parseFromSliceLeaky(Value, arena, copy, .{}) });
    }
    const last = &list.items[list.items.len - 1];
    try last.text.appendSlice(arena, string(detail, "text"));
    try last.summary.appendSlice(arena, string(detail, "summary"));
    const signature = string(detail, "signature");
    if (signature.len > 0) last.signature = try arena.dupe(u8, signature);
    // Usually it is also in `reasoning`.
    if (turn.compatible.reasoning_field.len == 0) {
        const thought = string(detail, "text");
        try turn.add(scratch, if (thought.len > 0) thought else string(detail, "summary"), "");
    }
}

/// Adds text, whose start may be thoughts between tags.
fn addText(turn: *client.Turn, scratch: Allocator, text: []const u8) !void {
    if (text.len == 0) return;
    const state = &turn.compatible;
    const arena = turn.arena.allocator();
    try state.text.appendSlice(arena, text);
    try state.held.appendSlice(arena, text);
    const opening = "<think>";
    const closing = "</think>";
    if (state.part == .start) {
        const begun = std.mem.trimStart(u8, state.held.items, " \n");
        if (begun.len < opening.len and std.mem.startsWith(u8, opening, begun)) return;
        if (std.mem.startsWith(u8, begun, opening)) {
            state.part = .thoughts;
            drop(&state.held, state.held.items.len - begun.len + opening.len);
        } else state.part = .answer;
    }
    if (state.part == .thoughts) {
        if (std.mem.indexOf(u8, state.held.items, closing)) |at| {
            try turn.add(scratch, state.held.items[0..at], "");
            drop(&state.held, at + closing.len);
            state.part = .answer;
        } else {
            // All but what may be the start of the tag.
            var kept = @min(closing.len - 1, state.held.items.len);
            while (!std.mem.endsWith(u8, state.held.items, closing[0..kept])) kept -= 1;
            const ready = state.held.items.len - kept;
            try turn.add(scratch, state.held.items[0..ready], "");
            return drop(&state.held, ready);
        }
    }
    try turn.add(scratch, "", state.held.items);
    state.held.clearRetainingCapacity();
}

fn drop(list: *std.ArrayList(u8), n: usize) void {
    list.replaceRangeAssumeCapacity(0, n, "");
}

fn addCallPart(turn: *client.Turn, scratch: Allocator, call: Value) !void {
    const id = string(call, "id");
    const function = call.object.get("function") orelse .null;
    const index = integer(call, "index");
    const last = turn.lastBlock();
    const block = found: {
        // Some give all calls the same index, but each its own id. Others
        // repeat the id with every part.
        if (last) |known| {
            const other_id = id.len > 0 and !std.mem.eql(u8, id, string(known.start, "id"));
            if (!other_id and (index == null or index.? == known.index)) break :found known;
        }
        if (id.len == 0) if (index) |wanted| for (turn.blocks.items) |*known| if (known.index == wanted) break :found known;
        try turn.startBlock(call);
        const new = turn.lastBlock().?;
        new.index = index orelse turn.blocks.items.len - 1;
        break :found new;
    };
    if (function != .object) return;
    const args = function.object.get("arguments") orelse return;
    try block.text.appendSlice(turn.arena.allocator(), switch (args) {
        .string => |text| text,
        .object => try std.json.Stringify.valueAlloc(scratch, args, .{}),
        else => "",
    });
}

fn finish(turn: *client.Turn, scratch: Allocator) !void {
    const state = &turn.compatible;
    if (state.held.items.len > 0) {
        if (state.part == .thoughts) try turn.add(scratch, state.held.items, "") else try turn.add(scratch, "", state.held.items);
    }
    var complete = turn.cut_off == .none and turn.blocks.items.len > 0;
    for (turn.blocks.items) |block| {
        const id = string(block.start, "id");
        const function = block.start.object.get("function") orelse .null;
        // Some leave the arguments out if there are none.
        const args = if (block.text.items.len == 0 and turn.cut_off == .none) "{}" else block.text.items;
        const call = try turn.addCall(scratch, .{ .id = id, .name = string(function, "name"), .args = args });
        if (call == null or id.len == 0) complete = false;
    }
    // Without calls the text alone will do.
    if (complete) turn.raw = try asMessage(turn);
}

/// The reply as the only message in an array.
fn asMessage(turn: *client.Turn) ![]const u8 {
    const state = &turn.compatible;
    var out: Io.Writer.Allocating = .init(turn.arena.allocator());
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginArray();
    try js.beginObject();
    try js.objectField("role");
    try js.write("assistant");
    try js.objectField("content");
    try js.write(state.text.items);
    if (state.details.items.len > 0) {
        try js.objectField("reasoning_details");
        try js.beginArray();
        for (state.details.items) |detail| {
            try js.beginObject();
            var fields = detail.start.object.iterator();
            while (fields.next()) |field| {
                const name = field.key_ptr.*;
                if (isAny(name, &.{ "text", "summary", "signature" })) continue;
                try js.objectField(name);
                try js.write(field.value_ptr.*);
            }
            inline for (.{ "text", "summary" }) |name| if (@field(detail, name).items.len > 0) {
                try js.objectField(name);
                try js.write(@field(detail, name).items);
            };
            if (detail.signature.len > 0) {
                try js.objectField("signature");
                try js.write(detail.signature);
            }
            try js.endObject();
        }
        try js.endArray();
    } else if (state.reasoning.items.len > 0) {
        try js.objectField(state.reasoning_field);
        try js.write(state.reasoning.items);
    }
    try js.objectField("tool_calls");
    try js.beginArray();
    for (turn.blocks.items, turn.calls.items) |block, call| {
        try js.beginObject();
        try js.objectField("id");
        try js.write(call.id);
        try js.objectField("type");
        try js.write("function");
        try js.objectField("function");
        try js.write(.{ .name = call.name, .arguments = call.args });
        // Gemini's signatures, when it is behind one of these.
        if (block.start.object.get("extra_content")) |extra| {
            try js.objectField("extra_content");
            try js.write(extra);
        }
        try js.endObject();
    }
    try js.endArray();
    try js.endObject();
    try js.endArray();
    return out.written();
}

fn isAny(text: []const u8, list: []const []const u8) bool {
    for (list) |one| if (std.mem.eql(u8, text, one)) return true;
    return false;
}

// --- Models ---

pub fn find(lookup: *client.Lookup) !void {
    const arena = lookup.arena.allocator();
    // Its list is for everyone, so that says nothing about the key.
    if (lookup.server.kind == .openrouter) _ = try lookup.ask(Value, "/key", null) orelse return;
    const answer = try lookup.ask(Value, "/models", null) orelse return;
    const list: Value = switch (answer) {
        .array => answer,
        .object => |object| object.get("data") orelse object.get("models") orelse return error.MissingField,
        else => return error.UnexpectedToken,
    };
    if (list != .array) return error.UnexpectedToken;
    var models: std.ArrayList(Value) = .empty;
    for (list.array.items) |model| if (idOf(model).len > 0 and canTalk(model)) try models.append(arena, model);
    std.mem.sort(Value, models.items, {}, struct {
        fn less(_: void, a: Value, b: Value) bool {
            const at = integer(a, "created") orelse 0;
            const bt = integer(b, "created") orelse 0;
            return if (at != bt) at > bt else std.mem.lessThan(u8, idOf(a), idOf(b));
        }
    }.less);
    const names = try arena.alloc([]const u8, models.items.len);
    for (names, models.items) |*name, model| {
        name.* = try clean.plain(arena, idOf(model));
        // The newest one that can do the work.
        if (lookup.model.len == 0 and hasTools(model) != false) lookup.model = name.*;
    }
    lookup.models = names;
    if (!lookup.choose("This API key has no models that can be used here.")) return;
    lookup.traits = .{ .has_tools = true, .thinks_by_itself = true, .context = usual_context, .context_guessed = true };
    // Some take names that are not in the list, such as one's own models.
    for (models.items) |model| if (std.mem.eql(u8, idOf(model), lookup.model)) {
        lookup.traits.has_tools = hasTools(model) orelse true;
        const context = contextOf(model) orelse break;
        lookup.traits.context = context;
        lookup.traits.context_guessed = false;
        if (outputOf(model)) |most| lookup.traits.max_output = @min(most, max_output, context / 4);
        break;
    };
}

fn idOf(model: Value) []const u8 {
    const id = string(model, "id");
    return if (id.len > 0) id else string(model, "name");
}

/// A list of texts in an object, or null.
fn texts(value: Value, field: []const u8) ?[]const Value {
    if (value != .object) return null;
    const found = value.object.get(field) orelse return null;
    return if (found == .array and found.array.items.len > 0) found.array.items else null;
}

fn has(list: []const Value, wanted: []const u8) bool {
    for (list) |item| if (item == .string and std.mem.indexOf(u8, item.string, wanted) != null) return true;
    return false;
}

fn flag(value: Value, field: []const u8) ?bool {
    if (value != .object) return null;
    const found = value.object.get(field) orelse return null;
    return if (found == .bool) found.bool else null;
}

fn inside(value: Value, field: []const u8) Value {
    if (value != .object) return .null;
    return value.object.get(field) orelse .null;
}

/// The lists also have models for pictures, speech and other things.
fn canTalk(model: Value) bool {
    for ([_][]const u8{ "type", "model_type" }) |field| {
        if (isAny(string(model, field), &.{ "image", "video", "audio", "embedding", "rerank", "reranking", "moderation", "transcribe", "transcription", "speech", "realtime" })) return false;
    }
    for ([_]Value{ model, inside(model, "architecture") }) |value| {
        if (texts(value, "output_modalities")) |list| if (!has(list, "text")) return false;
    }
    if (texts(model, "endpoints")) |list| if (!has(list, "chat")) return false;
    if (flag(inside(model, "capabilities"), "completion_chat") == false) return false;
    if (flag(model, "supports_chat") == false or flag(model, "active") == false) return false;
    const id = idOf(model);
    for ([_][]const u8{ "embed", "whisper", "tts", "rerank", "moderation", "guard", "image", "imagine", "video", "ocr", "transcribe", "speech", "realtime", "asr" }) |other| {
        if (std.ascii.indexOfIgnoreCase(id, other) != null) return false;
    }
    return true;
}

/// Null if the list does not say.
fn hasTools(model: Value) ?bool {
    if (texts(model, "supported_parameters")) |list| return has(list, "tools");
    if (flag(inside(model, "capabilities"), "function_calling")) |can| return can;
    if (flag(model, "supports_tools")) |can| return can;
    if (texts(model, "providers")) |list| {
        for (list) |one| if (flag(one, "supports_tools") == true) return true;
        return false;
    }
    if (texts(model, "features")) |list| return has(list, "function-calling");
    if (std.mem.eql(u8, string(model, "type"), "language")) if (texts(model, "tags")) |list| return has(list, "tool-use");
    return null;
}

fn contextOf(model: Value) ?usize {
    for ([_][]const u8{ "context_length", "context_window", "context_size", "max_context_length" }) |field| {
        if (integer(model, field)) |n| if (n > 0) return n;
    }
    // Any of them may answer.
    var least: ?usize = null;
    for (texts(model, "providers") orelse &.{}) |one| {
        if (integer(one, "context_length")) |n| if (n > 0) {
            least = @min(least orelse n, n);
        };
    }
    return least;
}

fn outputOf(model: Value) ?usize {
    for ([_]Value{ model, inside(model, "top_provider") }) |value| {
        for ([_][]const u8{ "max_completion_tokens", "max_output_tokens" }) |field| {
            if (integer(value, field)) |n| if (n > 0) return n;
        }
    }
    return null;
}

const testing = std.testing;

test "what the lists say about models" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Case = struct { []const u8, bool, ?bool, ?usize };
    for ([_]Case{
        .{ "{\"id\":\"a\"}", true, null, null },
        .{ "{\"id\":\"a\",\"context_length\":10,\"supported_parameters\":[\"tools\"],\"architecture\":{\"output_modalities\":[\"text\"]}}", true, true, 10 },
        .{ "{\"id\":\"a\",\"supported_parameters\":[\"stop\"],\"architecture\":{\"output_modalities\":[\"image\"]}}", false, false, null },
        .{ "{\"id\":\"a\",\"capabilities\":{\"completion_chat\":true,\"function_calling\":false},\"max_context_length\":5}", true, false, 5 },
        .{ "{\"id\":\"a\",\"providers\":[{\"supports_tools\":false,\"context_length\":9},{\"supports_tools\":true,\"context_length\":7}]}", true, true, 7 },
        .{ "{\"id\":\"a\",\"model_type\":\"chat\",\"features\":[\"function-calling\"],\"context_size\":8,\"endpoints\":[\"chat/completions\"]}", true, true, 8 },
        .{ "{\"id\":\"a\",\"type\":\"language\",\"tags\":[\"vision\"],\"context_window\":6}", true, false, 6 },
        .{ "{\"id\":\"a\",\"type\":\"video\"}", false, null, null },
        .{ "{\"name\":\"a\",\"endpoints\":[\"embed\"]}", false, null, null },
        .{ "{\"id\":\"Whisper-large\"}", false, null, null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const model = try std.json.parseFromSliceLeaky(Value, arena.allocator(), case[0], .{});
        try testing.expectEqual(case[1], canTalk(model));
        try testing.expectEqual(case[2], hasTools(model));
        try testing.expectEqual(case[3], contextOf(model));
    }
}

fn expectReply(lines: []const []const u8, thoughts: []const u8, said: []const u8, raw: []const u8) !void {
    const a = testing.allocator;
    var turn: client.Turn = .{ .gpa = a, .io = testing.io, .arena = .init(a), .server = .{ .kind = .groq, .base = "" }, .body = &.{} };
    defer turn.arena.deinit();
    defer turn.thinking.deinit(a);
    defer turn.content.deinit(a);
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    for (lines) |line| {
        _ = scratch.reset(.free_all);
        try testing.expect(!try read(&turn, scratch.allocator(), line));
    }
    try testing.expect(try read(&turn, scratch.allocator(), "[DONE]"));
    try testing.expectEqualStrings(thoughts, turn.thinking.items);
    try testing.expectEqualStrings(said, turn.content.items);
    try testing.expectEqualStrings(raw, turn.raw);
}

test "thoughts between tags, in any pieces" {
    const text = "<think>a < b</think>\n1 <think> 2";
    for (1..text.len + 1) |size| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var lines: std.ArrayList([]const u8) = .empty;
        var pieces = std.mem.window(u8, text, size, size);
        while (pieces.next()) |piece| try lines.append(arena.allocator(), try std.json.Stringify.valueAlloc(arena.allocator(), .{ .choices = .{.{ .delta = .{ .content = piece } }} }, .{}));
        try expectReply(lines.items, "a < b", "\n1 <think> 2", "");
    }
    try expectReply(&.{"{\"choices\":[{\"delta\":{\"content\":\"<th\"}}]}"}, "", "<th", "");
}

test "calls in parts, and what goes back with them" {
    // The same index for two calls, and thoughts with a signature.
    try expectReply(&.{
        \\{"choices":[{"delta":{"reasoning":"Hm","reasoning_details":[{"type":"reasoning.text","text":"Hm","index":0}]}}]}
        ,
        \\{"choices":[{"delta":{"reasoning":".","reasoning_details":[{"type":"reasoning.text","text":".","index":0}]}}]}
        ,
        \\{"choices":[{"delta":{"content":null,"reasoning_details":[{"type":"reasoning.text","signature":"S","index":0}]}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"x","function":{"name":"a","arguments":"{\"b\""}}]}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":":1}"}}]}}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"y","function":{"name":"c"},"extra_content":{"g":1}}]},"finish_reason":"tool_calls"}]}
    }, "Hm.", "",
        \\[{"role":"assistant","content":"","reasoning_details":[{"type":"reasoning.text","index":0,"text":"Hm.","signature":"S"}],"tool_calls":[{"id":"x","type":"function","function":{"name":"a","arguments":"{\"b\":1}"}},{"id":"y","type":"function","function":{"name":"c","arguments":"{}"},"extra_content":{"g":1}}]}]
    );
    // Mistral's parts.
    try expectReply(&.{
        \\{"choices":[{"delta":{"content":[{"type":"thinking","thinking":[{"type":"text","text":"Hm"}]}]}}]}
        ,
        \\{"choices":[{"delta":{"content":"Yes."},"finish_reason":"stop"}],"usage":{"prompt_tokens":1,"completion_tokens":2}}
    }, "Hm", "Yes.", "");
}
