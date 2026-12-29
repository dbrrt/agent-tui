//! Claude Code as the one who does the work. It runs in the background and
//! takes messages and gives events as lines of JSON. It has its own tools, and
//! asks here before it uses one that needs a yes.

const std = @import("std");
const clean = @import("clean.zig");
const client = @import("client.zig");
const Image = @import("image.zig").Image;
const sandbox_mod = @import("sandbox.zig");
const store = @import("store.zig");
const tools = @import("tools.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;
const Sandbox = sandbox_mod.Sandbox;
const Value = std.json.Value;
const string = client.string;

const max_line = 64 * 1024 * 1024;

/// What it calls the models. It knows itself which are the latest.
const models = [_][]const u8{ "default", "opus", "sonnet", "haiku" };

/// Finds out whether it is there and has a login. The address of the server
/// is the program.
pub fn find(lookup: *client.Lookup) !void {
    const arena = lookup.arena.allocator();
    const result = std.process.run(arena, lookup.io, .{
        .argv = &.{ lookup.server.base, "auth", "status" },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } },
    }) catch |err| switch (err) {
        error.FileNotFound => {
            lookup.failure = "Claude Code is not installed. See https://code.claude.com for how to get it.";
            return;
        },
        else => |e| return e,
    };
    const Status = struct { loggedIn: bool = false };
    const status = std.json.parseFromSliceLeaky(Status, arena, result.stdout, .{ .ignore_unknown_fields = true }) catch Status{};
    if (!status.loggedIn) {
        lookup.failure = "Claude Code has no login. Start claude in a terminal and sign in, then try again.";
        return;
    }
    lookup.models = &models;
    _ = lookup.choose("");
    lookup.traits = .{ .has_tools = true, .thinks_by_itself = true, .context = 200_000 };
}

pub const Event = union(enum) {
    /// The conversation can be found again under this name.
    session: []const u8,
    /// A new message of the model begins.
    message,
    piece: struct { thought: []const u8 = "", said: []const u8 = "" },
    call: Call,
    result: struct { id: []const u8, text: []const u8, ok: bool },
    /// It needs a yes for a call.
    question: struct { request: []const u8, call: Call, input: []const u8 },
    /// It does not need the answer any more.
    withdrawn: []const u8,
    done: struct { failure: ?[]const u8 = null, used: usize = 0, context: usize = 0 },
    /// It has ended, and nothing more will come.
    closed,

    pub const Call = struct {
        id: []const u8,
        /// As the tools here would have it, if there is one like it.
        name: []const u8,
        args: []const u8,
    };
};

pub const Batch = struct {
    arena: std.heap.ArenaAllocator,
    events: std.ArrayList(Event) = .empty,

    pub fn deinit(self: *Batch) void {
        self.arena.deinit();
    }
};

/// What the user says, as Claude Code takes it.
pub const Message = struct {
    text: []const u8,
    images: []const Image = &.{},

    pub fn jsonStringify(self: Message, js: anytype) !void {
        if (self.images.len == 0) return js.write(self.text);
        try js.beginArray();
        for (self.images) |image| try js.write(.{ .type = "image", .source = .{ .type = "base64", .media_type = image.mime, .data = image.data } });
        try js.write(.{ .type = "text", .text = self.text });
        try js.endArray();
    }
};

pub const Options = struct {
    program: []const u8,
    root: []const u8,
    /// Its own, with what it needs to reach.
    sandbox: Sandbox,
    env: *const EnvMap,
    model: []const u8,
    /// Empty to begin a new conversation.
    session: []const u8 = "",
    plan: bool = false,
    instructions: []const u8 = "",
    log: []const u8 = "",
};

