//! The parts of Ollama's API that a conversation needs. Requests run on
//! another thread and are polled by the UI.

const std = @import("std");
const clean = @import("clean.zig");
const tools = @import("tools.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// One line of a reply may hold a whole file, as the argument of a call.
const max_line = 16 * 1024 * 1024;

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

const Exchange = struct {
    client: std.http.Client,
    request: std.http.Client.Request,
    response: std.http.Client.Response,
    transfer: [16 * 1024]u8 = undefined,

    /// Sends the request and receives the head of the response. `self` must
    /// not move afterwards.
    fn open(self: *Exchange, gpa: Allocator, io: Io, url: []const u8, body: ?[]u8) !void {
        self.client = .{ .allocator = gpa, .io = io };
        errdefer self.client.deinit();
        self.request = try self.client.request(if (body == null) .GET else .POST, try .parse(url), .{
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = .{
                .content_type = if (body == null) .default else .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
            },
        });
        errdefer self.closeRequest();
        if (body) |bytes| try self.request.sendBodyComplete(bytes) else try self.request.sendBodiless();
        self.response = try self.request.receiveHead(&.{});
    }

    fn closeRequest(self: *Exchange) void {
        // Otherwise it reads the rest of a reply that nobody wants.
        if (self.request.connection) |connection| connection.closing = true;
        self.request.deinit();
    }

    fn close(self: *Exchange) void {
        self.closeRequest();
        self.client.deinit();
    }
};

fn explain(arena: Allocator, base: []const u8, err: anyerror) []const u8 {
    return switch (err) {
        error.ConnectionRefused, error.ConnectionResetByPeer, error.HostUnreachable, error.NetworkUnreachable, error.UnknownHostName, error.NameServerFailure, error.ConnectionTimedOut, error.Timeout => std.fmt.allocPrint(arena, "Cannot reach Ollama at {s} ({t}). Is it running, and is the tunnel open?", .{ base, err }),
        error.HttpConnectionClosing, error.EndOfStream, error.ReadFailed, error.HttpChunkInvalid, error.HttpChunkTruncated => std.fmt.allocPrint(arena, "The connection to Ollama broke off ({t}).", .{err}),
        error.SyntaxError, error.UnexpectedToken, error.UnexpectedEndOfInput, error.MissingField => std.fmt.allocPrint(arena, "What answers at {s} does not seem to be Ollama.", .{base}),
        else => std.fmt.allocPrint(arena, "The request failed ({t}).", .{err}),
    } catch "Out of memory.";
}

/// The message in the body of a refused request.
fn refusal(arena: Allocator, exchange: *Exchange) []const u8 {
    const status = @intFromEnum(exchange.response.head.status);
    const body = exchange.response.reader(&exchange.transfer).allocRemaining(arena, .limited(64 * 1024)) catch "";
    const parsed = std.json.parseFromSliceLeaky(struct { @"error": []const u8 }, arena, body, .{ .ignore_unknown_fields = true }) catch
        return std.fmt.allocPrint(arena, "Ollama answered with status {d}.", .{status}) catch "Out of memory.";
    const text = clean.plain(arena, parsed.@"error") catch return "Out of memory.";
    return std.fmt.allocPrint(arena, "Ollama: {s}", .{text}) catch "Out of memory.";
}

/// A reply that is being written.
pub const Turn = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    base: []const u8,
    body: []u8,
    future: Io.Future(void) = undefined,
    done: std.atomic.Value(bool) = .init(false),

    /// Guards the two lists below, which `take` empties.
    mutex: Io.Mutex = .init,
    thinking: std.ArrayList(u8) = .empty,
    content: std.ArrayList(u8) = .empty,
    /// Roughly the tokens so far: a piece of the stream is usually one.
    pieces: std.atomic.Value(usize) = .init(0),

    // For when it is done.
    calls: std.ArrayList(tools.Call) = .empty,
    /// Why it failed, or null.
    failure: ?[]const u8 = null,
    /// It ended because there was no more room.
    cut_off: bool = false,
    prompt_tokens: usize = 0,
    reply_tokens: usize = 0,

    /// `body` is copied.
    pub fn start(gpa: Allocator, io: Io, base: []const u8, body: []const u8) !*Turn {
        const turn = try gpa.create(Turn);
        turn.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .base = base, .body = undefined };
        errdefer turn.free();
        turn.body = try turn.arena.allocator().dupe(u8, body);
        turn.future = try io.concurrent(work, .{turn});
        return turn;
    }

    pub fn isDone(turn: *const Turn) bool {
        return turn.done.load(.acquire);
    }

    /// Moves what has come in since the last call to the end of these lists.
    pub fn take(turn: *Turn, allocator: Allocator, thinking: *std.ArrayList(u8), content: *std.ArrayList(u8)) !void {
        turn.mutex.lockUncancelable(turn.io);
        defer turn.mutex.unlock(turn.io);
        try thinking.appendSlice(allocator, turn.thinking.items);
        turn.thinking.clearRetainingCapacity();
        try content.appendSlice(allocator, turn.content.items);
        turn.content.clearRetainingCapacity();
    }

    /// Stops the reply if it is still being written, and frees everything.
    pub fn destroy(turn: *Turn) void {
        turn.future.cancel(turn.io);
        turn.free();
    }

    fn free(turn: *Turn) void {
        turn.thinking.deinit(turn.gpa);
        turn.content.deinit(turn.gpa);
        turn.arena.deinit();
        turn.gpa.destroy(turn);
    }

    fn work(turn: *Turn) void {
        turn.receive() catch |err| {
            turn.failure = explain(turn.arena.allocator(), turn.base, err);
        };
        turn.done.store(true, .release);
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

    fn receive(turn: *Turn) !void {
        const arena = turn.arena.allocator();
        const exchange = try arena.create(Exchange);
        try exchange.open(turn.gpa, turn.io, try std.fmt.allocPrint(arena, "{s}/api/chat", .{turn.base}), turn.body);
        defer exchange.close();
        if (exchange.response.head.status != .ok) {
            turn.failure = refusal(arena, exchange);
            return;
        }

        const reader = exchange.response.reader(&exchange.transfer);
        var line: Io.Writer.Allocating = .init(turn.gpa);
        defer line.deinit();
        var scratch: std.heap.ArenaAllocator = .init(turn.gpa);
        defer scratch.deinit();
        while (true) {
            line.clearRetainingCapacity();
            _ = scratch.reset(.retain_capacity);
            _ = try reader.streamDelimiterLimit(&line.writer, '\n', .limited(max_line));
            const ended = if (reader.discardDelimiterInclusive('\n')) |_| false else |err| switch (err) {
                error.EndOfStream => true,
                else => |e| return e,
            };
            if (std.mem.trim(u8, line.written(), " \r").len > 0) {
                const chunk = try std.json.parseFromSliceLeaky(Chunk, scratch.allocator(), line.written(), .{ .ignore_unknown_fields = true });
                if (try turn.add(scratch.allocator(), chunk)) return;
            }
            if (ended) return error.EndOfStream;
        }
    }

    /// Returns whether that was the last one.
    fn add(turn: *Turn, scratch: Allocator, chunk: Chunk) !bool {
        const arena = turn.arena.allocator();
        if (chunk.@"error") |message| {
            turn.failure = try std.fmt.allocPrint(arena, "Ollama: {s}", .{try clean.plain(arena, message)});
            return true;
        }
        const thinking = try clean.withoutTabs(scratch, try clean.plain(scratch, chunk.message.thinking orelse ""));
        const content = try clean.plain(scratch, chunk.message.content orelse "");
        if (thinking.len + content.len > 0) {
            turn.mutex.lockUncancelable(turn.io);
            defer turn.mutex.unlock(turn.io);
            try turn.thinking.appendSlice(turn.gpa, thinking);
            try turn.content.appendSlice(turn.gpa, content);
            _ = turn.pieces.fetchAdd(1, .monotonic);
        }
        for (chunk.message.tool_calls orelse &.{}) |call| {
            const args = switch (call.function.arguments) {
                .object => try std.json.Stringify.valueAlloc(arena, call.function.arguments, .{}),
                // Some models give the object as text.
                .string => |text| try arena.dupe(u8, if (isObject(scratch, text)) text else "{}"),
                else => "{}",
            };
            try turn.calls.append(arena, .{ .name = try arena.dupe(u8, try clean.plain(scratch, call.function.name)), .args = args });
        }
        if (!chunk.done) return false;
        turn.prompt_tokens = chunk.prompt_eval_count;
        turn.reply_tokens = chunk.eval_count;
        turn.cut_off = std.mem.eql(u8, chunk.done_reason orelse "", "length");
        return true;
    }

    fn isObject(scratch: Allocator, text: []const u8) bool {
        const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, text, .{}) catch return false;
        return value == .object;
    }
};

