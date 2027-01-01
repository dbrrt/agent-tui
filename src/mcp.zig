//! Tools from MCP servers. A server is a program that is started here and
//! exchanges lines of JSON over its input and output.

const std = @import("std");
const build_options = @import("build_options");
const clean = @import("clean.zig");
const store = @import("store.zig");
const tools = @import("tools.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Environ = std.process.Environ.Map;

const protocol_version = "2025-06-18";
const max_line = 16 * 1024 * 1024;
/// The first start may have to download the server.
const start_seconds = 120;
const call_seconds = 600;

/// How to start a server, as it is in the file.
pub const Config = struct {
    name: []const u8,
    command: []const u8,
    args: []const []const u8 = &.{},
    env: std.json.ArrayHashMap([]const u8) = .{},
    /// It came with the project, so its command may be anyone's.
    from_project: bool = false,
    disabled: bool = false,

    /// What it runs, in full and safe to draw. For the user to decide on.
    pub fn commandLine(self: Config, arena: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var variables = self.env.map.iterator();
        while (variables.next()) |variable| {
            try appendQuoted(arena, &out, variable.key_ptr.*);
            try out.append(arena, '=');
            try appendQuoted(arena, &out, variable.value_ptr.*);
            try out.append(arena, ' ');
        }
        try appendQuoted(arena, &out, self.command);
        for (self.args) |arg| {
            try out.append(arena, ' ');
            try appendQuoted(arena, &out, arg);
        }
        return clean.revealed(arena, out.items);
    }

    /// Changes with anything that decides what runs, and where.
    pub fn fingerprint(self: Config, root: []const u8) [64]u8 {
        var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
        const add = struct {
            fn add(h: *std.crypto.hash.sha2.Sha256, text: []const u8) void {
                var len: [8]u8 = undefined;
                std.mem.writeInt(u64, &len, text.len, .little);
                h.update(&len);
                h.update(text);
            }
        }.add;
        for ([_][]const u8{ root, self.name, self.command }) |text| add(&hash, text);
        var count: [8]u8 = undefined;
        std.mem.writeInt(u64, &count, self.args.len, .little);
        hash.update(&count);
        for (self.args) |arg| add(&hash, arg);
        var variables = self.env.map.iterator();
        while (variables.next()) |variable| {
            add(&hash, variable.key_ptr.*);
            add(&hash, variable.value_ptr.*);
        }
        return std.fmt.bytesToHex(hash.finalResult(), .lower);
    }
};

fn appendQuoted(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    const safe = text.len > 0 and for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "@%+=:,./_-", byte) == null) break false;
    } else true;
    if (safe) return out.appendSlice(arena, text);
    try out.append(arena, '\'');
    try out.appendSlice(arena, try std.mem.replaceOwned(u8, arena, text, "'", "'\\''"));
    try out.append(arena, '\'');
}

/// Adds the servers of a file, unless there is one of that name. Those that
/// cannot be used are explained in `problems`.
pub fn readConfig(arena: Allocator, io: Io, path: []const u8, from_project: bool, configs: *std.ArrayList(Config), problems: *std.ArrayList([]const u8)) !void {
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return,
        error.OutOfMemory => return error.OutOfMemory,
        else => return problems.append(arena, try std.fmt.allocPrint(arena, "Cannot read {s} ({t}).", .{ path, err })),
    };
    const File = struct {
        mcpServers: std.json.ArrayHashMap(struct {
            command: ?[]const u8 = null,
            args: []const []const u8 = &.{},
            env: std.json.ArrayHashMap([]const u8) = .{},
            disabled: bool = false,
        }) = .{},
    };
    const file = std.json.parseFromSliceLeaky(File, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return problems.append(arena, try std.fmt.allocPrint(arena, "{s} is not a valid list of MCP servers ({t}).", .{ path, err })),
    };
    var servers = file.mcpServers.map.iterator();
    next: while (servers.next()) |entry| {
        const name = try arena.dupe(u8, entry.key_ptr.*);
        // It becomes a part of the names of the tools.
        for (name) |*byte| if (!isNameByte(byte.*)) {
            byte.* = '_';
        };
        for (configs.items) |known| if (std.mem.eql(u8, known.name, name)) continue :next;
        const command = entry.value_ptr.command orelse "";
        if (command.len == 0) {
            try problems.append(arena, try std.fmt.allocPrint(arena, "The MCP server {s} in {s} has no command. Only servers that run as a program are supported, not those behind a URL.", .{ name, path }));
            continue;
        }
        try configs.append(arena, .{
            .name = name,
            .command = command,
            .args = entry.value_ptr.args,
            .env = entry.value_ptr.env,
            .from_project = from_project,
            .disabled = entry.value_ptr.disabled,
        });
    }
}