pub const Agent = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    child: std.process.Child,
    reading: Io.Future(void) = undefined,
    plans: bool,
    log: []const u8,
    requests: usize = 0,

    mutex: Io.Mutex = .init,
    batch: Batch,
    /// Tokens of the last request, which the end of a turn does not tell.
    used: usize = 0,

    /// What `options` has is only needed for this call.
    pub fn start(gpa: Allocator, io: Io, options: Options) !*Agent {
        const agent = try gpa.create(Agent);
        errdefer gpa.destroy(agent);
        agent.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .child = undefined, .plans = options.plan, .log = "", .batch = .{ .arena = .init(gpa) } };
        errdefer agent.arena.deinit();
        const arena = agent.arena.allocator();
        agent.log = try arena.dupe(u8, options.log);

        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{
            options.program,                         "-p",
            "--input-format",                        "stream-json",
            "--output-format",                       "stream-json",
            "--verbose",                             "--include-partial-messages",
            "--permission-prompt-tool",              "stdio",
            // Rules and hooks from elsewhere would answer in place of the user.
            "--setting-sources",                     "",
            "--strict-mcp-config",                   "--disallowedTools",
            "AskUserQuestion",                       "--permission-mode",
            if (options.plan) "plan" else "default",
        });
        if (!std.mem.eql(u8, options.model, models[0])) try argv.appendSlice(arena, &.{ "--model", options.model });
        if (options.session.len > 0) try argv.appendSlice(arena, &.{ "--resume", options.session });
        if (options.instructions.len > 0) try argv.appendSlice(arena, &.{ "--append-system-prompt", options.instructions });

        var env = try options.env.clone(arena);
        // It would think that it runs in another one.
        for ([_][]const u8{ "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SESSION_ID" }) |name| _ = env.swapRemove(name);
        const log: ?Io.File = if (options.log.len == 0) null else blk: {
            try store.writePrivate(io, options.log, "");
            break :blk try Io.Dir.cwd().openFile(io, options.log, .{ .mode = .write_only });
        };
        defer if (log) |file| file.close(io);
        const box = if (options.sandbox == .on) options.sandbox.on else null;
        agent.child = try std.process.spawn(io, .{
            .argv = if (box) |known| try known.command(arena, argv.items) else argv.items,
            .cwd = .{ .path = options.root },
            .environ_map = if (box) |known| &known.env else &env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = if (log) |file| .{ .file = file } else .ignore,
            .pgid = 0,
        });
        errdefer agent.kill();
        agent.reading = try io.concurrent(read, .{agent});
        return agent;
    }

    fn kill(agent: *Agent) void {
        if (agent.child.id) |pid| std.posix.kill(-pid, .KILL) catch {};
        agent.child.kill(agent.io);
    }

    /// Ends it with all that it started. What it said is kept on its side.
    pub fn destroy(agent: *Agent) void {
        if (agent.child.id) |pid| std.posix.kill(-pid, .KILL) catch {};
        agent.reading.cancel(agent.io);
        agent.child.kill(agent.io);
        agent.batch.deinit();
        agent.arena.deinit();
        agent.gpa.destroy(agent);
    }

    /// What has come in since the last call. To be freed by the caller.
    pub fn take(agent: *Agent) Batch {
        agent.mutex.lockUncancelable(agent.io);
        defer agent.mutex.unlock(agent.io);
        const batch = agent.batch;
        agent.batch = .{ .arena = .init(agent.gpa) };
        return batch;
    }

    fn send(agent: *Agent, message: anytype) !void {
        const line = try std.json.Stringify.valueAlloc(agent.gpa, message, .{});
        defer agent.gpa.free(line);
        const stdin = agent.child.stdin orelse return error.AgentGone;
        try stdin.writeStreamingAll(agent.io, line);
        try stdin.writeStreamingAll(agent.io, "\n");
    }

    pub fn say(agent: *Agent, message: Message, plan: bool) !void {
        if (plan != agent.plans) {
            agent.requests += 1;
            var id: [32]u8 = undefined;
            try agent.send(.{
                .type = "control_request",
                .request_id = std.fmt.bufPrint(&id, "agent-tui-{d}", .{agent.requests}) catch unreachable,
                .request = .{ .subtype = "set_permission_mode", .mode = if (plan) "plan" else "default" },
            });
            agent.plans = plan;
        }
        try agent.send(.{ .type = "user", .message = .{ .role = "user", .content = message } });
    }

    /// `input` is what the question had.
    pub fn allow(agent: *Agent, request: []const u8, input: []const u8) !void {
        var scratch: std.heap.ArenaAllocator = .init(agent.gpa);
        defer scratch.deinit();
        const value = try std.json.parseFromSliceLeaky(Value, scratch.allocator(), input, .{});
        try agent.answer(request, .{ .behavior = "allow", .updatedInput = value });
    }

    /// With `stops`, it ends its turn too.
    pub fn deny(agent: *Agent, request: []const u8, reason: []const u8, stops: bool) !void {
        try agent.answer(request, .{ .behavior = "deny", .message = reason, .interrupt = stops });
    }

    fn answer(agent: *Agent, request: []const u8, response: anytype) !void {
        try agent.send(.{ .type = "control_response", .response = .{ .subtype = "success", .request_id = request, .response = response } });
    }

    // --- What it says, on another thread ---

    fn read(agent: *Agent) void {
        agent.readAll() catch {};
        agent.push(.closed) catch {};
    }

    fn readAll(agent: *Agent) !void {
        var buffer: [64 * 1024]u8 = undefined;
        var reader = agent.child.stdout.?.readerStreaming(agent.io, &buffer);
        var line: Io.Writer.Allocating = .init(agent.gpa);
        defer line.deinit();
        var scratch: std.heap.ArenaAllocator = .init(agent.gpa);
        defer scratch.deinit();
        while (true) {
            line.clearRetainingCapacity();
            _ = scratch.reset(.{ .retain_with_limit = 1024 * 1024 });
            _ = try reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(max_line));
            const ended = if (reader.interface.discardDelimiterInclusive('\n')) |_| false else |_| true;
            // A line that is something else does no harm.
            const value = std.json.parseFromSliceLeaky(Value, scratch.allocator(), line.written(), .{}) catch .null;
            if (value == .object) try agent.understand(scratch.allocator(), value);
            if (ended) return;
        }
    }

    fn push(agent: *Agent, event: Event) !void {
        agent.mutex.lockUncancelable(agent.io);
        defer agent.mutex.unlock(agent.io);
        const arena = agent.batch.arena.allocator();
        try agent.batch.events.append(arena, try copied(arena, event));
    }

    fn understand(agent: *Agent, scratch: Allocator, value: Value) !void {
        const kind = string(value, "type");
        const is = struct {
            fn is(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.is;
        // Only the calls of its helpers that need a yes are shown.
        const from_helper = string(value, "parent_tool_use_id").len > 0;
        if (is(kind, "system")) {
            if (is(string(value, "subtype"), "init")) try agent.push(.{ .session = string(value, "session_id") });
        } else if (is(kind, "stream_event")) {
            if (from_helper) return;
            const event = inside(value, "event");
            if (is(string(event, "type"), "message_start")) {
                agent.used = tokens(inside(inside(event, "message"), "usage"));
                try agent.push(.message);
            } else if (is(string(event, "type"), "content_block_delta")) {
                const delta = inside(event, "delta");
                const thought = string(delta, "thinking");
                const said = string(delta, "text");
                if (thought.len + said.len > 0) try agent.push(.{ .piece = .{
                    .thought = try clean.withoutTabs(scratch, try clean.plain(scratch, thought)),
                    .said = try clean.plain(scratch, said),
                } });
            }
        } else if (is(kind, "assistant")) {
            if (from_helper) return;
            for (items(inside(inside(value, "message"), "content"))) |part| {
                if (is(string(part, "type"), "tool_use")) try agent.push(.{ .call = try callOf(scratch, string(part, "id"), string(part, "name"), inside(part, "input")) });
            }
        } else if (is(kind, "user")) {
            for (items(inside(inside(value, "message"), "content"))) |part| {
                if (!is(string(part, "type"), "tool_result")) continue;
                const failed = inside(part, "is_error");
                try agent.push(.{ .result = .{
                    .id = string(part, "tool_use_id"),
                    .text = try clean.clipped(scratch, try clean.plain(scratch, try textOf(scratch, inside(part, "content"))), tools.max_result),
                    .ok = !(failed == .bool and failed.bool),
                } });
            }
        } else if (is(kind, "control_request")) {
            const request = inside(value, "request");
            const id = string(value, "request_id");
            // Without an answer it would wait forever.
            if (!is(string(request, "subtype"), "can_use_tool")) return agent.send(.{ .type = "control_response", .response = .{ .subtype = "error", .request_id = id, .@"error" = "Not supported by agent-tui" } });
            const input = inside(request, "input");
            try agent.push(.{ .question = .{
                .request = id,
                .call = try callOf(scratch, string(request, "tool_use_id"), string(request, "tool_name"), input),
                .input = try std.json.Stringify.valueAlloc(scratch, input, .{}),
            } });
        } else if (is(kind, "control_cancel_request")) {
            try agent.push(.{ .withdrawn = string(value, "request_id") });
        } else if (is(kind, "result")) {
            const failed = inside(value, "is_error");
            const refused = failed == .bool and failed.bool;
            var reason = string(value, "result");
            for (items(inside(value, "errors"))) |one| if (reason.len == 0 and one == .string) {
                reason = one.string;
            };
            if (reason.len == 0) reason = string(value, "subtype");
            var context: usize = 0;
            const usage = inside(value, "modelUsage");
            // It may have used a smaller one on the side.
            if (usage == .object) for (usage.object.values()) |one| {
                context = @max(context, integer(one, "contextWindow"));
            };
            try agent.push(.{ .done = .{
                .failure = if (refused or !is(string(value, "subtype"), "success")) try clean.plain(scratch, reason) else null,
                .used = agent.used,
                .context = context,
            } });
        }
    }
};

fn copied(arena: Allocator, event: Event) !Event {
    const copy = struct {
        fn call(a: Allocator, from: Event.Call) !Event.Call {
            return .{ .id = try a.dupe(u8, from.id), .name = try a.dupe(u8, from.name), .args = try a.dupe(u8, from.args) };
        }
    };
    return switch (event) {
        .message, .closed => event,
        .session => |id| .{ .session = try arena.dupe(u8, id) },
        .withdrawn => |id| .{ .withdrawn = try arena.dupe(u8, id) },
        .piece => |piece| .{ .piece = .{ .thought = try arena.dupe(u8, piece.thought), .said = try arena.dupe(u8, piece.said) } },
        .call => |call| .{ .call = try copy.call(arena, call) },
        .result => |result| .{ .result = .{ .id = try arena.dupe(u8, result.id), .text = try arena.dupe(u8, result.text), .ok = result.ok } },
        .question => |question| .{ .question = .{ .request = try arena.dupe(u8, question.request), .call = try copy.call(arena, question.call), .input = try arena.dupe(u8, question.input) } },
        .done => |done| .{ .done = .{ .failure = if (done.failure) |text| try arena.dupe(u8, text) else null, .used = done.used, .context = done.context } },
    };
}

fn inside(value: Value, field: []const u8) Value {
    if (value != .object) return .null;
    return value.object.get(field) orelse .null;
}

fn items(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}

fn integer(value: Value, field: []const u8) usize {
    const found = inside(value, field);
    return if (found == .integer) std.math.cast(usize, found.integer) orelse 0 else 0;
}

fn tokens(usage: Value) usize {
    return integer(usage, "input_tokens") + integer(usage, "cache_creation_input_tokens") + integer(usage, "cache_read_input_tokens") + integer(usage, "output_tokens");
}

fn textOf(arena: Allocator, content: Value) ![]const u8 {
    if (content == .string) return content.string;
    var out: std.ArrayList(u8) = .empty;
    for (items(content)) |part| {
        const text = string(part, "text");
        if (text.len == 0) continue;
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, text);
    }
    return out.items;
}