/// Finds out which models there are, and what one of them can do.
pub const Lookup = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    base: []const u8,
    /// Empty for the first in the list.
    model: []const u8,
    future: Io.Future(void) = undefined,
    done: std.atomic.Value(bool) = .init(false),

    // For when it is done.
    models: []const []const u8 = &.{},
    thinks: bool = false,
    has_tools: bool = false,
    failure: ?[]const u8 = null,

    pub fn start(gpa: Allocator, io: Io, base: []const u8, model: []const u8) !*Lookup {
        const lookup = try gpa.create(Lookup);
        lookup.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .base = base, .model = "" };
        errdefer lookup.free();
        lookup.model = try lookup.arena.allocator().dupe(u8, model);
        lookup.future = try io.concurrent(work, .{lookup});
        return lookup;
    }

    pub fn isDone(lookup: *const Lookup) bool {
        return lookup.done.load(.acquire);
    }

    pub fn destroy(lookup: *Lookup) void {
        lookup.future.cancel(lookup.io);
        lookup.free();
    }

    fn free(lookup: *Lookup) void {
        lookup.arena.deinit();
        lookup.gpa.destroy(lookup);
    }

    fn work(lookup: *Lookup) void {
        lookup.find() catch |err| {
            lookup.failure = explain(lookup.arena.allocator(), lookup.base, err);
        };
        lookup.done.store(true, .release);
    }

    fn find(lookup: *Lookup) !void {
        const arena = lookup.arena.allocator();
        const Tags = struct { models: []const struct { name: []const u8 } };
        const tags = try lookup.ask(Tags, "/api/tags", null) orelse return;
        const names = try arena.alloc([]const u8, tags.models.len);
        for (names, tags.models) |*name, model| name.* = try clean.plain(arena, model.name);
        lookup.models = names;
        if (lookup.model.len == 0) {
            if (names.len == 0) {
                lookup.failure = "Ollama has no models yet. Get one with: ollama pull <model>";
                return;
            }
            lookup.model = names[0];
        }
        const Show = struct { capabilities: []const []const u8 = &.{} };
        const body = try std.json.Stringify.valueAlloc(arena, .{ .model = lookup.model }, .{});
        const show = try lookup.ask(Show, "/api/show", body) orelse return;
        for (show.capabilities) |capability| {
            if (std.mem.eql(u8, capability, "thinking")) lookup.thinks = true;
            if (std.mem.eql(u8, capability, "tools")) lookup.has_tools = true;
        }
    }

    /// Null if it was refused, with the reason in `failure`.
    fn ask(lookup: *Lookup, comptime T: type, path: []const u8, body: ?[]u8) !?T {
        const arena = lookup.arena.allocator();
        const exchange = try arena.create(Exchange);
        try exchange.open(lookup.gpa, lookup.io, try std.fmt.allocPrint(arena, "{s}{s}", .{ lookup.base, path }), body);
        defer exchange.close();
        if (exchange.response.head.status != .ok) {
            lookup.failure = refusal(arena, exchange);
            return null;
        }
        const bytes = try exchange.response.reader(&exchange.transfer).allocRemaining(arena, .limited(max_line));
        return try std.json.parseFromSliceLeaky(T, arena, bytes, .{ .ignore_unknown_fields = true });
    }
};

