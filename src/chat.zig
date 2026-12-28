//! The conversation: what is shown, and what of it goes to the model.

const std = @import("std");
const tools = @import("tools.zig");
const clean = @import("clean.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Entry = struct {
    kind: Kind,
    /// What was said, or the result of a call.
    text: std.ArrayList(u8) = .empty,
    /// `text` as it is drawn, if that is something else.
    shown: ?[]const u8 = null,
    thinking: std.ArrayList(u8) = .empty,
    thinking_ms: i64 = 0,

    // For a call.
    call: tools.Call = .{ .name = "", .args = "" },
    /// The path or command, safe to draw.
    subject: []const u8 = "",
    diff: []const u8 = "",
    state: State = .waiting,

    /// Rows it takes, as last measured.
    measured: struct { width: u16 = 0, expanded: bool = false, bytes: usize = 0, state: State = .waiting, rows: usize = 0 } = .{},

    pub const Kind = enum { user, assistant, tool, note, failure };
    pub const State = enum { waiting, running, ok, failed, rejected };

    pub fn isOpen(self: Entry) bool {
        return self.kind == .tool and (self.state == .waiting or self.state == .running);
    }
};

pub const Request = struct {
    model: []const u8,
    system: []const u8,
    context: usize,
    /// Null if the model cannot think.
    think: ?bool,
    /// Tool definitions as JSON, or null for none.
    tools: ?[]const u8,
    /// Ask for a summary instead of the next reply.
    summarize: bool = false,
};

pub const Chat = struct {
    /// Holds the text of all entries.
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    /// The first entry that the model still sees word by word.
    start: usize = 0,
    /// Stands for the entries before `start`.
    summary: []const u8 = "",

    pub fn init(gpa: Allocator) Chat {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Chat) void {
        self.arena.deinit();
    }

    pub fn clear(self: *Chat) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        self.* = .init(gpa);
    }

    /// The pointer is valid until the next entry is added.
    pub fn add(self: *Chat, kind: Entry.Kind, text: []const u8) !*Entry {
        const arena = self.arena.allocator();
        var entry: Entry = .{ .kind = kind };
        try entry.text.appendSlice(arena, text);
        if (kind == .user) entry.shown = try clean.withoutTabs(arena, text);
        try self.entries.append(arena, entry);
        return self.last().?;
    }

    pub fn last(self: *Chat) ?*Entry {
        return if (self.entries.items.len == 0) null else &self.entries.items[self.entries.items.len - 1];
    }

    pub fn addCall(self: *Chat, call: tools.Call) !void {
        const arena = self.arena.allocator();
        const entry = try self.add(.tool, "");
        entry.call = .{ .name = try arena.dupe(u8, call.name), .args = try arena.dupe(u8, call.args) };
        entry.subject = try tools.subject(arena, entry.call);
    }

    pub fn finishCall(self: *Chat, entry: *Entry, state: Entry.State, result: []const u8) !void {
        entry.text.clearRetainingCapacity();
        try entry.text.appendSlice(self.arena.allocator(), result);
        entry.shown = try clean.withoutTabs(self.arena.allocator(), result);
        entry.state = state;
    }

    /// Forgets everything but the summary.
    pub fn compact(self: *Chat, summary: []const u8) !void {
        self.summary = try self.arena.allocator().dupe(u8, summary);
        self.start = self.entries.items.len;
    }

    /// Whether there is anything to summarize.
    pub fn hasContext(self: *const Chat) bool {
        for (self.entries.items[self.start..]) |entry| switch (entry.kind) {
            .user, .assistant, .tool => return true,
            else => {},
        };
        return false;
    }

    /// The body for `/api/chat`.
    pub fn write(self: *const Chat, arena: Allocator, request: Request) ![]u8 {
        var out: Io.Writer.Allocating = .init(arena);
        var js: std.json.Stringify = .{ .writer = &out.writer };
        try js.beginObject();
        try js.objectField("model");
        try js.write(request.model);
        if (request.think) |think| {
            try js.objectField("think");
            try js.write(think and !request.summarize);
        }
        try js.objectField("options");
        try js.write(.{ .num_ctx = request.context });
        if (request.tools) |definitions| if (!request.summarize) {
            try js.objectField("tools");
            try raw(&js, definitions);
        };
        try js.objectField("messages");
        try js.beginArray();
        try js.write(.{ .role = "system", .content = request.system });
        if (self.summary.len > 0) try js.write(.{
            .role = "user",
            .content = try std.fmt.allocPrint(arena, "Summary of our conversation so far:\n\n{s}\n\nContinue from there.", .{self.summary}),
        });

        const entries = self.entries.items[self.start..];
        // Models only want to see what they thought since the last question.
        var question: usize = 0;
        for (entries, 0..) |entry, i| if (entry.kind == .user) {
            question = i;
        };
        for (entries, 0..) |entry, i| switch (entry.kind) {
            .user => try js.write(.{ .role = "user", .content = entry.text.items }),
            .assistant => {
                const calls = callsAfter(entries, i);
                if (entry.text.items.len == 0 and calls.len == 0) continue;
                try js.beginObject();
                try js.objectField("role");
                try js.write("assistant");
                try js.objectField("content");
                try js.write(entry.text.items);
                if (i > question and entry.thinking.items.len > 0 and !request.summarize) {
                    try js.objectField("thinking");
                    try js.write(entry.thinking.items);
                }
                if (calls.len > 0) {
                    try js.objectField("tool_calls");
                    try js.beginArray();
                    for (calls) |call| {
                        try js.beginObject();
                        try js.objectField("function");
                        try js.beginObject();
                        try js.objectField("name");
                        try js.write(call.call.name);
                        try js.objectField("arguments");
                        try raw(&js, call.call.args);
                        try js.endObject();
                        try js.endObject();
                    }
                    try js.endArray();
                }
                try js.endObject();
            },
            // Long results would not fit when the context is full already.
            .tool => try js.write(.{
                .role = "tool",
                .tool_name = entry.call.name,
                .content = if (request.summarize) try clean.clipped(arena, entry.text.items, 1000) else entry.text.items,
            }),
            .note, .failure => {},
        };
        if (request.summarize) try js.write(.{ .role = "user", .content = summary_prompt });
        try js.endArray();
        try js.endObject();
        return out.written();
    }

    fn callsAfter(entries: []const Entry, at: usize) []const Entry {
        var end = at + 1;
        while (end < entries.len and entries[end].kind == .tool) end += 1;
        return entries[at + 1 .. end];
    }
};