/// Puts a call the way the tools here have it, so that it is shown the same,
/// and other models understand it later.
fn callOf(arena: Allocator, id: []const u8, name: []const u8, input: Value) !Event.Call {
    const Field = struct { []const u8, []const u8 };
    const Same = struct { name: []const u8, ours: tools.Tool, fields: []const Field };
    const same = [_]Same{
        .{ .name = "Bash", .ours = .bash, .fields = &.{.{ "command", "command" }} },
        .{ .name = "Read", .ours = .read_file, .fields = &.{ .{ "file_path", "path" }, .{ "offset", "offset" }, .{ "limit", "limit" } } },
        .{ .name = "Edit", .ours = .edit_file, .fields = &.{ .{ "file_path", "path" }, .{ "old_string", "old_string" }, .{ "new_string", "new_string" }, .{ "replace_all", "replace_all" } } },
        .{ .name = "Write", .ours = .write_file, .fields = &.{ .{ "file_path", "path" }, .{ "content", "content" } } },
        .{ .name = "Grep", .ours = .search, .fields = &.{ .{ "pattern", "pattern" }, .{ "path", "path" } } },
        .{ .name = "Glob", .ours = .list_files, .fields = &.{ .{ "pattern", "pattern" }, .{ "path", "path" } } },
    };
    for (same) |one| if (std.mem.eql(u8, one.name, name)) {
        var out: Io.Writer.Allocating = .init(arena);
        var js: std.json.Stringify = .{ .writer = &out.writer };
        try js.beginObject();
        for (one.fields) |field| {
            const value = inside(input, field[0]);
            if (value == .null) continue;
            try js.objectField(field[1]);
            try js.write(value);
        }
        try js.endObject();
        return .{ .id = id, .name = @tagName(one.ours), .args = out.written() };
    };
    return .{ .id = id, .name = try clean.plain(arena, name), .args = if (input == .object) try std.json.Stringify.valueAlloc(arena, input, .{}) else "{}" };
}

