//! Requests to whoever runs the model. They run on another thread and are
//! polled by the UI. What differs between the providers is in their files.

const std = @import("std");
const anthropic = @import("anthropic.zig");
const claude = @import("claude.zig");
const clean = @import("clean.zig");
const compatible = @import("compatible.zig");
const google = @import("google.zig");
const ollama = @import("ollama.zig");
const openai = @import("openai.zig");
const provider = @import("provider.zig");
const tools = @import("tools.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Server = provider.Server;
const Value = std.json.Value;

/// One line of a reply may hold a whole file, as the argument of a call.
const max_line = 16 * 1024 * 1024;

/// How often a request is repeated if there are too many or the provider is
/// overloaded.
const max_repeats = 4;
/// Nobody waits for longer than this without being asked.
const max_wait_s = 120;

const Exchange = struct {
    client: std.http.Client,
    request: std.http.Client.Request,
    response: std.http.Client.Response,
    transfer: [16 * 1024]u8 = undefined,

    /// Sends the request and receives the head of the response. `self` must
    /// not move afterwards.
    fn open(self: *Exchange, gpa: Allocator, io: Io, url: []const u8, headers: []const std.http.Header, body: ?[]u8) !void {
        self.client = .{ .allocator = gpa, .io = io };
        errdefer self.client.deinit();
        self.request = try self.client.request(if (body == null) .GET else .POST, try .parse(url), .{
            .keep_alive = false,
            // It would take the key along.
            .redirect_behavior = .unhandled,
            .extra_headers = headers,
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

fn explain(arena: Allocator, server: Server, err: anyerror) []const u8 {
    const name = server.kind.name();
    return switch (err) {
        error.ConnectionRefused, error.ConnectionResetByPeer, error.HostUnreachable, error.NetworkUnreachable, error.UnknownHostName, error.NameServerFailure, error.ConnectionTimedOut, error.Timeout => if (server.kind == .ollama)
            std.fmt.allocPrint(arena, "Cannot reach Ollama at {s} ({t}). Is it running, and is the tunnel open?", .{ server.base, err })
        else
            std.fmt.allocPrint(arena, "Cannot reach {s} at {s} ({t}). Is this computer online?", .{ name, server.base, err }),
        error.TlsInitializationFailed, error.CertificateBundleLoadFailure => std.fmt.allocPrint(arena, "Cannot make a secure connection to {s} ({t}).", .{ server.base, err }),
        error.HttpConnectionClosing, error.EndOfStream, error.ReadFailed, error.HttpChunkInvalid, error.HttpChunkTruncated => std.fmt.allocPrint(arena, "The connection to {s} broke off ({t}).", .{ name, err }),
        error.SyntaxError, error.UnexpectedToken, error.UnexpectedEndOfInput, error.MissingField => std.fmt.allocPrint(arena, "What answers at {s} does not seem to be {s}.", .{ server.base, name }),
        else => std.fmt.allocPrint(arena, "The request failed ({t}).", .{err}),
    } catch "Out of memory.";
}

const Refusal = struct {
    text: []const u8,
    /// The part of the request it is about, if the provider says so.
    param: []const u8 = "",
    /// Seconds after which to repeat it, if the provider says so.
    wait_s: ?u32 = null,
    /// It is about money, so it does not help to wait.
    final: bool = false,
};

/// Seconds such as "2" or "1.5", rounded up. Null for anything else, such as
/// a date.
fn parseSeconds(text: []const u8) ?u32 {
    const seconds = std.fmt.parseFloat(f64, std.mem.trim(u8, text, " ")) catch return null;
    // Also not true if it is no number.
    if (!(seconds >= 0 and seconds <= 1_000_000)) return null;
    return @intFromFloat(@ceil(seconds));
}

/// What Google has in place of a header.
fn retryDelay(reason: Value) ?u32 {
    if (reason != .object) return null;
    const details = reason.object.get("details") orelse return null;
    if (details != .array) return null;
    for (details.array.items) |detail| {
        const delay = string(detail, "retryDelay");
        if (std.mem.endsWith(u8, delay, "s")) return parseSeconds(delay[0 .. delay.len - 1]);
    }
    return null;
}

/// What the body of a refused request says.
fn refusal(arena: Allocator, server: Server, exchange: *Exchange) Refusal {
    const name = server.kind.name();
    const status = exchange.response.head.status;
    // The head is gone once the body is read.
    var wait_s: ?u32 = null;
    var headers = exchange.response.head.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "retry-after")) wait_s = parseSeconds(header.value);
    }
    const body = exchange.response.reader(&exchange.transfer).allocRemaining(arena, .limited(64 * 1024)) catch "";
    const parsed = std.json.parseFromSliceLeaky(Value, arena, body, .{}) catch .null;
    const reason: Value = if (parsed == .object) parsed.object.get("error") orelse .null else .null;
    var message = if (reason == .string) reason.string else string(reason, "message");
    // Not all of them put it into an error.
    for ([_][]const u8{ "message", "detail" }) |field| if (message.len == 0) {
        message = string(parsed, field);
    };
    const text = clean.plain(arena, message) catch "";
    const said = if (text.len > 0)
        std.fmt.allocPrint(arena, "{s}: {s}", .{ name, text }) catch "Out of memory."
    else
        std.fmt.allocPrint(arena, "{s} answered with status {d}.", .{ name, @intFromEnum(status) }) catch "Out of memory.";
    const about_key = server.kind.needsKey() and (status == .unauthorized or status == .forbidden or std.ascii.indexOfIgnoreCase(text, "incorrect api key") != null);
    return .{
        .text = if (about_key) std.fmt.allocPrint(arena, "{s}{s} The API key can be changed in /settings.", .{ said, if (std.mem.endsWith(u8, said, ".")) "" else "." }) catch said else said,
        .param = string(reason, "param"),
        .wait_s = wait_s orelse retryDelay(reason),
        .final = std.mem.eql(u8, string(reason, "code"), "insufficient_quota"),
    };
}

/// A text in an object, or empty if there is none.
pub fn string(value: Value, field: []const u8) []const u8 {
    if (value != .object) return "";
    const found = value.object.get(field) orelse return "";
    return if (found == .string) found.string else "";
}

/// Writes what is in a JSON array into the one that `js` is writing.
pub fn writeItems(js: *std.json.Stringify, arena: Allocator, array: []const u8) !void {
    for (try std.json.parseFromSliceLeaky([]const Value, arena, array, .{})) |item| try js.write(item);
}

/// The path of a model, whose name may be anything that the user typed.
pub fn modelPath(arena: Allocator, folder: []const u8, model: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}{f}", .{ folder, std.fmt.alt(std.Uri.Component{ .raw = model }, .formatEscaped) });
}

/// A reply that is being written.
pub const Turn = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    server: Server,
    body: []u8,
    future: Io.Future(void) = undefined,
    done: std.atomic.Value(bool) = .init(false),

    /// Guards the two lists below, which `take` empties.
    mutex: Io.Mutex = .init,
    thinking: std.ArrayList(u8) = .empty,
    content: std.ArrayList(u8) = .empty,
    /// Roughly the tokens so far: a piece of the stream is usually one.
    pieces: std.atomic.Value(usize) = .init(0),
    /// When the request is repeated, on the `awake` clock, or 0 if it does not
    /// wait for that.
    repeat_ms: std.atomic.Value(i64) = .init(0),

    /// Parts of the reply that are not complete yet, for its `raw` form.
    blocks: std.ArrayList(Block) = .empty,
    compatible: compatible.State = .{},

    // For when it is done.
    calls: std.ArrayList(tools.Call) = .empty,
    /// The reply as the provider wants it back, or empty.
    raw: []const u8 = "",
    /// What `raw` depends on.
    origin: []const u8 = "",
    /// Why it failed, or null.
    failure: ?[]const u8 = null,
    /// The provider did not take the request as it is.
    refused: bool = false,
    /// It ended because there was no more room, or because it got too long.
    cut_off: enum { none, context, length } = .none,
    prompt_tokens: usize = 0,
    reply_tokens: usize = 0,

    pub const Block = struct {
        /// As it was announced.
        start: Value,
        index: usize = 0,
        /// What came after that: text, thoughts or arguments.
        text: std.ArrayList(u8) = .empty,
        signature: std.ArrayList(u8) = .empty,
    };

    /// The arguments are copied.
    pub fn start(gpa: Allocator, io: Io, server: Server, body: []const u8, origin: []const u8) !*Turn {
        const turn = try gpa.create(Turn);
        turn.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .server = undefined, .body = undefined };
        errdefer turn.free();
        const arena = turn.arena.allocator();
        turn.server = try server.dupe(arena);
        turn.body = try arena.dupe(u8, body);
        turn.origin = try arena.dupe(u8, origin);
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
            turn.failure = explain(turn.arena.allocator(), turn.server, err);
        };
        turn.done.store(true, .release);
    }

    fn receive(turn: *Turn) !void {
        const arena = turn.arena.allocator();
        const exchange = try arena.create(Exchange);
        const url = try std.fmt.allocPrint(arena, "{s}{s}", .{ turn.server.base, turn.server.chatPath() });
        const headers = try turn.server.headers(arena);
        var body = turn.body;
        var repeats: u5 = 0;
        while (true) {
            // Sending may change it.
            try exchange.open(turn.gpa, turn.io, url, headers, try arena.dupe(u8, body));
            const status = exchange.response.head.status;
            if (status == .ok) break;
            const refused = refusal(arena, turn.server, exchange);
            exchange.close();
            turn.failure = refused.text;
            if (turn.server.kind == .openai) if (try openai.withoutSummary(arena, body, refused.param)) |other| {
                body = other;
                continue;
            };
            turn.refused = isRefusal(status);
            if (!isPassing(status) or refused.final or repeats == max_repeats) return;
            const seconds = refused.wait_s orelse @as(u32, 2) << repeats;
            if (seconds > max_wait_s) return;
            repeats += 1;
            turn.repeat_ms.store(Io.Clock.awake.now(turn.io).toMilliseconds() + @as(i64, seconds) * 1000, .monotonic);
            defer turn.repeat_ms.store(0, .monotonic);
            try turn.io.sleep(.fromSeconds(seconds), .awake);
        }
        turn.failure = null;
        turn.refused = false;
        defer exchange.close();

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
            if (try turn.read(scratch.allocator(), std.mem.trim(u8, line.written(), " \r"))) return;
            if (!ended) continue;
            if (turn.server.kind.isCompatible() and try compatible.end(turn, scratch.allocator())) return;
            return error.EndOfStream;
        }
    }

    /// Whether the same request may work a little later.
    fn isPassing(status: std.http.Status) bool {
        return switch (@intFromEnum(status)) {
            // The last one is how Anthropic says that it is overloaded.
            429, 502, 503, 504, 529 => true,
            else => false,
        };
    }

    /// Whether it is about what was sent, and not about the key or the server.
    fn isRefusal(status: std.http.Status) bool {
        return switch (@intFromEnum(status)) {
            400, 404, 413, 415, 422 => true,
            else => false,
        };
    }

    /// Returns whether that was the last line of the reply.
    fn read(turn: *Turn, scratch: Allocator, line: []const u8) !bool {
        if (turn.server.kind == .ollama) return line.len > 0 and try ollama.read(turn, scratch, line);
        // The others send events. Their names are in the data too.
        const field = "data:";
        if (!std.mem.startsWith(u8, line, field)) {
            for ([_][]const u8{ "event:", "id:", "retry:", ":" }) |other| if (std.mem.startsWith(u8, line, other)) return false;
            return if (line.len == 0) false else error.UnexpectedToken;
        }
        const data = std.mem.trimStart(u8, line[field.len..], " ");
        if (data.len == 0) return false;
        if (turn.server.kind.isCompatible()) return compatible.read(turn, scratch, data);
        if (std.mem.eql(u8, data, "[DONE]")) return false;
        return switch (turn.server.kind) {
            .anthropic => anthropic.read(turn, scratch, data),
            .openai => openai.read(turn, scratch, data),
            .google => google.read(turn, scratch, data),
            else => unreachable,
        };
    }

    // --- For the providers ---

    /// Ends the reply with a reason from the provider. Returns true.
    pub fn fail(turn: *Turn, message: []const u8) !bool {
        const arena = turn.arena.allocator();
        const text = if (message.len > 0) try clean.plain(arena, message) else "The reply failed.";
        turn.failure = try std.fmt.allocPrint(arena, "{s}: {s}", .{ turn.server.kind.name(), text });
        return true;
    }

    /// Adds what the model thought and said.
    pub fn add(turn: *Turn, scratch: Allocator, thought: []const u8, said: []const u8) !void {
        const thinking = try clean.withoutTabs(scratch, try clean.plain(scratch, thought));
        const content = try clean.plain(scratch, said);
        if (thinking.len + content.len == 0) return;
        turn.mutex.lockUncancelable(turn.io);
        defer turn.mutex.unlock(turn.io);
        try turn.thinking.appendSlice(turn.gpa, thinking);
        try turn.content.appendSlice(turn.gpa, content);
        _ = turn.pieces.fetchAdd(1, .monotonic);
    }

    /// Adds a call, and returns it as it was added. Null if its arguments
    /// are no object. It then has none, or is left out if it was cut off.
    pub fn addCall(turn: *Turn, scratch: Allocator, call: tools.Call) !?tools.Call {
        const arena = turn.arena.allocator();
        const valid = isObject(scratch, call.args);
        if (!valid and turn.cut_off != .none) return null;
        const added: tools.Call = .{
            .name = try arena.dupe(u8, try clean.plain(scratch, call.name)),
            .args = if (valid) try arena.dupe(u8, call.args) else "{}",
            .id = try arena.dupe(u8, call.id),
        };
        try turn.calls.append(arena, added);
        return if (valid) added else null;
    }

    /// Keeps a copy of `value` as the start of the next part.
    pub fn startBlock(turn: *Turn, value: Value) !void {
        const arena = turn.arena.allocator();
        const text = try std.json.Stringify.valueAlloc(arena, value, .{});
        try turn.blocks.append(arena, .{ .start = try std.json.parseFromSliceLeaky(Value, arena, text, .{}) });
    }

    pub fn lastBlock(turn: *Turn) ?*Block {
        return if (turn.blocks.items.len == 0) null else &turn.blocks.items[turn.blocks.items.len - 1];
    }

    /// The parts as they were announced.
    pub fn blocksAsJson(turn: *Turn) ![]const u8 {
        const arena = turn.arena.allocator();
        const values = try arena.alloc(Value, turn.blocks.items.len);
        for (values, turn.blocks.items) |*value, block| value.* = block.start;
        return std.json.Stringify.valueAlloc(arena, values, .{});
    }

    fn isObject(scratch: Allocator, text: []const u8) bool {
        const value = std.json.parseFromSliceLeaky(Value, scratch, text, .{}) catch return false;
        return value == .object;
    }
};