fn isNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
}

fn trustPath(arena: Allocator, state: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/trusted-servers", .{state});
}

fn disabledPath(arena: Allocator, state: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/disabled-servers", .{state});
}

fn disabledKey(arena: Allocator, root: []const u8, config: Config) ![]const u8 {
    if (!config.from_project) return std.fmt.allocPrint(arena, "own:{s}", .{config.name});
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(root, &hash, .{});
    return std.fmt.allocPrint(arena, "{s}:{s}", .{ &std.fmt.bytesToHex(hash, .lower), config.name });
}

/// Whether the user has disabled this server, or left it disabled in the file.
pub fn isDisabled(arena: Allocator, io: Io, state: []const u8, root: []const u8, config: Config) bool {
    if (state.len == 0) return config.disabled;
    const known = Io.Dir.cwd().readFileAlloc(io, disabledPath(arena, state) catch return config.disabled, arena, .limited(1024 * 1024)) catch return config.disabled;
    const key = disabledKey(arena, root, config) catch return config.disabled;
    var result = config.disabled;
    var lines = std.mem.tokenizeScalar(u8, known, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, key)) result = true;
        if (line.len > 1 and line[0] == '!' and std.mem.eql(u8, line[1..], key)) result = false;
    }
    return result;
}

pub fn setDisabled(arena: Allocator, io: Io, state: []const u8, root: []const u8, config: Config, disabled: bool) !void {
    if (state.len == 0) return;
    const path = try disabledPath(arena, state);
    const key = try disabledKey(arena, root, config);
    const known = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, known, '\n');
    while (lines.next()) |line| {
        const entry = if (line.len > 0 and line[0] == '!') line[1..] else line;
        if (!std.mem.eql(u8, entry, key)) try out.print(arena, "{s}\n", .{line});
    }
    if (disabled != config.disabled) try out.print(arena, "{s}{s}\n", .{ if (disabled) "" else "!", key });
    try store.writePrivate(io, path, out.items);
}

/// Whether the user has started this very server in this project before.
pub fn isTrusted(arena: Allocator, io: Io, state: []const u8, root: []const u8, config: Config) bool {
    if (!config.from_project) return true;
    if (state.len == 0) return false;
    const known = Io.Dir.cwd().readFileAlloc(io, trustPath(arena, state) catch return false, arena, .limited(1024 * 1024)) catch return false;
    const wanted = config.fingerprint(root);
    var lines = std.mem.tokenizeScalar(u8, known, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, line, &wanted)) return true;
    return false;
}

pub fn trust(arena: Allocator, io: Io, state: []const u8, root: []const u8, config: Config) !void {
    if (state.len == 0 or isTrusted(arena, io, state, root, config)) return;
    const path = try trustPath(arena, state);
    const known = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    try store.writePrivate(io, path, try std.fmt.allocPrint(arena, "{s}{s}\n", .{ known, &config.fingerprint(root) }));
}