const summary_prompt =
    \\Write a summary of this conversation, for yourself to continue the work without the rest of it. Say what the user wants, what was done and decided, which files matter and what is in them, and what remains to be done. Do not call tools. Write only the summary.
;

fn raw(js: *std.json.Stringify, json: []const u8) !void {
    try js.beginWriteRaw();
    try js.writer.writeAll(json);
    js.endWriteRaw();
}

const testing = std.testing;

test "the request holds the conversation" {
    var chat: Chat = .init(testing.allocator);
    defer chat.deinit();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    _ = try chat.add(.user, "old");
    const old = try chat.add(.assistant, "answer");
    try old.thinking.appendSlice(chat.arena.allocator(), "old thought");
    _ = try chat.add(.note, "not for the model");
    _ = try chat.add(.user, "list \"it\"");
    const new = try chat.add(.assistant, "");
    try new.thinking.appendSlice(chat.arena.allocator(), "thought");
    try chat.addCall(.{ .name = "bash", .args = "{\"command\":\"ls\"}" });
    try chat.finishCall(chat.last().?, .ok, "a\nb");

    const request: Request = .{ .model = "m", .system = "S", .context = 4096, .think = true, .tools = "[]" };
    try testing.expectEqualStrings(
        \\{"model":"m","think":true,"options":{"num_ctx":4096},"tools":[],"messages":[{"role":"system","content":"S"},{"role":"user","content":"old"},{"role":"assistant","content":"answer"},{"role":"user","content":"list \"it\""},{"role":"assistant","content":"","thinking":"thought","tool_calls":[{"function":{"name":"bash","arguments":{"command":"ls"}}}]},{"role":"tool","tool_name":"bash","content":"a\nb"}]}
    , try chat.write(a, request));

    try testing.expect(chat.hasContext());
    try chat.compact("SUM");
    try testing.expect(!chat.hasContext());
    _ = try chat.add(.user, "next");
    try testing.expectEqualStrings(
        \\{"model":"m","options":{"num_ctx":4096},"messages":[{"role":"system","content":"S"},{"role":"user","content":"Summary of our conversation so far:\n\nSUM\n\nContinue from there."},{"role":"user","content":"next"}]}
    , try chat.write(a, .{ .model = "m", .system = "S", .context = 4096, .think = null, .tools = null }));
}