/// What a model can do.
pub const Traits = struct {
    thinks: bool = false,
    /// It cannot be told not to.
    always_thinks: bool = false,
    /// Whether it does is not known, and not asked for.
    thinks_by_itself: bool = false,
    has_tools: bool = false,
    /// It is known that it takes no images.
    blind: bool = false,
    /// The most tokens it takes, or 0 if that is not known.
    context: usize = 0,
    /// The provider does not say, so `context` is only what is usual.
    context_guessed: bool = false,
    /// The most tokens in a reply, or 0 if that is not known.
    max_output: usize = 0,
};

/// Finds out which models there are, and what one of them can do.
pub const Lookup = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    server: Server,
    /// Empty for the first in the list.
    model: []const u8,
    future: Io.Future(void) = undefined,
    done: std.atomic.Value(bool) = .init(false),

    // For when it is done.
    models: []const []const u8 = &.{},
    traits: Traits = .{},
    failure: ?[]const u8 = null,

    pub fn start(gpa: Allocator, io: Io, server: Server, model: []const u8) !*Lookup {
        const lookup = try gpa.create(Lookup);
        lookup.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .server = undefined, .model = "" };
        errdefer lookup.free();
        lookup.server = try server.dupe(lookup.arena.allocator());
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
        (switch (lookup.server.kind) {
            .ollama => ollama.find(lookup),
            .anthropic => anthropic.find(lookup),
            .openai => openai.find(lookup),
            .google => google.find(lookup),
            .claude_code => claude.find(lookup),
            else => compatible.find(lookup),
        }) catch |err| {
            lookup.failure = explain(lookup.arena.allocator(), lookup.server, err);
        };
        lookup.done.store(true, .release);
    }

    /// Takes the first model if none was asked for. Returns whether there is
    /// one, and otherwise fails with `none`.
    pub fn choose(lookup: *Lookup, none: []const u8) bool {
        if (lookup.model.len > 0) return true;
        if (lookup.models.len == 0) {
            lookup.failure = none;
            return false;
        }
        lookup.model = lookup.models[0];
        return true;
    }

    /// Null if it was refused, with the reason in `failure`.
    pub fn ask(lookup: *Lookup, comptime T: type, path: []const u8, body: ?[]u8) !?T {
        const arena = lookup.arena.allocator();
        const exchange = try arena.create(Exchange);
        try exchange.open(lookup.gpa, lookup.io, try std.fmt.allocPrint(arena, "{s}{s}", .{ lookup.server.base, path }), try lookup.server.headers(arena), body);
        defer exchange.close();
        if (exchange.response.head.status != .ok) {
            lookup.failure = refusal(arena, lookup.server, exchange).text;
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
        if (reply.hang) _ = reader.interface.takeByte() catch {};
    }
};