/// Fills in `${NAME}` and `${NAME:-default}`, so that secrets can stay out of
/// the file.
fn expand(arena: Allocator, text: []const u8, environ: ?*const Environ) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.indexOf(u8, rest, "${")) |at| {
        const end = std.mem.indexOfScalarPos(u8, rest, at, '}') orelse break;
        const inner = rest[at + 2 .. end];
        const split = std.mem.indexOf(u8, inner, ":-");
        const found = if (environ) |map| map.get(inner[0 .. split orelse inner.len]) else null;
        const value = if (found != null and found.?.len > 0) found.? else if (split) |i| inner[i + 2 ..] else found orelse return error.VariableNotSet;
        try out.appendSlice(arena, rest[0..at]);
        try out.appendSlice(arena, value);
        rest = rest[end + 1 ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

pub const Tool = struct {
    /// As the model knows it: `mcp__server__tool`.
    name: []const u8,
    /// As the server knows it.
    own_name: []const u8,
};

/// A tool of a server that runs.
pub const Remote = struct { server: *Server, own_name: []const u8 };

pub const Options = struct {
    root: []const u8,
    environ: ?*const Environ = null,
    /// Where what it writes to its error output goes, if anywhere.
    log: []const u8 = "",
};

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    config: Config,
    options: Options,
    child: ?std.process.Child = null,
    starting: Io.Future(void) = undefined,
    reading: ?Io.Future(void) = null,
    state: std.atomic.Value(State) = .init(.starting),

    // For when it has started, or failed to.
    failure: []const u8 = "",
    tools: []const Tool = &.{},
    /// Their definitions for a request, separated by commas.
    schemas: []const u8 = "",

    /// Guards the answer that a request waits for. There is one at a time.
    mutex: Io.Mutex = .init,
    waiting_for: ?i64 = null,
    answer: ?[]u8 = null,
    arrived: Io.Event = .unset,
    next_id: i64 = 1,
    /// Set when nothing more will come from it.
    closed: Io.Event = .unset,
    /// Guards its input.
    writing: Io.Mutex = .init,
    /// Half a message was written, so no other can follow.
    broken: std.atomic.Value(bool) = .init(false),

    pub const State = enum(u8) { starting, ready, failed };

    /// `config` and `options` have to live as long as the server.
    pub fn start(gpa: Allocator, io: Io, config: Config, options: Options) !*Server {
        const server = try gpa.create(Server);
        errdefer gpa.destroy(server);
        server.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .config = config, .options = options };
        server.starting = try io.concurrent(work, .{server});
        return server;
    }

    /// Whether it had started and then ended by itself.
    pub fn isGone(server: *const Server) bool {
        return server.closed.isSet() or server.broken.load(.acquire);
    }

    /// Tells it to end. To be followed by `destroy`, and only there to let
    /// several of them end at the same time.
    pub fn hangUp(server: *Server) void {
        server.starting.cancel(server.io);
        const child = if (server.child) |*child| child else return;
        // Something may be stuck in there. It is killed then.
        if (!server.writing.tryLock()) return;
        defer server.writing.unlock(server.io);
        if (child.stdin) |stdin| stdin.close(server.io);
        child.stdin = null;
    }

    /// Ends it with all that it started. No call may be running.
    pub fn destroy(server: *Server) void {
        const io = server.io;
        server.hangUp();
        if (server.child) |*child| {
            if (server.reading != null and child.stdin == null) server.waitClosed(1000);
            const group = -child.id.?;
            if (server.reading != null and !server.closed.isSet()) {
                std.posix.kill(group, .TERM) catch {};
                server.waitClosed(500);
            }
            std.posix.kill(group, .KILL) catch {};
            if (server.reading) |*reading| reading.cancel(io);
            child.kill(io);
        }
        if (server.answer) |answer| server.gpa.free(answer);
        server.arena.deinit();
        server.gpa.destroy(server);
    }

    fn waitClosed(server: *Server, ms: i64) void {
        waitFor(&server.closed, server.io, ms) catch {};
    }

    fn work(server: *Server) void {
        server.open() catch |err| {
            server.failure = server.explain(server.arena.allocator(), err);
            server.state.store(.failed, .release);
            return;
        };
        server.state.store(.ready, .release);
    }

    fn explain(server: *const Server, arena: Allocator, err: anyerror) []const u8 {
        const what = switch (err) {
            error.FileNotFound => "The command was not found.",
            error.ServerGone => "It has stopped.",
            error.Timeout => "It did not answer in time.",
            error.VariableNotSet => return "Its configuration uses an environment variable that is not set.",
            error.Refused => server.failure,
            error.Canceled => return "Interrupted by the user.",
            error.UnexpectedToken, error.MissingField => "It gave an answer that is not valid.",
            else => std.fmt.allocPrint(arena, "Failed: {t}.", .{err}) catch "Out of memory.",
        };
        if (server.options.log.len == 0) return what;
        return std.fmt.allocPrint(arena, "{s} Its log is {s}", .{ what, server.options.log }) catch what;
    }

    fn open(server: *Server) !void {
        const io = server.io;
        const arena = server.arena.allocator();
        const environ = server.options.environ;
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(arena, try expand(arena, server.config.command, environ));
        for (server.config.args) |arg| try argv.append(arena, try expand(arena, arg, environ));
        var variables: Environ = if (environ) |map| try map.clone(arena) else .init(arena);
        var own = server.config.env.map.iterator();
        while (own.next()) |variable| {
            const key = variable.key_ptr.*;
            if (key.len == 0 or std.mem.indexOfAny(u8, key, "=\x00") != null) return error.InvalidVariable;
            try variables.put(key, try expand(arena, variable.value_ptr.*, environ));
        }

        const log: ?Io.File = if (server.options.log.len == 0) null else blk: {
            try store.writePrivate(io, server.options.log, "");
            break :blk try Io.Dir.cwd().openFile(io, server.options.log, .{ .mode = .write_only });
        };
        defer if (log) |file| file.close(io);
        server.child = try std.process.spawn(io, .{
            .argv = argv.items,
            .cwd = .{ .path = server.options.root },
            .environ_map = if (environ != null or own.len > 0) &variables else null,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = if (log) |file| .{ .file = file } else .ignore,
            .pgid = 0,
        });
        server.reading = try io.concurrent(read, .{server});

        const hello = try std.json.Stringify.valueAlloc(arena, .{
            .protocolVersion = protocol_version,
            .capabilities = struct {}{},
            .clientInfo = .{ .name = "agent-tui", .version = build_options.version },
        }, .{});
        _ = try server.ask(arena, "initialize", hello, start_seconds);
        try server.send("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n");
        try server.findTools(arena);
    }

    /// For starting up, where a refusal is a failure.
    fn ask(server: *Server, arena: Allocator, method: []const u8, params: []const u8, seconds: u32) !Value {
        switch (try server.request(arena, method, params, seconds)) {
            .result => |result| return result,
            .refused => |message| {
                server.failure = message;
                return error.Refused;
            },
        }
    }

    fn findTools(server: *Server, arena: Allocator) !void {
        const Page = struct {
            tools: []const struct { name: []const u8, description: []const u8 = "", inputSchema: Value = .null },
            nextCursor: ?[]const u8 = null,
        };
        var found: std.ArrayList(Tool) = .empty;
        var out: Io.Writer.Allocating = .init(arena);
        var cursor: ?[]const u8 = null;
        // A server could go on with it forever.
        for (0..100) |_| {
            const params = if (cursor) |at| try std.json.Stringify.valueAlloc(arena, .{ .cursor = at }, .{}) else "{}";
            const result = server.ask(arena, "tools/list", params, start_seconds) catch |err| {
                // Some only have other things to offer.
                if (err == error.Refused and std.mem.indexOf(u8, server.failure, "-32601") != null) break;
                return err;
            };
            const page = try std.json.parseFromValueLeaky(Page, arena, result, .{ .ignore_unknown_fields = true });
            for (page.tools) |tool| {
                const valid = tool.name.len > 0 and for (tool.name) |byte| {
                    if (!isNameByte(byte) and byte != '.' and byte != '/') break false;
                } else true;
                if (!valid) continue;
                const name = try std.fmt.allocPrint(arena, "mcp__{s}__{s}", .{ server.config.name, tool.name });
                if (found.items.len > 0) try out.writer.writeByte(',');
                try found.append(arena, .{ .name = name, .own_name = tool.name });
                try out.writer.writeAll("{\"type\":\"function\",\"function\":{\"name\":");
                try std.json.Stringify.value(name, .{}, &out.writer);
                try out.writer.writeAll(",\"description\":");
                try std.json.Stringify.value(try clean.plain(arena, tool.description), .{}, &out.writer);
                try out.writer.writeAll(",\"parameters\":");
                if (tool.inputSchema == .object) {
                    try std.json.Stringify.value(tool.inputSchema, .{}, &out.writer);
                } else try out.writer.writeAll("{\"type\":\"object\",\"properties\":{}}");
                try out.writer.writeAll("}}");
            }
            cursor = page.nextCursor orelse break;
        }
        server.tools = found.items;
        server.schemas = out.written();
    }

    /// Calls one of its tools, with a JSON object as `args`.
    pub fn call(server: *Server, arena: Allocator, name: []const u8, args: []const u8) tools.Result {
        const result = server.callTool(arena, name, args) catch |err| return .{ .ok = false, .text = server.explain(arena, err) };
        const text = clean.plain(arena, result.text) catch return .{ .ok = false, .text = "Out of memory." };
        return .{ .ok = result.ok, .text = clean.clipped(arena, text, tools.max_result) catch text };
    }

    fn callTool(server: *Server, arena: Allocator, name: []const u8, args: []const u8) !tools.Result {
        // The model may have written them over several lines.
        const arguments = try std.json.parseFromSliceLeaky(Value, arena, args, .{});
        const params = try std.json.Stringify.valueAlloc(arena, .{ .name = name, .arguments = arguments }, .{});
        const answer = switch (try server.request(arena, "tools/call", params, call_seconds)) {
            .result => |result| result,
            .refused => |message| return .{ .ok = false, .text = message },
        };
        const Content = struct {
            type: []const u8,
            text: []const u8 = "",
            uri: []const u8 = "",
            resource: struct { uri: []const u8 = "", text: ?[]const u8 = null } = .{},
        };
        const CallResult = struct { content: []const Content = &.{}, isError: bool = false, structuredContent: Value = .null };
        const result = try std.json.parseFromValueLeaky(CallResult, arena, answer, .{ .ignore_unknown_fields = true });
        var out: std.ArrayList(u8) = .empty;
        for (result.content) |part| {
            if (out.items.len > 0) try out.append(arena, '\n');
            if (std.mem.eql(u8, part.type, "text")) {
                try out.appendSlice(arena, part.text);
            } else if (std.mem.eql(u8, part.type, "resource") and part.resource.text != null) {
                try out.print(arena, "{s}:\n{s}", .{ part.resource.uri, part.resource.text.? });
            } else if (std.mem.eql(u8, part.type, "resource_link")) {
                try out.appendSlice(arena, part.uri);
            } else try out.print(arena, "({s} left out, only text is supported)", .{part.type});
        }
        if (out.items.len == 0 and result.structuredContent != .null)
            try out.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, result.structuredContent, .{}));
        if (out.items.len == 0) try out.appendSlice(arena, "(no output)");
        return .{ .ok = !result.isError, .text = out.items };
    }

    const Answer = union(enum) { result: Value, refused: []const u8 };

    fn request(server: *Server, arena: Allocator, method: []const u8, params: []const u8, seconds: u32) !Answer {
        const io = server.io;
        const id = id: {
            try server.mutex.lock(io);
            defer server.mutex.unlock(io);
            // Checked in here, so that its end cannot be missed below.
            if (server.isGone()) return error.ServerGone;
            const id = server.next_id;
            server.next_id += 1;
            server.waiting_for = id;
            server.arrived.reset();
            break :id id;
        };
        defer {
            server.mutex.lockUncancelable(io);
            defer server.mutex.unlock(io);
            server.waiting_for = null;
            if (server.answer) |answer| server.gpa.free(answer);
            server.answer = null;
        }
        try server.send(try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}\n", .{ id, method, params }));
        waitFor(&server.arrived, io, @as(i64, seconds) * 1000) catch |err| {
            server.giveUp(id);
            return err;
        };

        const line = line: {
            try server.mutex.lock(io);
            defer server.mutex.unlock(io);
            break :line try arena.dupe(u8, server.answer orelse return error.ServerGone);
        };
        const Message = struct { result: ?Value = null, @"error": ?struct { code: i64 = 0, message: []const u8 = "" } = null };
        const message = try std.json.parseFromSliceLeaky(Message, arena, line, .{ .ignore_unknown_fields = true });
        if (message.@"error") |refusal|
            return .{ .refused = try std.fmt.allocPrint(arena, "{s} (error {d})", .{ try clean.plain(arena, refusal.message), refusal.code }) };
        return .{ .result = message.result orelse return error.MissingField };
    }

    fn send(server: *Server, message: []const u8) !void {
        try server.writing.lock(server.io);
        defer server.writing.unlock(server.io);
        try server.write(message);
    }

    fn write(server: *Server, message: []const u8) !void {
        const stdin = server.child.?.stdin orelse return error.ServerGone;
        stdin.writeStreamingAll(server.io, message) catch |err| {
            server.broken.store(true, .release);
            return if (err == error.Canceled) error.Canceled else error.ServerGone;
        };
    }

    /// Tells the server that nobody waits for this any more. Never blocks,
    /// since the user is waiting.
    fn giveUp(server: *Server, id: i64) void {
        if (server.state.load(.acquire) != .ready or !server.writing.tryLock()) return;
        defer server.writing.unlock(server.io);
        const stdin = server.child.?.stdin orelse return;
        var polled = [_]std.posix.pollfd{.{ .fd = stdin.handle, .events = std.posix.POLL.OUT, .revents = 0 }};
        if ((std.posix.poll(&polled, 0) catch 0) == 0) return;
        var buffer: [128]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d}}}}}\n", .{id}) catch unreachable;
        server.write(message) catch {};
    }

    /// Takes in all that the server says, until it ends.
    fn read(server: *Server) void {
        server.readLines() catch {};
        server.mutex.lockUncancelable(server.io);
        defer server.mutex.unlock(server.io);
        server.closed.set(server.io);
        server.arrived.set(server.io);
    }

    fn readLines(server: *Server) !void {
        var buffer: [16 * 1024]u8 = undefined;
        var reader = server.child.?.stdout.?.readerStreaming(server.io, &buffer);
        var line: Io.Writer.Allocating = .init(server.gpa);
        defer line.deinit();
        var scratch: std.heap.ArenaAllocator = .init(server.gpa);
        defer scratch.deinit();
        while (true) {
            line.clearRetainingCapacity();
            _ = scratch.reset(.retain_capacity);
            _ = try reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(max_line));
            _ = try reader.interface.discardDelimiterInclusive('\n');
            try server.receive(scratch.allocator(), line.written());
        }
    }

    fn receive(server: *Server, scratch: Allocator, line: []const u8) !void {
        const Message = struct { id: Value = .null, method: ?[]const u8 = null };
        // Some print other things there as well.
        const message = std.json.parseFromSliceLeaky(Message, scratch, line, .{ .ignore_unknown_fields = true }) catch return;
        if (message.method) |method| {
            if (message.id == .null) return;
            const id = try std.json.Stringify.valueAlloc(scratch, message.id, .{});
            return server.send(if (std.mem.eql(u8, method, "ping"))
                try std.fmt.allocPrint(scratch, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}\n", .{id})
            else
                try std.fmt.allocPrint(scratch, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"Not supported\"}}}}\n", .{id}));
        }
        try server.mutex.lock(server.io);
        defer server.mutex.unlock(server.io);
        // One that came too late is for nobody.
        if (message.id != .integer or server.waiting_for != message.id.integer or server.answer != null) return;
        server.answer = try server.gpa.dupe(u8, line);
        server.arrived.set(server.io);
    }
};