const testing = std.testing;

/// A server that gives prepared answers, one per connection.
pub const FakeServer = struct {
    server: Io.net.Server,
    future: Io.Future(void) = undefined,
    replies: []const Reply,
    arena: std.heap.ArenaAllocator,
    requests: std.ArrayList([]const u8) = .empty,
    base_buffer: [64]u8 = undefined,
    base: []const u8 = "",

    pub const Reply = struct {
        status: []const u8 = "200 OK",
        body: []const u8,
        /// Send the body and then keep the connection open.
        hang: bool = false,
    };

    pub fn start(self: *FakeServer, replies: []const Reply) !void {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        self.* = .{ .server = try address.listen(testing.io, .{}), .replies = replies, .arena = .init(testing.allocator) };
        self.base = try std.fmt.bufPrint(&self.base_buffer, "http://127.0.0.1:{d}", .{self.server.socket.address.getPort()});
        self.future = try testing.io.concurrent(serve, .{self});
    }

    pub fn stop(self: *FakeServer) void {
        self.future.cancel(testing.io);
        self.server.deinit(testing.io);
        self.arena.deinit();
    }

    fn serve(self: *FakeServer) void {
        for (self.replies) |reply| self.answer(reply) catch return;
    }

    fn answer(self: *FakeServer, reply: Reply) !void {
        const io = testing.io;
        const arena = self.arena.allocator();
        const stream = try self.server.accept(io);
        defer stream.close(io);
        var buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &buffer);
        var received: std.ArrayList(u8) = .empty;
        while (true) {
            if (std.mem.indexOf(u8, received.items, "\r\n\r\n")) |end| {
                const name = "content-length: ";
                const need = if (std.mem.indexOf(u8, received.items, name)) |at|
                    try std.fmt.parseInt(usize, received.items[at + name.len .. std.mem.indexOfPos(u8, received.items, at, "\r\n").?], 10)
                else
                    0;
                if (received.items.len >= end + 4 + need) break;
            }
            try received.append(arena, try reader.interface.takeByte());
        }
        try self.requests.append(arena, received.items);
        var writer = stream.writer(io, &.{});
        try writer.interface.print("HTTP/1.1 {s}\r\nconnection: close\r\n\r\n{s}", .{ reply.status, reply.body });
        try writer.interface.flush();
        if (reply.hang) try io.sleep(.fromSeconds(60), .awake);
    }
};