fn waitFor(job: anytype) !void {
    for (0..1000) |_| {
        if (job.isDone()) return;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestTimedOut;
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
    const turn: *Turn = try .start(testing.allocator, testing.io, .{ .base = server.base }, "{\"a\":1}", "");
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
        const turn: *Turn = try .start(testing.allocator, testing.io, .{ .base = server.base }, "{}", "");
        defer turn.destroy();
        try waitFor(turn);
        errdefer std.debug.print("got: {?s}\n", .{turn.failure});
        try testing.expect(std.mem.indexOf(u8, turn.failure.?, expected) != null);
    }
}

test "a request is repeated when the provider is busy" {
    const busy = "429 Too Many Requests\r\nRetry-After: 0";
    const done: FakeServer.Reply = .{ .body = "{\"message\":{\"content\":\"a\"},\"done\":true}\n" };
    const google_busy: FakeServer.Reply = .{ .status = "503 Service Unavailable", .body = "{\"error\":{\"message\":\"Later.\",\"details\":[{\"x\":1},{\"retryDelay\":\"0s\"}]}}" };
    const refused: FakeServer.Reply = .{ .status = busy, .body = "{\"error\":\"Slow down.\"}" };
    for ([_]struct { replies: []const FakeServer.Reply, failure: ?[]const u8 = null, requests: usize }{
        .{ .replies = &.{ refused, google_busy, done }, .requests = 3 },
        .{ .replies = &([_]FakeServer.Reply{refused} ** 6), .failure = "Ollama: Slow down.", .requests = 5 },
        // These do not get better by waiting, or not soon.
        .{ .replies = &.{.{ .status = busy, .body = "{\"error\":{\"message\":\"No money.\",\"code\":\"insufficient_quota\"}}" }}, .failure = "Ollama: No money.", .requests = 1 },
        .{ .replies = &.{.{ .status = "429 Too Many Requests\r\nretry-after: 3600", .body = "{\"error\":\"Tomorrow.\"}" }}, .failure = "Ollama: Tomorrow.", .requests = 1 },
        .{ .replies = &.{.{ .status = "400 Bad Request\r\nretry-after: 0", .body = "{\"error\":\"Wrong.\"}" }}, .failure = "Ollama: Wrong.", .requests = 1 },
    }) |case| {
        var server: FakeServer = undefined;
        try server.start(case.replies);
        defer server.stop();
        const turn: *Turn = try .start(testing.allocator, testing.io, .{ .base = server.base }, "{\"a\":1}", "");
        defer turn.destroy();
        try waitFor(turn);
        if (case.failure) |failure| try testing.expectEqualStrings(failure, turn.failure.?) else try testing.expectEqual(null, turn.failure);
        try testing.expectEqual(case.requests, server.requests.items.len);
        for (server.requests.items) |request| try testing.expect(std.mem.endsWith(u8, request, "{\"a\":1}"));
    }
}