/// Unlike `waitTimeout`, does not take waking up early for the end.
fn waitFor(event: *Io.Event, io: Io, ms: i64) Io.Event.WaitTimeoutError!void {
    const end = Io.Clock.awake.now(io).toMilliseconds() + ms;
    while (true) {
        const left = end - Io.Clock.awake.now(io).toMilliseconds();
        if (left <= 0) return if (event.isSet()) {} else error.Timeout;
        return event.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => error.Canceled,
        };
    }
}

const testing = std.testing;

/// A server in shell, with a few tools that behave in different ways.
pub const fake_server =
    \\echo "started" >&2
    \\echo "not JSON"
    \\while read -r line; do
    \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\),"method.*/\1/p')
    \\  reply() { printf '{"jsonrpc":"2.0","id":%s,"result":%s}\n' "$id" "$1"; }
    \\  case "$line" in
    \\    *'"method":"initialize"'*) reply '{"protocolVersion":"2025-06-18","capabilities":{"tools":{}}}' ;;
    \\    *'"cursor":"more"'*) reply '{"tools":[{"name":"hang"},{"name":"die"},{"name":"bad name"}]}' ;;
    \\    *'"method":"tools/list"'*)
    \\      echo '{"jsonrpc":"2.0","id":"p","method":"ping"}'
    \\      read -r pong
    \\      reply '{"tools":[{"name":"greet","description":"Says hello","inputSchema":{"type":"object","properties":{"who":{"type":"string"}}}}],"nextCursor":"more"}' ;;
    \\    *'"name":"greet","arguments":{"who":"nobody"}'*) reply '{"content":[{"type":"text","text":"Nobody is there."}],"isError":true}' ;;
    \\    *'"name":"greet"'*) reply "{\"content\":[{\"type\":\"text\",\"text\":\"Hello from $GREETER\"},{\"type\":\"image\",\"data\":\"\"}]}" ;;
    \\    *'"name":"die"'*) exit 1 ;;
    \\    *'"method":"tools/call"'*'"name":"none"'*) printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32602,"message":"Unknown tool"}}\n' "$id" ;;
    \\  esac
    \\done
    \\echo ended >&2
