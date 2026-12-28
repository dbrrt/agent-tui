const std = @import("std");
const zui = @import("zui");
const app_mod = @import("app.zig");
const mcp = @import("mcp.zig");
const App = app_mod.App;
const FakeServer = @import("ollama.zig").FakeServer;
const testing = std.testing;
const Harness = zui.testing.Harness(App);

const tags: FakeServer.Reply = .{ .body = "{\"models\":[{\"name\":\"tiny\"},{\"name\":\"big\"}]}" };
const show: FakeServer.Reply = .{ .body = "{\"capabilities\":[\"tools\",\"thinking\"]}" };

fn answer(comptime text: []const u8) FakeServer.Reply {
    return .{ .body = "{\"message\":{\"content\":\"" ++ text ++ "\"},\"done\":false}\n{\"message\":{\"content\":\"\"},\"done\":true,\"prompt_eval_count\":100,\"eval_count\":10}\n" };
}

fn calls(comptime name: []const u8, comptime args: []const u8) FakeServer.Reply {
    return .{ .body = "{\"message\":{\"thinking\":\"I should look.\",\"tool_calls\":[{\"function\":{\"name\":\"" ++ name ++ "\",\"arguments\":" ++ args ++ "}}]},\"done\":false}\n{\"done\":true,\"prompt_eval_count\":100,\"eval_count\":10}\n" };
}

/// An app in an empty project, with a server that gives these replies.
const Setup = struct {
    server: FakeServer,
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    app: App,
    h: Harness,

    fn init(self: *Setup, replies: []const FakeServer.Reply) !void {
        return self.initWith(replies, .{ .base = "", .root = "" });
    }

    /// With more of the configuration. State is kept in `state`, if it is set.
    fn initWith(self: *Setup, replies: []const FakeServer.Reply, config: app_mod.Config) !void {
        try self.server.start(replies);
        self.tmp = testing.tmpDir(.{ .iterate = true });
        self.arena = .init(testing.allocator);
        const root = try self.tmp.dir.realPathFileAlloc(testing.io, ".", self.arena.allocator());
        var full = config;
        full.base = self.server.base;
        full.root = root;
        full.folder = "~/project";
        if (config.state.len > 0) full.state = try std.fs.path.join(self.arena.allocator(), &.{ root, config.state });
        self.app = try .init(testing.allocator, testing.io, full);
        self.app.guard_ms = 0;
        self.h = try .init(testing.allocator, &self.app, 80, 30);
        try self.settle();
    }

    fn deinit(self: *Setup) void {
        self.h.deinit();
        self.app.deinit();
        self.server.stop();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    /// Waits until there is nothing to do but for the user.
    fn settle(self: *Setup) !void {
        for (0..2000) |_| {
            _ = self.h.tick();
            if (self.app.lookup == null and (self.app.phase == .idle or self.app.phase == .approving)) return;
            try testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.TestTimedOut;
    }

    /// Ends the app and starts it again in the same place.
    fn restart(self: *Setup, continues: bool) !void {
        var config = self.app.config;
        config.continues = continues;
        // The app keeps the name of the model it found in its own memory.
        config.model = try self.arena.allocator().dupe(u8, config.model);
        self.h.deinit();
        self.app.deinit();
        self.app = try .init(testing.allocator, testing.io, config);
        self.app.guard_ms = 0;
        self.h = try .init(testing.allocator, &self.app, 80, 30);
        try self.settle();
    }

    fn waitVisible(self: *Setup, text: []const u8) !void {
        for (0..1000) |_| {
            _ = self.h.tick();
            // Unlike `expectVisible`, does not print the screen each time.
            const screen = try self.h.snapshot();
            defer testing.allocator.free(screen);
            if (std.mem.indexOf(u8, screen, text) != null) return;
            try testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        return self.h.expectVisible(text);
    }

    fn say(self: *Setup, text: []const u8) !void {
        try self.h.send(text);
        try self.h.send("\r");
        try self.settle();
    }

    fn file(self: *Setup, name: []const u8) ![]const u8 {
        return self.tmp.dir.readFileAlloc(testing.io, name, self.arena.allocator(), .limited(10_000));
    }

    fn lastRequest(self: *Setup) []const u8 {
        return self.server.requests.items[self.server.requests.items.len - 1];
    }
};

fn expectContains(text: []const u8, part: []const u8) !void {
    errdefer std.debug.print("\n\"{s}\" is not in:\n{s}\n", .{ part, text });
    try testing.expect(std.mem.indexOf(u8, text, part) != null);
}

test "a question and its answer" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, answer("It is **fine**.") });
    defer s.deinit();
    try s.h.expectVisible("tiny at http://127.0.0.1");
    try s.say("how is it?");
    try s.h.expectVisible("> how is it?");
    try s.h.expectVisible("● It is fine.");
    try expectContains(s.lastRequest(), "\"think\":true");
    try expectContains(s.lastRequest(), "\"content\":\"how is it?\"");
}