fn waitFor(job: anytype) !void {
    for (0..1000) |_| {
        if (job.isDone()) return;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestTimedOut;
}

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

test "a reply with thinking, text and a call" {
    var server: FakeServer = undefined;
    try server.start(&.{.{ .body =
        \\{"message":{"role":"assistant","content":"","thinking":"Hm"},"done":false}
        \\{"message":{"content":"Let me \u001b[31mlook."},"done":false}
        \\{"message":{"content":"","tool_calls":[{"function":{"name":"bash","arguments":{"command":"ls"}}},{"function":{"name":"x","arguments":"{\"a\":1}"}}]},"done":false}
        \\{"message":{"content":""},"done":true,"done_reason":"stop","prompt_eval_count":12,"eval_count":7}
        \\
    }});
    defer server.stop();
    const turn: *Turn = try .start(testing.allocator, testing.io, server.base, "{\"a\":1}");
    defer turn.destroy();
    try waitFor(turn);
    try testing.expectEqual(null, turn.failure);
    var thinking: std.ArrayList(u8) = .empty;
    defer thinking.deinit(testing.allocator);
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(testing.allocator);
    try turn.take(testing.allocator, &thinking, &content);
    try testing.expectEqualStrings("Hm", thinking.items);
    try testing.expectEqualStrings("Let me look.", content.items);
    try testing.expectEqual(2, turn.calls.items.len);
    try testing.expectEqualStrings("{\"command\":\"ls\"}", turn.calls.items[0].args);
    try testing.expectEqualStrings("{\"a\":1}", turn.calls.items[1].args);
    try testing.expectEqual(12, turn.prompt_tokens);
    try testing.expectEqual(7, turn.reply_tokens);
    try testing.expect(std.mem.startsWith(u8, server.requests.items[0], "POST /api/chat "));
    try testing.expect(std.mem.endsWith(u8, server.requests.items[0], "{\"a\":1}"));
}

test "failures say what is wrong" {
    var server: FakeServer = undefined;
    try server.start(&.{
        .{ .status = "404 Not Found", .body = "{\"error\":\"model 'x' not found\"}" },
        .{ .body = "{\"message\":{\"content\":\"a\"},\"done\":false}\n" },
        .{ .body = "<html>" },
        .{ .body = "{\"error\":\"out of memory\"}\n" },
    });
    defer server.stop();
    for ([_][]const u8{ "Ollama: model 'x' not found", "broke off", "does not seem to be Ollama", "Ollama: out of memory" }) |expected| {
        const turn: *Turn = try .start(testing.allocator, testing.io, server.base, "{}");
        defer turn.destroy();
        try waitFor(turn);
        errdefer std.debug.print("got: {?s}\n", .{turn.failure});
        try testing.expect(std.mem.indexOf(u8, turn.failure.?, expected) != null);
    }
}

test "a server that is not there" {
    var server: FakeServer = undefined;
    try server.start(&.{});
    var buffer: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&buffer, "{s}", .{server.base});
    server.stop();
    const lookup: *Lookup = try .start(testing.allocator, testing.io, base, "");
    defer lookup.destroy();
    try waitFor(lookup);
    try testing.expect(std.mem.startsWith(u8, lookup.failure.?, "Cannot reach Ollama"));
}

test "a reply can be stopped while it is written" {
    var server: FakeServer = undefined;
    try server.start(&.{.{ .body = "{\"message\":{\"content\":\"a\"},\"done\":false}\n", .hang = true }});
    defer server.stop();
    const turn: *Turn = try .start(testing.allocator, testing.io, server.base, "{}");
    for (0..1000) |_| {
        if (turn.pieces.load(.monotonic) > 0) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    // It arrives before the reply is complete.
    try testing.expectEqual(1, turn.pieces.load(.monotonic));
    try testing.expect(!turn.isDone());
    turn.destroy();
}

test "looking up models" {
    var server: FakeServer = undefined;
    try server.start(&.{
        .{ .body = "{\"models\":[{\"name\":\"a:1b\",\"size\":1},{\"name\":\"b\"}]}" },
        .{ .body = "{\"capabilities\":[\"completion\",\"tools\",\"thinking\"]}" },
    });
    defer server.stop();
    const lookup: *Lookup = try .start(testing.allocator, testing.io, server.base, "");
    defer lookup.destroy();
    try waitFor(lookup);
    try testing.expectEqual(null, lookup.failure);
    try testing.expectEqualStrings("a:1b", lookup.model);
    try testing.expectEqual(2, lookup.models.len);
    try testing.expect(lookup.thinks and lookup.has_tools);
    try testing.expect(std.mem.endsWith(u8, server.requests.items[1], "{\"model\":\"a:1b\"}"));
}