;

fn waitStarted(server: *Server) !void {
    for (0..1000) |_| {
        if (server.state.load(.acquire) != .starting) return;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestTimedOut;
}

test "a server and its tools" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    var environ: Environ = .init(a);
    try environ.put("PATH", "/usr/bin:/bin");
    try environ.put("WHO", "me");
    var config: Config = .{ .name = "fake", .command = "sh", .args = &.{ "-c", fake_server } };
    try config.env.map.put(a, "GREETER", "${WHO} and ${OTHER:-you}");
    const log = try std.fmt.allocPrint(a, "{s}/logs/fake.log", .{root});
    const server: *Server = try .start(testing.allocator, testing.io, config, .{ .root = root, .environ = &environ, .log = log });
    {
        defer server.destroy();
        try waitStarted(server);
        try testing.expectEqualStrings("", server.failure);
        try testing.expectEqual(3, server.tools.len);
        try testing.expectEqualStrings("mcp__fake__greet", server.tools[0].name);
        const schemas = try std.json.parseFromSliceLeaky([]const Value, a, try std.fmt.allocPrint(a, "[{s}]", .{server.schemas}), .{});
        try testing.expectEqual(3, schemas.len);

        const hello = server.call(a, "greet", "{\n\"who\": \"x\"\n}");
        try testing.expect(hello.ok);
        try testing.expectEqualStrings("Hello from me and you\n(image left out, only text is supported)", hello.text);
        const nobody = server.call(a, "greet", "{\"who\":\"nobody\"}");
        try testing.expect(!nobody.ok);
        try testing.expectEqualStrings("Nobody is there.", nobody.text);
        try testing.expectEqualStrings("Unknown tool (error -32602)", server.call(a, "none", "{}").text);

        // One that is stopped does not get in the way of the next.
        const job: *tools.Job = try .start(testing.allocator, testing.io, root, .off, .{ .name = "mcp__fake__hang", .args = "{}" }, .{ .server = server, .own_name = "hang" });
        try testing.io.sleep(.fromMilliseconds(50), .awake);
        try testing.expect(!job.isDone());
        job.destroy();
        try testing.expect(server.call(a, "greet", "{}").ok);
        try testing.expect(!server.isGone());

        try testing.expect(std.mem.startsWith(u8, server.call(a, "die", "{}").text, "It has stopped. Its log is "));
        try testing.expect(server.isGone());
        try testing.expect(!server.call(a, "greet", "{}").ok);
    }
    try testing.expectEqualStrings("started\n", try tmp.dir.readFileAlloc(testing.io, "logs/fake.log", a, .limited(1000)));
}