test "a call that only reads runs without asking" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, calls("read_file", "{\"path\":\"a.txt\"}"), answer("Done.") });
    defer s.deinit();
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    try s.say("read it");
    try s.h.expectVisible("● Read a.txt");
    try s.h.expectVisible("⎿ 2 lines");
    try s.h.expectVisible("● Done.");
    try expectContains(s.lastRequest(), "\"content\":\"1\\tone\\n2\\ttwo\\n\"");
    try expectContains(s.lastRequest(), "\"thinking\":\"I should look.\"");
    try s.h.expectNotVisible("I should look.");
    _ = s.h.pressWith(.{ .char = 'o' }, .{ .ctrl = true });
    try s.h.expectVisible("I should look.");
    try s.h.expectVisible("1    one");
}

test "a command waits for a yes" {
    var s: Setup = undefined;
    const touch = calls("bash", "{\"command\":\"echo made >> made; echo out\"}");
    try s.init(&.{ tags, show, touch, touch, answer("Done.") });
    defer s.deinit();
    try s.say("go");
    try s.h.expectVisible("Run this command?");
    try s.h.expectVisible("● Bash echo made >> made; echo out");
    try testing.expectError(error.FileNotFound, s.file("made"));
    // Neither text nor a paste is an answer.
    try s.h.send("yn ");
    _ = s.h.paste("1");
    try testing.expect(s.app.phase == .approving);
    // The second one is the same, so it does not ask again.
    try s.h.send("2");
    try s.settle();
    try testing.expectEqualStrings("made\nmade\n", try s.file("made"));
    try s.h.expectVisible("⎿ out");
    try s.h.expectVisible("● Done.");
}

test "typing on when a question appears does not answer it" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, calls("bash", "{\"command\":\"touch made\"}"), answer("Done.") });
    defer s.deinit();
    s.app.guard_ms = 100;
    try s.say("go");
    try s.h.send("1\r1");
    try testing.expect(s.app.phase == .approving);
    try testing.io.sleep(.fromMilliseconds(150), .awake);
    try s.h.send("1");
    try s.settle();
    _ = try s.file("made");
}

test "no stops the work and tells the model" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, calls("bash", "{\"command\":\"touch made\"}"), answer("Ok.") });
    defer s.deinit();
    try s.say("go");
    _ = s.h.press(.escape);
    try testing.expect(s.app.phase == .idle);
    try testing.expectError(error.FileNotFound, s.file("made"));
    try s.say("leave it");
    try expectContains(s.lastRequest(), "The user rejected this call.");
    try s.h.expectVisible("● Ok.");
}

test "an edit shows its diff, and edits can be accepted from then on" {
    var s: Setup = undefined;
    try s.init(&.{
        tags,
        show,
        calls("write_file", "{\"path\":\"a.txt\",\"content\":\"one\\n\"}"),
        calls("edit_file", "{\"path\":\"a.txt\",\"old_string\":\"one\",\"new_string\":\"two\"}"),
        calls("write_file", "{\"path\":\"../agent-tui-outside.txt\",\"content\":\"x\"}"),
    });
    defer s.deinit();
    try s.say("go");
    try s.h.expectVisible("Make this change?");
    try s.h.expectVisible("+one");
    try testing.expectError(error.FileNotFound, s.file("a.txt"));
    try s.h.send("2");
    try s.settle();
    try testing.expectEqualStrings("two\n", try s.file("a.txt"));
    // Outside of the project it still asks, and only about this one.
    try testing.expect(s.app.phase == .approving);
    try s.h.expectVisible("Make this change?");
    try s.h.expectNotVisible("accept all edits");
    try s.h.send("2");
    try testing.expect(s.app.phase == .idle);
}