// --- Its place in the sandbox ---

const domains = [_][]const u8{ "*.anthropic.com", "claude.ai", "*.claude.ai", "claude.com", "*.claude.com" };
const variables = [_][]const u8{ "ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN" };
const login_file = ".claude/.credentials.json";

/// The real path of the program, as a link in the PATH leads to somewhere
/// that is not in the sandbox.
pub fn locate(arena: Allocator, io: Io, env: *const EnvMap, name: []const u8) !?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return Io.Dir.cwd().realPathFileAlloc(io, name, arena) catch null;
    var paths = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", ':');
    while (paths.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        const path = try std.fs.path.join(arena, &.{ dir, name });
        Io.Dir.cwd().access(io, path, .{ .execute = true }) catch continue;
        return Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch continue;
    }
    return null;
}

/// What the sandbox has to allow for it. `program` is a real path.
pub fn needs(arena: Allocator, program: []const u8) !sandbox_mod.Extra {
    const mark = "/node_modules/@anthropic-ai/claude-code/";
    const path = if (std.mem.indexOf(u8, program, mark)) |at| program[0 .. at + mark.len - 1] else program;
    return .{ .mounts = try arena.dupe(sandbox_mod.Mount, &.{.{ .path = path }}), .domains = &domains, .variables = &variables };
}