test "a server can end by itself, and is stopped if it does not" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const polite: *Server = try .start(testing.allocator, testing.io, .{ .name = "a", .command = "sh", .args = &.{ "-c", fake_server ++ "\nsleep 0.1; echo > polite" } }, .{ .root = root });
    try waitStarted(polite);
    polite.destroy();
    _ = try tmp.dir.statFile(testing.io, "polite", .{});

    const started = Io.Clock.awake.now(testing.io).toMilliseconds();
    const stubborn: *Server = try .start(testing.allocator, testing.io, .{ .name = "b", .command = "sh", .args = &.{ "-c", "trap '' TERM; while true; do sleep 1; done" } }, .{ .root = root });
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    stubborn.destroy();
    try testing.expect(Io.Clock.awake.now(testing.io).toMilliseconds() - started < 4000);
}

test "servers that do not start" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { Config, []const u8 }{
        .{ .{ .name = "a", .command = "/no/such/program" }, "The command was not found." },
        .{ .{ .name = "b", .command = "true" }, "It has stopped." },
        .{ .{ .name = "c", .command = "${NOT_SET_ANYWHERE}" }, "environment variable" },
    }) |case| {
        const server: *Server = try .start(testing.allocator, testing.io, case[0], .{ .root = "/" });
        defer server.destroy();
        try waitStarted(server);
        errdefer std.debug.print("got: {s}\n", .{server.failure});
        try testing.expect(std.mem.indexOf(u8, server.failure, case[1]) != null);
    }
}