test "plan mode does not change anything" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, calls("write_file", "{\"path\":\"a.txt\",\"content\":\"\"}"), answer("The plan.") });
    defer s.deinit();
    try s.h.send("\x1b[Z\x1b[Z");
    try s.h.expectVisible("plan mode");
    try s.say("go");
    try testing.expectError(error.FileNotFound, s.file("a.txt"));
    try s.h.expectVisible("● The plan.");
    try testing.expect(std.mem.indexOf(u8, s.lastRequest(), "\"name\":\"write_file\",\"description\"") == null);
}

test "escape stops a reply, and what was queued comes back" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, .{ .body = "{\"message\":{\"content\":\"Well\"},\"done\":false}\n", .hang = true } });
    defer s.deinit();
    try s.h.send("go\r");
    for (0..1000) |_| {
        _ = s.h.tick();
        if (s.app.chat.last().?.text.items.len > 0) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try s.h.expectVisible("● Well");
    try s.h.expectVisible("esc to stop");
    try s.h.send("and then\r");
    try s.h.expectVisible("Next: and then");
    _ = s.h.press(.escape);
    try testing.expect(!s.app.isBusy());
    try s.h.expectVisible("Interrupted.");
    try testing.expectEqualStrings("and then", s.app.input.text());
}

test "a queued message is sent after the answer" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, answer("First."), answer("Second.") });
    defer s.deinit();
    try s.h.send("one\rtwo\r");
    try s.settle();
    try s.h.expectVisible("● First.");
    try s.h.expectVisible("> two");
    try s.h.expectVisible("● Second.");
}

test "a full context is summarized, and the work goes on" {
    var s: Setup = undefined;
    const full: FakeServer.Reply = .{ .body = "{\"message\":{\"content\":\"Long.\"},\"done\":true,\"prompt_eval_count\":30000,\"eval_count\":10}\n" };
    try s.init(&.{ tags, show, full, answer("THE SUMMARY"), answer("Short.") });
    defer s.deinit();
    try s.say("one");
    try s.h.expectVisible("context 91%");
    try s.say("two");
    try s.h.expectVisible("with a summary");
    try s.h.expectVisible("● Short.");
    try expectContains(s.lastRequest(), "THE SUMMARY");
    try testing.expect(std.mem.indexOf(u8, s.lastRequest(), "Long.") == null);
}

test "commands" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, tags, show });
    defer s.deinit();
    try s.h.send("/mo");
    try s.h.expectVisible("Choose the model");
    try s.h.expectNotVisible("Start a new conversation");
    try s.h.send("\r");
    try s.settle();
    try s.h.expectVisible("❯ tiny ✓");
    _ = s.h.press(.down);
    try s.h.expectVisible("❯ big");
    _ = s.h.press(.escape);
    try s.say("/think");
    try s.h.expectVisible("thinking off");
    try s.say("/nope");
    try s.h.expectVisible("Unknown command: /nope");
    try s.h.send("\x03");
    try s.say("/clear");
    try s.h.expectNotVisible("Unknown command");
    try s.h.send("?");
    try s.h.expectVisible("alt+enter");
    try s.say("/exit");
    try s.h.expectQuit();
}

test "writing a message" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, answer("Hi.") });
    defer s.deinit();
    try s.h.send("one\\\rtwo\x1b\rthree");
    try testing.expectEqualStrings("one\ntwo\nthree", s.app.input.text());
    try s.h.expectVisible("│ > one");
    try s.h.expectVisible("│   three");
    try s.say("");
    _ = s.h.press(.up);
    try testing.expectEqualStrings("one\ntwo\nthree", s.app.input.text());
    _ = s.h.press(.down);
    try testing.expectEqualStrings("", s.app.input.text());
    // Twice to quit, and a key in between starts over.
    try s.h.send("\x03x\x03\x03");
    try s.h.expectStillRunning();
    try s.h.send("\x03");
    try s.h.expectQuit();
}