const Login = struct {
    text: []const u8,
    expires: i64,

    fn read(arena: Allocator, io: Io, home: []const u8) !?Login {
        const path = try std.fs.path.join(arena, &.{ home, login_file });
        // In the sandbox it could be a link to anything.
        const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
        if (stat.kind != .file) return null;
        const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch return null;
        const value = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch return null;
        const expires = inside(inside(value, "claudeAiOauth"), "expiresAt");
        return if (expires == .integer) .{ .text = text, .expires = expires.integer } else null;
    }
};

/// Its home in the sandbox. The commands of other models have another one, so
/// that they do not find the login. To be freed by the caller.
pub fn ownHome(gpa: Allocator, store_dir: []const u8) ![]const u8 {
    return if (store_dir.len == 0) gpa.dupe(u8, "") else std.fmt.allocPrint(gpa, "{s}-claude", .{store_dir});
}

/// Makes the newer login that of both homes. The sandbox gets nothing else of
/// `~/.claude`, and a login that was renewed in there has to come back, since
/// the old one ends with that.
pub fn shareLogin(gpa: Allocator, io: Io, home: []const u8, boxed_home: []const u8) !void {
    if (home.len == 0 or boxed_home.len == 0) return;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const outside = try Login.read(arena, io, home) orelse return;
    const boxed = try Login.read(arena, io, boxed_home);
    if (boxed) |known| {
        if (known.expires == outside.expires) return;
        if (known.expires > outside.expires) return store.writePrivate(io, try std.fs.path.join(arena, &.{ home, login_file }), known.text);
    }
    try store.writePrivate(io, try std.fs.path.join(arena, &.{ boxed_home, login_file }), outside.text);
}

const testing = std.testing;

test "calls look like those of the tools here" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][4][]const u8{
        .{ "Bash", "{\"command\":\"ls\",\"description\":\"x\",\"timeout\":1000}", "bash", "{\"command\":\"ls\"}" },
        .{ "Edit", "{\"file_path\":\"/a\",\"old_string\":\"b\",\"new_string\":\"c\"}", "edit_file", "{\"path\":\"/a\",\"old_string\":\"b\",\"new_string\":\"c\"}" },
        .{ "WebSearch", "{\"query\":\"x\"}", "WebSearch", "{\"query\":\"x\"}" },
    }) |case| {
        const call = try callOf(a, "id", case[0], try std.json.parseFromSliceLeaky(Value, a, case[1], .{}));
        try testing.expectEqualStrings(case[2], call.name);
        try testing.expectEqualStrings(case[3], call.args);
    }
}

test "the newer login counts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const home = try std.fs.path.join(a, &.{ base, "home" });
    const boxed = try std.fs.path.join(a, &.{ base, "boxed" });
    const login = struct {
        fn login(comptime expires: []const u8) []const u8 {
            return "{\"claudeAiOauth\":{\"expiresAt\":" ++ expires ++ "}}";
        }
    }.login;
    try shareLogin(testing.allocator, testing.io, home, boxed);
    try testing.expectEqual(null, try Login.read(a, testing.io, boxed));
    try tmp.dir.createDirPath(testing.io, "home/.claude");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "home/.claude/.credentials.json", .data = login("5") });
    try shareLogin(testing.allocator, testing.io, home, boxed);
    try testing.expectEqual(5, (try Login.read(a, testing.io, boxed)).?.expires);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "boxed/.claude/.credentials.json", .data = login("7") });
    try shareLogin(testing.allocator, testing.io, home, boxed);
    try testing.expectEqual(7, (try Login.read(a, testing.io, home)).?.expires);
    // What is broken in the sandbox does not get out.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "boxed/.claude/.credentials.json", .data = "{}" });
    try shareLogin(testing.allocator, testing.io, home, boxed);
    try testing.expectEqual(7, (try Login.read(a, testing.io, home)).?.expires);
}