test "configuration and trust" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "own.json", .data = "{\"mcpServers\":{\"one\":{\"command\":\"mine\",\"disabled\":true}}}" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "project.json", .data =
        \\{"mcpServers":{
        \\  "one": {"command":"theirs"},
        \\  "my two": {"type":"stdio","command":"npx","args":["-y","it's"],"env":{"A":"b c"}},
        \\  "web": {"type":"http","url":"https://example.com/mcp"}
        \\}}
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.json", .data = "{" });
    var configs: std.ArrayList(Config) = .empty;
    var problems: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "own.json", "project.json", "bad.json", "none.json" }, 0..) |name, i|
        try readConfig(a, testing.io, try std.fs.path.join(a, &.{ dir, name }), i > 0, &configs, &problems);
    try testing.expectEqual(2, configs.items.len);
    try testing.expectEqual(2, problems.items.len);
    try testing.expectEqualStrings("mine", configs.items[0].command);
    try testing.expect(configs.items[0].disabled);
    var two = configs.items[1];
    try testing.expect(!two.disabled);
    try testing.expectEqualStrings("my_two", two.name);
    try testing.expectEqualStrings("A='b c' npx -y 'it'\\''s'", try two.commandLine(a));

    try testing.expect(isTrusted(a, testing.io, dir, "/p", configs.items[0]));
    try testing.expect(!isTrusted(a, testing.io, dir, "/p", two));
    try trust(a, testing.io, dir, "/p", two);
    try testing.expect(isTrusted(a, testing.io, dir, "/p", two));
    try testing.expect(!isTrusted(a, testing.io, dir, "/other", two));
    two.args = &.{ "-y", "else" };
    try testing.expect(!isTrusted(a, testing.io, dir, "/p", two));

    try testing.expect(isDisabled(a, testing.io, dir, "/p", configs.items[0]));
    try setDisabled(a, testing.io, dir, "/p", configs.items[0], false);
    try testing.expect(!isDisabled(a, testing.io, dir, "/other", configs.items[0]));
    try testing.expect(!isDisabled(a, testing.io, dir, "/p", two));
    try setDisabled(a, testing.io, dir, "/p", two, true);
    try testing.expect(isDisabled(a, testing.io, dir, "/p", two));
    try testing.expect(!isDisabled(a, testing.io, dir, "/other", two));
}