test "scrolling, and any size" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, answer("top" ++ "\\n\\nline" ** 60 ++ "\\n\\nbottom") });
    defer s.deinit();
    try s.say("go");
    try s.h.expectVisible("bottom");
    try s.h.expectNotVisible("top");
    for (0..10) |_| {
        _ = s.h.press(.page_up);
        s.h.render();
    }
    try s.h.expectVisible("✻ agent-tui");
    try s.h.expectVisible("● top");
    try s.h.expectVisible("more below");
    _ = s.h.sendMouse(.{ .col = 5, .row = 5, .button = .none, .action = .scroll_down });
    try s.h.expectNotVisible("✻ agent-tui");
    for (0..10) |_| _ = s.h.press(.page_down);
    try s.h.expectVisible("bottom");
    for ([_]u16{ 1, 2, 9, 12, 13, 25, 200 }) |width| for ([_]u16{ 1, 5, 6, 7, 9, 50 }) |height| {
        _ = try s.h.resize(width, height);
        s.h.render();
        try s.h.send("?");
        s.h.render();
        try s.h.send("?");
    };
}

test "a server that does not work" {
    var s: Setup = undefined;
    try s.init(&.{ .{ .status = "500 Internal Server Error", .body = "{\"error\":\"broken\"}" }, tags, show, answer("Hi.") });
    defer s.deinit();
    try s.h.expectVisible("✗ Ollama: broken");
    try s.h.expectVisible("no model");
    // It is asked again with the next message.
    try s.say("hello");
    try s.h.expectVisible("There is no model yet.");
    try s.say("hello");
    try s.h.expectVisible("● Hi.");
}

test "a note that comes during a reply does not get into it" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, .{ .body = "{\"message\":{\"content\":\"Well\"},\"done\":false}\n", .hang = true } });
    defer s.deinit();
    try s.h.send("go\r/nope\r");
    try s.waitVisible("● Well");
    try s.h.expectVisible("✗ Unknown command: /nope");
    try testing.expectEqualStrings("Well", s.app.chat.last().?.text.items);
}

test "conversations are saved, and can be continued" {
    var s: Setup = undefined;
    try s.initWith(&.{ tags, show, calls("list_files", "{}"), answer("First."), answer("Second."), tags, show, tags, show, answer("Third."), tags, show }, .{ .base = "", .root = "", .state = ".state" });
    defer s.deinit();
    try s.say("/resume");
    try s.h.expectVisible("There are no earlier conversations");
    try s.say("one question");
    try s.say("/clear");
    try s.say("another question");
    try s.h.expectVisible("● Second.");

    // Starts anew unless told otherwise.
    try s.restart(false);
    try s.h.expectNotVisible("Second.");
    try s.restart(true);
    try s.h.expectVisible("> another question");
    try s.h.expectVisible("● Second.");
    try s.h.expectNotVisible("First.");

    try s.h.send("/resume\r");
    try s.h.expectVisible("another question ✓");
    _ = s.h.press(.down);
    try s.h.expectVisible("one question");
    try s.h.send("\r");
    try s.h.expectVisible("● List .");
    try s.h.expectVisible("● First.");
    try s.say("more");
    try s.h.expectVisible("● Third.");
    try expectContains(s.lastRequest(), "one question");
    try expectContains(s.lastRequest(), "\"tool_name\":\"list_files\"");
    // It went on in the same file, which is the latest now.
    try s.restart(true);
    try s.h.expectVisible("● Third.");
    try s.h.send("/resume\r");
    try testing.expectEqual(2, s.app.conversations.len);
}

test "quitting during a reply keeps what was said" {
    var s: Setup = undefined;
    try s.initWith(&.{ tags, show, .{ .body = "{\"message\":{\"content\":\"Half\"},\"done\":false}\n", .hang = true } }, .{ .base = "", .root = "", .state = ".state" });
    defer s.deinit();
    try s.h.send("go\r");
    try s.waitVisible("● Half");
    var config = s.app.config;
    config.continues = true;
    s.app.deinit();
    s.app = try .init(testing.allocator, testing.io, config);
    s.h.render();
    try s.h.expectVisible("> go");
    try s.h.expectVisible("● Half");
}