test "seconds to wait" {
    for ([_]struct { []const u8, ?u32 }{
        .{ "2", 2 }, .{ " 1.2 ", 2 }, .{ "0", 0 }, .{ "-1", null }, .{ "nan", null }, .{ "inf", null }, .{ "", null }, .{ "Wed, 21 Oct 2026 07:28:00 GMT", null },
    }) |case| try testing.expectEqual(case[1], parseSeconds(case[0]));
}

test "a server that is not there" {
    var server: FakeServer = undefined;
    try server.start(&.{});
    var buffer: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&buffer, "{s}", .{server.base});
    server.stop();
    const lookup: *Lookup = try .start(testing.allocator, testing.io, .{ .base = base }, "");
    defer lookup.destroy();
    try waitFor(lookup);
    try testing.expect(std.mem.startsWith(u8, lookup.failure.?, "Cannot reach Ollama"));
}

test "a reply can be stopped while it is written" {
    var server: FakeServer = undefined;
    try server.start(&.{.{ .body = "{\"message\":{\"content\":\"a\"},\"done\":false}\n", .hang = true }});
    defer server.stop();
    const turn: *Turn = try .start(testing.allocator, testing.io, .{ .base = server.base }, "{}", "");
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
    const lookup: *Lookup = try .start(testing.allocator, testing.io, .{ .base = server.base }, "");
    defer lookup.destroy();
    try waitFor(lookup);
    try testing.expectEqual(null, lookup.failure);
    try testing.expectEqualStrings("a:1b", lookup.model);
    try testing.expectEqual(2, lookup.models.len);
    try testing.expect(lookup.traits.thinks and lookup.traits.has_tools);
    try testing.expect(std.mem.endsWith(u8, server.requests.items[1], "{\"model\":\"a:1b\"}"));
}