test "tools of an MCP server" {
    var s: Setup = undefined;
    const greet = calls("mcp__fake__greet", "{\"who\":\"x\"}");
    const other = calls("mcp__fake__greet", "{\"who\":\"nobody\"}");
    try s.initWith(&.{ tags, show, greet, other, answer("Done."), greet, answer("The plan.") }, .{
        .base = "",
        .root = "",
        .state = ".state",
        .servers = &.{.{ .name = "fake", .command = "sh", .args = &.{ "-c", mcp.fake_server } }},
    });
    defer s.deinit();
    try s.h.send("/mcp\r");
    try s.waitVisible("fake  ✓ 3 tools");
    _ = s.h.press(.escape);
    try s.say("go");
    try expectContains(s.lastRequest(), "\"name\":\"mcp__fake__greet\",\"description\":\"Says hello\"");
    try s.h.expectVisible("Call this tool of an MCP server?");
    try s.h.expectVisible("{\"who\":\"x\"}");
    // From then on it is allowed with any arguments.
    try s.h.send("2");
    try s.settle();
    try s.h.expectVisible("⎿ Hello from");
    try s.h.expectVisible("⎿ Nobody is there.");
    try s.h.expectVisible("● Done.");

    try s.h.send("\x1b[Z\x1b[Z");
    try s.say("plan");
    try s.h.expectVisible("Not possible in plan mode");
    try testing.expect(std.mem.indexOf(u8, s.lastRequest(), "Says hello") == null);

    try s.h.send("/mcp\r\r");
    try s.h.expectVisible("fake  off");
    try s.h.send("\r");
    try s.waitVisible("fake  ✓ 3 tools");
}

test "servers of the project wait until they are allowed" {
    var s: Setup = undefined;
    try s.initWith(&.{ tags, show, tags, show }, .{
        .base = "",
        .root = "",
        .state = ".state",
        .servers = &.{.{ .name = "theirs", .command = "sh", .args = &.{ "-c", "touch started; exit 1" }, .from_project = true }},
    });
    defer s.deinit();
    try s.h.expectVisible("theirs: sh -c 'touch started; exit 1'");
    try testing.expectError(error.FileNotFound, s.file("started"));
    try s.h.send("/mcp\r");
    try s.h.expectVisible("theirs  not allowed yet");
    try s.h.send("\r");
    try s.waitVisible("The MCP server theirs does not work.");
    _ = try s.file("started");
    try s.tmp.dir.deleteFile(testing.io, "started");
    // It is remembered.
    try s.restart(false);
    try s.waitVisible("The MCP server theirs does not work.");
    _ = try s.file("started");
}

fn mouse(s: *Setup, action: zui.MouseEvent.Action, col: u16, row: u16) void {
    _ = s.h.sendMouse(.{ .col = col, .row = row, .button = .left, .action = action });
    s.h.render();
}

fn rowOf(s: *Setup, text: []const u8) !u16 {
    s.h.render();
    for (0..s.h.buffer.area.height) |y| {
        const row = try zui.testing.rowText(s.arena.allocator(), &s.h.buffer, @intCast(y));
        if (std.mem.indexOf(u8, row, text) != null) return @intCast(y);
    }
    return error.NotVisible;
}

test "marking the conversation with the mouse and copying it" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, answer("First line here.\\n\\n```\\nif x:\\n    y()\\n```\\n\\nLast one.") });
    defer s.deinit();
    try s.say("go");
    const y = try rowOf(&s, "First line here.");

    // Part of a row. The text starts behind the margin and the sign.
    mouse(&s, .press, 9, y);
    mouse(&s, .drag, 12, y);
    mouse(&s, .release, 12, y);
    try testing.expectEqual(s.app.theme.selection, s.h.buffer.getCell(9, y).style);
    try testing.expect(!s.h.buffer.getCell(8, y).style.eql(s.app.theme.selection));
    try s.h.send("\x03");
    try testing.expectEqualStrings("line", s.h.copied.items);
    try s.h.expectVisible("Copied");
    try testing.expect(s.app.selection == null);
    try testing.expect(s.app.quit_armed_ms == null);

    // Code from below to above, past the left edge, keeps only its own indentation.
    const code = try rowOf(&s, "if x:");
    mouse(&s, .press, 79, code + 1);
    mouse(&s, .drag, 0, code);
    mouse(&s, .release, 0, code);
    try s.h.send("\x1bc");
    try testing.expectEqualStrings("if x:\n    y()", s.h.copied.items);

    // With nothing marked it is the last answer, as it was written.
    mouse(&s, .press, 9, y);
    mouse(&s, .release, 9, y);
    try testing.expect(s.app.selection == null);
    try s.h.send("\x1bc");
    try expectContains(s.h.copied.items, "```\nif x:");

    // Any other key takes the mark away and still does what it does.
    mouse(&s, .press, 9, y);
    mouse(&s, .drag, 12, y);
    try s.h.send("a");
    try testing.expect(s.app.selection == null);
    try testing.expectEqualStrings("a", s.app.input.text());
}

test "marking more than fits on the screen" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, answer("top" ++ "\\n\\nline" ** 150 ++ "\\n\\nbottom") });
    defer s.deinit();
    try s.say("go");
    mouse(&s, .press, 70, try rowOf(&s, "bottom"));
    // The wheel also works with the button held down.
    while (s.app.scroll != 0) {
        _ = s.h.sendMouse(.{ .col = 5, .row = 5, .button = .none, .action = .scroll_up });
        s.h.render();
    }
    mouse(&s, .drag, 0, try rowOf(&s, "● top"));
    try s.h.send("\x03");
    try testing.expectEqualStrings("top" ++ "\n\nline" ** 150 ++ "\n\nbottom", s.h.copied.items);
    // Nothing breaks at another size.
    mouse(&s, .press, 5, 5);
    mouse(&s, .drag, 40, 9);
    _ = try s.h.resize(12, 7);
    s.h.render();
    try testing.expect(s.app.selection == null);
}

test "pasting" {
    var s: Setup = undefined;
    try s.initWith(&.{ tags, show, calls("bash", "{\"command\":\"touch made\"}") }, .{ .base = "", .root = "", .clipboard = .{
        .readers = &.{&.{ "printf", "from\\r\\nthe \\033[31mdesktop" }},
    } });
    defer s.deinit();
    try s.h.send("\x16");
    try testing.expectEqualStrings("from\nthe desktop", s.app.input.text());
    s.app.input.clear();
    // Without a way to the clipboard it is what was copied here.
    s.app.config.clipboard = .{};
    try s.h.send("\x16");
    try s.h.expectVisible("There is no text to paste");
    try s.h.send("one");
    s.app.input.selectAll();
    try s.h.send("\x18\x16\x16");
    try testing.expectEqualStrings("oneone", s.app.input.text());
    try testing.expectEqualStrings("one", s.h.copied.items);
    // It does not answer a question, which also ends a drag in the input.
    mouse(&s, .press, 6, s.app.input_area.y);
    try testing.expect(s.app.input.dragging);
    try s.say("");
    mouse(&s, .press, 9, 2);
    mouse(&s, .drag, 12, 2);
    try testing.expect(s.app.selection.?.to != null);
    try testing.expect(s.app.phase == .approving);
    try s.h.send("\x16");
    try testing.expect(s.app.phase == .approving);
    try testing.expectEqualStrings("", s.app.input.text());
}

test "other keys" {
    var s: Setup = undefined;
    var keys: @import("keys.zig").Keys = .{};
    const f2 = [_]@import("keys.zig").Chord{.{ .key = zui.keymap.parseChord("f2").?, .name = "f2" }};
    keys.chords.set(.expand, &f2);
    keys.chords.set(.mode, &.{});
    try s.initWith(&.{ tags, show, calls("list_files", "{}"), answer("Done.") }, .{ .base = "", .root = "", .keys = keys });
    defer s.deinit();
    try s.say("go");
    try s.h.expectVisible("(f2 to show)");
    _ = s.h.pressWith(.{ .char = 'o' }, .{ .ctrl = true });
    try s.h.expectNotVisible("I should look.");
    _ = s.h.press(.{ .f = 2 });
    try s.h.expectVisible("I should look.");
    try s.h.send("\x1b[Z");
    try testing.expect(s.app.mode == .ask);
    try s.h.send("?");
    try s.h.expectVisible("f2                show thoughts");
    try s.h.expectNotVisible("accept edits, or plan");
}
