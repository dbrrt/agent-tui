const std = @import("std");
const zui = @import("zui");
const app_mod = @import("app.zig");
const mcp = @import("mcp.zig");
const App = app_mod.App;
const FakeServer = @import("client.zig").FakeServer;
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
        full.addresses = .initFill(self.server.base);
        if (config.settings_file.len > 0) full.settings_file = try std.fs.path.join(self.arena.allocator(), &.{ root, config.settings_file });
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
            if (!self.app.isLooking() and (self.app.phase == .idle or self.app.phase == .approving)) return;
            try testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.TestTimedOut;
    }

    /// Waits until it is known what a model can do, also during the work.
    fn waitLookup(self: *Setup) !void {
        for (0..1000) |_| {
            _ = self.h.tick();
            if (!self.app.isLooking()) return;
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
    try s.h.expectVisible("Run this command, without a sandbox?");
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

test "auto mode asks for nothing" {
    var s: Setup = undefined;
    const outside = "{\"path\":\"../agent-tui-no-such-dir/x\"}";
    try s.init(&.{ tags, show, calls("bash", "{\"command\":\"echo a >> made\"}"), calls("read_file", outside), calls("write_file", "{\"path\":\"new\",\"content\":\"x\"}"), answer("Done.") });
    defer s.deinit();
    for (0..3) |_| try s.h.send("\x1b[Z");
    try testing.expect(s.app.mode == .auto);
    try s.h.expectVisible("auto, nothing asks (shift+tab)");
    try s.say("go");
    try s.h.expectVisible("● Done.");
    try testing.expectEqualStrings("a\n", try s.file("made"));
    try testing.expectEqualStrings("x", try s.file("new"));
    try s.h.send("\x1b[Z");
    try testing.expect(s.app.mode == .ask);
}

test "shift-tab answers a question" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, calls("write_file", "{\"path\":\"new\",\"content\":\"x\"}"), calls("bash", "{\"command\":\"echo a >> made\"}"), calls("bash", "{\"command\":\"echo b >> made\"}"), answer("Done.") });
    defer s.deinit();
    try s.say("go");
    // An edit only turns on what its question says.
    try s.h.expectVisible("accept all edits in this project (shift+tab)");
    try s.h.send("\x1b[Z");
    try s.settle();
    try testing.expect(s.app.mode == .accept_edits);
    try s.h.expectVisible("3. No, and say");
    try s.h.expectVisible("4. Yes, and do not ask for anything from now on (shift+tab)");
    // Not right after the question came.
    s.app.guard_ms = 100;
    s.app.phase.approving.ready_ms = std.math.maxInt(i64);
    try s.h.send("\x1b[Z");
    try testing.expect(s.app.phase == .approving and s.app.mode == .accept_edits);
    try testing.io.sleep(.fromMilliseconds(150), .awake);
    try s.h.send("\x1b[Z");
    try s.settle();
    try testing.expect(s.app.mode == .auto);
    try testing.expectEqualStrings("a\nb\n", try s.file("made"));
    try s.h.expectVisible("● Done.");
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

test "escape stops a reply" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, .{ .body = "{\"message\":{\"content\":\"Well\"},\"done\":false}\n", .hang = true } });
    defer s.deinit();
    try s.h.send("go\r");
    try s.waitVisible("● Well");
    try s.h.expectVisible("esc to stop");
    try s.h.send("and then");
    _ = s.h.press(.escape);
    try testing.expect(!s.app.isBusy());
    try s.h.expectVisible("Interrupted.");
    try testing.expectEqualStrings("and then", s.app.input.text());
}

test "a busy provider is asked again, and escape stops the wait" {
    var s: Setup = undefined;
    const busy: FakeServer.Reply = .{ .status = "429 Too Many Requests\r\nretry-after: 1", .body = "{\"error\":\"Slow down.\"}" };
    const later: FakeServer.Reply = .{ .status = "429 Too Many Requests\r\nretry-after: 60", .body = "{\"error\":\"Slow down.\"}" };
    try s.init(&.{ tags, show, busy, answer("Here."), later });
    defer s.deinit();
    try s.h.send("go\r");
    try s.waitVisible("Ollama is busy, trying again in 1s…");
    try s.settle();
    try s.h.expectVisible("● Here.");
    try s.h.expectNotVisible("Slow down.");
    try s.h.send("again\r");
    try s.waitVisible("trying again in 60s…");
    _ = s.h.press(.escape);
    try testing.expect(!s.app.isBusy());
    try s.h.expectVisible("Interrupted.");
}

test "a message sent during the work stops it and goes out right away" {
    var s: Setup = undefined;
    const partial: FakeServer.Reply = .{ .body = "{\"message\":{\"content\":\"Well\"},\"done\":false}\n", .hang = true };
    const wait = calls("bash", "{\"command\":\"sleep 60\"}");
    try s.init(&.{ tags, show, partial, answer("Second."), wait, answer("Third.") });
    defer s.deinit();
    try s.h.send("one\r");
    try s.waitVisible("● Well");
    try s.say("two");
    try s.h.expectVisible("● Well");
    try s.h.expectVisible("> two");
    try s.h.expectVisible("● Second.");
    try s.h.expectNotVisible("What should it do instead?");
    try expectContains(s.lastRequest(), "\"content\":\"Well\"");
    try expectContains(s.lastRequest(), "\"content\":\"two\"");

    try s.say("run");
    try s.h.send("1");
    try testing.expect(s.app.phase == .running);
    try s.say("stop that");
    try s.h.expectVisible("● Third.");
    try expectContains(s.lastRequest(), "Interrupted by the user. It may have been done in part.");
    try expectContains(s.lastRequest(), "\"content\":\"stop that\"");
}

test "the model can be changed during the work" {
    var s: Setup = undefined;
    const wait = calls("bash", "{\"command\":\"until [ -e go ]; do sleep 0.01; done\"}");
    try s.init(&.{ tags, show, wait, tags, show, tags, show, answer("Done.") });
    defer s.deinit();
    try s.say("go");
    try s.h.send("1");
    try testing.expect(s.app.phase == .running);
    try s.h.send("/model\r");
    try s.waitLookup();
    try s.h.expectVisible("❯ tiny ✓");
    _ = s.h.press(.down);
    try s.h.send("\r");
    try s.waitLookup();
    try testing.expectEqualStrings("big", s.app.config.model);
    try testing.expect(s.app.phase == .running);
    // The work goes on with the new one.
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "go", .data = "" });
    try s.settle();
    try s.h.expectVisible("● Done.");
    try expectContains(s.lastRequest(), "\"model\":\"big\"");
    try expectContains(s.lastRequest(), "\"tool_name\":\"bash\"");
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

test "each model can have a context of its own" {
    var s: Setup = undefined;
    try s.initWith(&.{ tags, show, answer("One."), tags, show, tags, show, answer("Two."), tags, show, answer("Three.") }, .{ .base = "", .root = "", .settings_file = "settings.json" });
    defer s.deinit();
    try s.say("/context");
    try s.h.expectVisible("The context of tiny is 32768 tokens by default.");
    for ([_][]const u8{ "/context 5", "/context k", "/context -8k", "/context 99999999999999999999m", "/context much" }) |wrong| {
        try s.say("/clear");
        try s.say(wrong);
        try s.h.expectVisible("The context needs a number from 4096");
    }
    try s.say("/context 8k");
    try s.h.expectVisible("The context of tiny is now 8000 tokens.");
    try s.say("one");
    try expectContains(s.lastRequest(), "\"num_ctx\":8000");
    try expectContains(try s.file("settings.json"), "\"tiny\": 8000");

    // The other model keeps the default.
    try s.say("/model");
    try s.h.expectVisible("❯ tiny ✓  context 8000");
    _ = s.h.press(.down);
    try s.h.send("\r");
    try s.settle();
    try s.say("two");
    try expectContains(s.lastRequest(), "\"model\":\"big\"");
    try expectContains(s.lastRequest(), "\"num_ctx\":32768");

    // The next start finds it in the file.
    const settings = @import("settings.zig");
    s.app.config.settings = try settings.load(s.arena.allocator(), testing.io, s.app.config.settings_file);
    s.app.config.model = "tiny";
    try s.restart(false);
    try s.say("three");
    try expectContains(s.lastRequest(), "\"num_ctx\":8000");
    try s.say("/context default");
    try s.h.expectVisible("The context of tiny is now 32768 tokens, the default.");
    try testing.expect(std.mem.indexOf(u8, try s.file("settings.json"), "tiny") == null);
}

test "a hosted model takes no more context than it can" {
    var s: Setup = undefined;
    const models: FakeServer.Reply = .{ .body =
        \\{"models":[{"name":"models/gemini-3-pro","inputTokenLimit":1000000,"supportedGenerationMethods":["generateContent"]}]}
    };
    try s.initWith(&.{models}, using(.google, "gemini-3-pro"));
    defer s.deinit();
    try s.say("/context");
    try s.h.expectVisible("is 200000 tokens by default");
    try s.say("/context 500k");
    try s.h.expectVisible("is now 500000 tokens.");
    try s.h.expectVisible("It is forgotten when you quit");
    try s.say("/context 2M");
    try s.h.expectVisible("is now 1000000 tokens, the most it takes.");
}

test "a context that is only guessed can be made larger" {
    var s: Setup = undefined;
    try s.initWith(&.{.{ .body = "{\"data\":[{\"id\":\"gpt-5\",\"created\":1}]}" }}, using(.openai, "gpt-5"));
    defer s.deinit();
    try s.say("/context 400k");
    try s.h.expectVisible("The context of gpt-5 is now 400000 tokens.");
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
    // What is marked is copied once, and then the input is cleared.
    try s.h.send("ab\x1b[1;2D\x03");
    try testing.expectEqualStrings("b", s.h.copied.items);
    try testing.expectEqualStrings("ab", s.app.input.text());
    try s.h.send("\x03");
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

test "disabling an MCP server is remembered" {
    var s: Setup = undefined;
    try s.initWith(&.{ tags, show, answer("Done."), tags, show, tags, show }, .{
        .base = "",
        .root = "",
        .state = ".state",
        .servers = &.{
            .{ .name = "fake", .command = "sh", .args = &.{ "-c", mcp.fake_server } },
            .{ .name = "quiet", .command = "sh", .args = &.{ "-c", "touch ran; exit 1" }, .disabled = true },
        },
    });
    defer s.deinit();
    try testing.expectError(error.FileNotFound, s.file("ran"));
    try s.h.send("/mcp\r");
    try s.waitVisible("fake  ✓ 3 tools");
    try s.h.expectVisible("quiet  disabled");

    try s.h.send("d");
    try s.h.expectVisible("fake  disabled");
    _ = s.h.press(.escape);
    try s.say("go");
    try testing.expect(std.mem.indexOf(u8, s.lastRequest(), "Says hello") == null);

    try s.restart(false);
    try s.h.send("/mcp\r");
    try s.h.expectVisible("fake  disabled");
    try s.h.send("d");
    try s.waitVisible("fake  ✓ 3 tools");

    try s.restart(false);
    try s.h.send("/mcp\r");
    try s.waitVisible("fake  ✓ 3 tools");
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

fn rightClick(s: *Setup, col: u16, row: u16) void {
    _ = s.h.sendMouse(.{ .col = col, .row = row, .button = .right, .action = .press });
    _ = s.h.sendMouse(.{ .col = col, .row = row, .button = .right, .action = .release });
    s.h.render();
}

fn click(s: *Setup, col: u16, row: u16) void {
    mouse(s, .press, col, row);
    mouse(s, .release, col, row);
}

test "the right button copies and pastes" {
    var s: Setup = undefined;
    try s.initWith(&.{ tags, show, answer("Some **bold** words.") }, .{ .base = "", .root = "", .clipboard = .{
        .readers = &.{&.{ "printf", "pasted" }},
    } });
    defer s.deinit();
    try s.say("go");
    const y = try rowOf(&s, "Some bold words.");
    mouse(&s, .press, 8, y);
    mouse(&s, .drag, 11, y);
    mouse(&s, .release, 11, y);
    // What is marked, wherever the click is.
    rightClick(&s, 30, s.app.input_area.y);
    try testing.expectEqualStrings("bold", s.h.copied.items);
    try testing.expectEqualStrings("", s.app.input.text());
    try testing.expect(s.app.selection == null);
    // The message as it was written.
    rightClick(&s, 30, y);
    try testing.expectEqualStrings("Some **bold** words.", s.h.copied.items);
    try s.h.expectVisible("Copied the message");
    rightClick(&s, 30, try rowOf(&s, "> go"));
    try testing.expectEqualStrings("go", s.h.copied.items);
    // Nothing is below the last message.
    rightClick(&s, 30, y + 3);
    try testing.expectEqualStrings("go", s.h.copied.items);
    rightClick(&s, 30, s.app.input_area.y);
    try testing.expectEqualStrings("pasted", s.app.input.text());
    // Marked in the input it is copied once, and then pasted again.
    s.app.input.selectAll();
    rightClick(&s, 30, s.app.input_area.y);
    try testing.expectEqualStrings("pasted", s.h.copied.items);
    rightClick(&s, 30, s.app.input_area.y);
    try testing.expectEqualStrings("pastedpasted", s.app.input.text());
}

fn moveMouse(s: *Setup, col: u16, row: u16) void {
    _ = s.h.sendMouse(.{ .col = col, .row = row, .button = .none, .action = .move });
    s.h.render();
}

fn colOf(s: *Setup, y: u16, text: []const u8) !u16 {
    s.h.render();
    const row = try zui.testing.rowText(s.arena.allocator(), &s.h.buffer, y);
    const byte_index = std.mem.indexOf(u8, row, text) orelse return error.NotVisible;
    return zui.text.width(row[0..byte_index]);
}

test "hovering highlights choices and copies messages and code blocks" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, answer("Intro.\\n\\n```zig\\nconst x = 1;\\nconst y = 2;\\n```\\n\\nOutro.") });
    defer s.deinit();

    try s.h.send("/m");
    const mcp_row = try rowOf(&s, "/mcp");
    moveMouse(&s, 5, mcp_row);
    try testing.expectEqual(@as(usize, 1), s.app.picked);
    try s.h.send("\x03");

    try s.say("go");
    const intro = try rowOf(&s, "Intro.");
    moveMouse(&s, 10, intro);
    try s.h.expectVisible("copy");
    const copy_col = try colOf(&s, intro, "copy");
    moveMouse(&s, copy_col, intro);
    click(&s, copy_col, intro);
    try testing.expectEqualStrings("Intro.\n\n```zig\nconst x = 1;\nconst y = 2;\n```\n\nOutro.", s.h.copied.items);
    try s.h.expectVisible("Copied the message");

    const code = try rowOf(&s, "const x = 1;");
    moveMouse(&s, 10, code);
    try s.h.expectVisible("copy code");
    const copy_code_col = try colOf(&s, code, "copy code");
    moveMouse(&s, copy_code_col, code);
    click(&s, copy_code_col, code);
    try testing.expectEqualStrings("const x = 1;\nconst y = 2;", s.h.copied.items);
    try s.h.expectVisible("Copied the code");

    s.h.copied.clearRetainingCapacity();
    rightClick(&s, 10, code + 1);
    try testing.expectEqualStrings("const x = 1;\nconst y = 2;", s.h.copied.items);
}

test "copying from the MCP server list by hovering, right-clicking, or dragging" {
    var s: Setup = undefined;
    try s.initWith(&.{ tags, show }, .{
        .base = "",
        .root = "",
        .state = ".state",
        .servers = &.{
            .{ .name = "rvrs", .command = "sh", .args = &.{ "-c", "exit 1" } },
            .{ .name = "fake", .command = "sh", .args = &.{ "-c", mcp.fake_server } },
        },
    });
    defer s.deinit();
    _ = try s.h.resize(140, 30);
    try s.waitVisible("The MCP server rvrs does not work.");
    try s.h.send("/mcp\r");
    try s.waitVisible("fake  ✓ 3 tools");

    const rvrs_row = try rowOf(&s, "rvrs  It has stopped.");
    const fake_row = try rowOf(&s, "fake  ✓ 3 tools");
    moveMouse(&s, 10, fake_row);
    try testing.expectEqual(@as(usize, 1), s.app.picked);

    moveMouse(&s, 10, rvrs_row);
    try testing.expectEqual(@as(usize, 0), s.app.picked);
    try s.h.expectVisible("copy log");
    const copy_log_col = try colOf(&s, rvrs_row, "copy log");
    moveMouse(&s, copy_log_col, rvrs_row);
    click(&s, copy_log_col, rvrs_row);
    try testing.expectEqualStrings(s.app.slots[0].log, s.h.copied.items);
    try testing.expect(s.app.picker == .server);
    try s.h.expectVisible("Copied the log path");

    s.h.copied.clearRetainingCapacity();
    const path_col = try colOf(&s, rvrs_row, "/");
    rightClick(&s, path_col + 2, rvrs_row);
    try testing.expectEqualStrings(s.app.slots[0].log, s.h.copied.items);

    const name_col = try colOf(&s, rvrs_row, "rvrs");
    rightClick(&s, name_col, rvrs_row);
    try expectContains(s.h.copied.items, "rvrs: It has stopped. Its log is ");

    const stopped_col = try colOf(&s, rvrs_row, "It has stopped");
    mouse(&s, .press, stopped_col, rvrs_row);
    mouse(&s, .drag, stopped_col + 13, rvrs_row);
    mouse(&s, .release, stopped_col + 13, rvrs_row);
    try s.h.send("\x03");
    try testing.expectEqualStrings("It has stopped", s.h.copied.items);
    try testing.expect(s.app.picker == .server);
}

test "a click shows and hides the rest" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, calls("list_files", "{}"), answer("Done.") });
    defer s.deinit();
    for (0..8) |i| {
        var name: [8]u8 = undefined;
        try s.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&name, "file{d}", .{i}), .data = "" });
    }
    try s.say("go");
    try s.h.expectNotVisible("file7");
    click(&s, 9, try rowOf(&s, "● List"));
    try s.h.expectVisible("file7");
    try s.h.expectNotVisible("I should look.");
    click(&s, 9, try rowOf(&s, "Thought for"));
    try s.h.expectVisible("I should look.");
    click(&s, 9, try rowOf(&s, "Thought for"));
    try s.h.expectNotVisible("I should look.");
    // A click that takes a mark away does only that.
    const y = try rowOf(&s, "● List");
    mouse(&s, .press, 3, y);
    mouse(&s, .drag, 6, y);
    mouse(&s, .release, 6, y);
    click(&s, 9, y);
    try testing.expect(s.app.selection == null);
    try s.h.expectVisible("file7");
    click(&s, 9, y);
    try s.h.expectNotVisible("file7");
    // The key is for all of them again.
    click(&s, 9, y);
    _ = s.h.pressWith(.{ .char = 'o' }, .{ .ctrl = true });
    try s.h.expectVisible("file7");
    try s.h.expectVisible("I should look.");
}

test "a click chooses" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, tags, show, tags, show, calls("bash", "{\"command\":\"touch made\"}"), answer("Done.") });
    defer s.deinit();
    try s.h.send("/mo");
    click(&s, 5, try rowOf(&s, "Choose the model"));
    try s.settle();
    try testing.expect(s.app.picker == .model);
    click(&s, 5, try rowOf(&s, "  big"));
    try s.settle();
    try testing.expect(s.app.picker == null);
    try testing.expectEqualStrings("big", s.app.config.model);

    s.app.guard_ms = 100;
    try s.say("go");
    const yes = try rowOf(&s, "1. Yes");
    click(&s, 9, yes);
    try testing.expect(s.app.phase == .approving);
    try testing.io.sleep(.fromMilliseconds(150), .awake);
    // The question itself is not an answer.
    click(&s, 9, yes - 1);
    try testing.expect(s.app.phase == .approving);
    click(&s, 9, yes);
    try s.settle();
    _ = try s.file("made");
    try s.h.expectVisible("● Done.");
}

test "a click goes to the end" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show, answer("top" ++ "\\n\\nline" ** 60 ++ "\\n\\nbottom") });
    defer s.deinit();
    try s.say("go");
    try s.h.expectVisible("bottom");
    _ = s.h.press(.page_up);
    click(&s, 75, try rowOf(&s, "more below"));
    try s.h.expectVisible("bottom");
    try testing.expect(s.app.scroll == null);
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

fn events(comptime lines: []const []const u8) FakeServer.Reply {
    comptime var body: []const u8 = "";
    inline for (lines) |line| body = body ++ "event: x\ndata: " ++ line ++ "\n\n";
    return .{ .body = body };
}

const claude_models: FakeServer.Reply = .{ .body =
    \\{"data":[{"id":"claude-new","max_input_tokens":1000000,"max_tokens":128000,"capabilities":{"thinking":{"supported":true,"types":{"adaptive":{"supported":true},"disabled":{"supported":false}}}}},{"id":"claude-old","max_input_tokens":200000,"max_tokens":8000,"capabilities":null}],"has_more":false}
};

const claude_answer = events(&.{
    \\{"type":"message_start","message":{"usage":{"input_tokens":5,"cache_read_input_tokens":100}}}
    ,
    \\{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
    ,
    \\{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"All good."}}
    ,
    \\{"type":"content_block_stop","index":0}
    ,
    \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":7}}
    ,
    \\{"type":"message_stop"}
});

const claude_call = events(&.{
    \\{"type":"message_start","message":{"usage":{"input_tokens":10}}}
    ,
    \\{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}
    ,
    \\{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"I should look."}}
    ,
    \\{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"SIGNED"}}
    ,
    \\{"type":"content_block_stop","index":0}
    ,
    \\{"type":"ping"}
    ,
    \\{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"read_file","input":{}}}
    ,
    \\{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"path\": \"a"}}
    ,
    \\{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":".txt\"}"}}
    ,
    \\{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":20}}
    ,
    \\{"type":"message_stop"}
});

/// An account to start with, without going through the settings.
fn using(comptime kind: @import("provider.zig").Kind, comptime model: []const u8) app_mod.Config {
    var config: app_mod.Config = .{ .base = "", .root = "" };
    config.settings.provider = kind;
    config.settings.accounts.set(kind, .{ .key = "sk-secret", .model = model });
    return config;
}

test "an API key is checked, saved and used" {
    var s: Setup = undefined;
    const refused: FakeServer.Reply = .{ .status = "401 Unauthorized", .body = "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid x-api-key\"}}" };
    try s.initWith(&.{
        tags,
        show,
        refused,
        claude_models,
        claude_models,
        claude_answer,
        claude_models,
        tags,
        show,
    }, .{ .base = "", .root = "", .settings_file = "settings.json" });
    defer s.deinit();
    try s.h.send("/settings\r");
    try s.h.expectVisible("❯ Ollama");
    try s.h.expectVisible("needs an API key");
    _ = s.h.press(.down);
    try s.h.send("\r");
    try s.h.expectVisible("API key for Anthropic");
    try s.h.expectVisible("https://platform.claude.com/settings/keys");

    // One that is refused is not kept, and Ollama stays in use.
    try s.h.send("wrong\r");
    try s.settle();
    try s.h.expectVisible("Anthropic: invalid x-api-key. The API key");
    try s.h.expectVisible("API key for Anthropic");
    try s.h.expectNotVisible("wrong");
    try testing.expectEqual(.ollama, s.app.provider);
    try testing.expectError(error.FileNotFound, s.file("settings.json"));

    try s.h.send("\x15");
    _ = s.h.paste("sk-secret\n");
    try s.h.expectNotVisible("sk-secret");
    try s.h.send("\r");
    try s.settle();
    try s.h.expectVisible("❯ claude-new ✓");
    try expectContains(s.lastRequest(), "x-api-key: sk-secret\r\n");
    _ = s.h.press(.down);
    try s.h.send("\r");
    try s.settle();
    try s.h.expectVisible("claude-old at Anthropic");
    try expectContains(try s.file("settings.json"), "\"api_key\": \"sk-secret\"");
    try expectContains(try s.file("settings.json"), "\"model\": \"claude-old\"");
    try s.say("fine?");
    try s.h.expectVisible("● All good.");
    try expectContains(s.lastRequest(), "x-api-key: sk-secret\r\n");
    try expectContains(s.lastRequest(), "\"model\":\"claude-old\",\"max_tokens\":8000");
    try testing.expectEqual(112, s.app.context_used);

    // The next start finds it in the file.
    const settings = @import("settings.zig");
    s.app.config.settings = try settings.load(s.arena.allocator(), testing.io, s.app.config.settings_file);
    s.app.config.model = "";
    try s.restart(false);
    try s.h.expectVisible("claude-old at Anthropic");

    // Removing it takes two keys, and goes back to Ollama.
    try s.h.send("/settings\r");
    try s.h.expectVisible("❯ Anthropic (Claude)    ✓ in use");
    try s.h.send("d");
    try s.h.expectVisible("press d again");
    try s.h.send("d");
    try s.settle();
    try testing.expectEqual(.ollama, s.app.provider);
    try testing.expect(std.mem.indexOf(u8, try s.file("settings.json"), "sk-secret") == null);
    _ = s.h.press(.escape);
    try s.h.expectVisible("tiny at http://127.0.0.1");
}

test "Claude models are listed by family" {
    const family = @import("anthropic.zig").family;
    try testing.expectEqualStrings("sonnet", family("claude-sonnet-4-5-20250929"));
    try testing.expectEqualStrings("sonnet", family("claude-3-5-sonnet-latest"));
    for ([_][]const u8{ "claude-2.1", "claude-", "gpt-5", "" }) |other| try testing.expectEqualStrings("", family(other));

    var s: Setup = undefined;
    const models: FakeServer.Reply = .{ .body =
        \\{"data":[{"id":"claude-opus-4-5"},{"id":"claude-sonnet-4-5"},{"id":"claude-haiku-4-5"},{"id":"claude-opus-4-1"},{"id":"claude-3-7-sonnet"},{"id":"claude-2.1"}]}
    };
    try s.initWith(&.{ models, models, models }, using(.anthropic, "claude-3-7-sonnet"));
    defer s.deinit();
    try s.h.send("/model\r");
    try s.settle();
    try s.h.expectVisible("  Claude Opus  2 models");
    try s.h.expectVisible("❯ Claude Sonnet  2 models ✓");
    // There is nothing to choose in a family of one.
    try s.h.expectVisible("  claude-haiku-4-5");
    try s.h.expectVisible("  claude-2.1");
    try s.h.expectNotVisible("claude-sonnet-4-5");

    try s.h.send("\r");
    try s.h.expectVisible(" Claude Sonnet ");
    try s.h.expectVisible("❯ claude-3-7-sonnet ✓");
    try s.h.expectVisible("  claude-sonnet-4-5");
    try s.h.expectNotVisible("opus");
    _ = s.h.press(.escape);
    try s.h.expectVisible("❯ Claude Sonnet");

    click(&s, 5, try rowOf(&s, "Claude Opus"));
    click(&s, 5, try rowOf(&s, "claude-opus-4-1"));
    try s.settle();
    try testing.expect(s.app.picker == null);
    try testing.expectEqualStrings("claude-opus-4-1", s.app.config.model);
}

test "Gemini models are listed by family" {
    const family = @import("google.zig").family;
    try testing.expectEqualStrings("pro", family("gemini-3-pro-preview"));
    try testing.expectEqualStrings("flash", family("gemini-flash-latest"));
    try testing.expectEqualStrings("flash-lite", family("gemini-2.5-flash-lite"));
    try testing.expectEqualStrings("flash-lite", family("gemini-2.5-flash-lite-preview-06-17"));
    for ([_][]const u8{ "gemini-3", "gemini-", "claude-opus-4-1", "" }) |other| try testing.expectEqualStrings("", family(other));

    var s: Setup = undefined;
    const models: FakeServer.Reply = .{ .body =
        \\{"models":[{"name":"models/gemini-3-pro","supportedGenerationMethods":["generateContent"]},{"name":"models/gemini-2.5-pro","supportedGenerationMethods":["generateContent"]},{"name":"models/gemini-3-flash","supportedGenerationMethods":["generateContent"]},{"name":"models/gemini-2.5-flash","supportedGenerationMethods":["generateContent"]},{"name":"models/gemini-2.5-flash-lite","supportedGenerationMethods":["generateContent"]},{"name":"models/gemini-2.0-flash-lite","supportedGenerationMethods":["generateContent"]}]}
    };
    try s.initWith(&.{ models, models, models }, using(.google, "gemini-2.5-pro"));
    defer s.deinit();
    try s.h.send("/model\r");
    try s.settle();
    try s.h.expectVisible("❯ Gemini Pro  2 models ✓");
    try s.h.expectVisible("  Gemini Flash  2 models");
    try s.h.expectVisible("  Gemini Flash-Lite  2 models");

    click(&s, 5, try rowOf(&s, "Gemini Flash-Lite"));
    try s.h.expectVisible(" Gemini Flash-Lite ");
    try s.h.expectVisible("gemini-2.5-flash-lite");
    try s.h.expectNotVisible("gemini-3-flash");
    click(&s, 5, try rowOf(&s, "gemini-2.0-flash-lite"));
    try s.settle();
    try testing.expectEqualStrings("gemini-2.0-flash-lite", s.app.config.model);
}

test "the models of all providers with a key are listed" {
    var s: Setup = undefined;
    // The order of the requests is not known, so this answers both.
    const both: FakeServer.Reply = .{ .body =
        \\{"data":[{"id":"claude-opus-4-5"},{"id":"claude-opus-4-1"}],"models":[{"name":"models/gemini-3-pro","supportedGenerationMethods":["generateContent"]},{"name":"models/gemini-2.5-flash","supportedGenerationMethods":["generateContent"]}]}
    };
    const refused: FakeServer.Reply = .{ .status = "401 Unauthorized", .body = "{\"error\":{\"message\":\"bad key\"}}" };
    var config = using(.anthropic, "claude-opus-4-1");
    config.settings.accounts.set(.google, .{ .key = "g-secret" });
    config.settings_file = "settings.json";
    try s.initWith(&.{ both, both, both, both, refused, refused }, config);
    defer s.deinit();
    try s.h.send("/model\r");
    try s.settle();
    try s.h.expectVisible("❯ Claude Opus  2 models ✓");
    try s.h.expectVisible("  gemini-3-pro");
    try s.h.expectVisible("Google");
    // One without a key is not asked.
    try testing.expectEqual(3, s.server.requests.items.len);
    for (s.server.requests.items) |request| {
        const google = std.mem.indexOf(u8, request, "/v1beta/") != null;
        try testing.expectEqual(google, std.mem.indexOf(u8, request, "g-secret") != null);
        try testing.expectEqual(!google, std.mem.indexOf(u8, request, "sk-secret") != null);
    }

    // The provider changes with the model.
    _ = s.h.press(.down);
    try s.h.send("\r");
    try s.settle();
    try testing.expectEqual(.google, s.app.provider);
    try s.h.expectVisible("gemini-3-pro at Google");
    try expectContains(try s.file("settings.json"), "\"provider\": \"google\"");

    // One that does not work says so, and what was known stays.
    try s.h.send("/model\r");
    try s.settle();
    try s.h.expectVisible("Anthropic: bad key");
    try s.h.expectVisible("❯ gemini-3-pro ✓");
}

test "leaving the settings stops the check" {
    var s: Setup = undefined;
    try s.initWith(&.{ tags, show, .{ .body = "", .hang = true } }, .{ .base = "", .root = "", .settings_file = "settings.json" });
    defer s.deinit();
    try s.h.send("/settings\r");
    _ = s.h.press(.down);
    try s.h.send("\rsk-secret\r");
    try s.h.expectVisible("Checking the key…");
    _ = s.h.press(.escape);
    try testing.expectEqual(null, s.app.lookup);
    try s.h.expectVisible("❯ Anthropic");
    _ = s.h.press(.escape);
    try s.h.expectVisible("tiny at http");
    try testing.expectError(error.FileNotFound, s.file("settings.json"));
}

test "Anthropic gets its thoughts back, unless the instructions changed" {
    var s: Setup = undefined;
    try s.initWith(&.{ claude_models, claude_call, claude_answer, claude_answer }, using(.anthropic, "claude-new"));
    defer s.deinit();
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
    try s.say("read it");
    try s.h.expectVisible("● Read a.txt");
    try s.h.expectVisible("● All good.");
    try expectContains(s.lastRequest(), "\"thinking\":{\"type\":\"adaptive\",\"display\":\"summarized\"}");
    try expectContains(s.lastRequest(), "\"name\":\"read_file\",\"description\":\"Read a text file.");
    try expectContains(s.lastRequest(), "\"input_schema\":{\"type\":\"object\"");
    try expectContains(s.lastRequest(),
        \\{"role":"assistant","content":[{"type":"thinking","thinking":"I should look.","signature":"SIGNED"},{"type":"tool_use","id":"toolu_1","name":"read_file","input":{"path": "a.txt"}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"1\tone\n","is_error":false}]}
    );
    // Plan mode has other instructions and tools.
    try s.h.send("\x1b[Z\x1b[Z");
    try s.say("and now?");
    try testing.expect(std.mem.indexOf(u8, s.lastRequest(), "SIGNED") == null);
    try expectContains(s.lastRequest(), "{\"type\":\"tool_use\",\"id\":\"call_2\"");
    try expectContains(s.lastRequest(), "\"tool_use_id\":\"call_2\"");
    try s.say("/think");
    try s.h.expectVisible("This model always thinks.");
}

test "OpenAI" {
    var s: Setup = undefined;
    const models: FakeServer.Reply = .{ .body = "{\"data\":[{\"id\":\"gpt-5\",\"created\":1},{\"id\":\"gpt-6\",\"created\":2},{\"id\":\"gpt-image-3\",\"created\":3}]}" };
    const unverified: FakeServer.Reply = .{ .status = "400 Bad Request", .body = "{\"error\":{\"message\":\"Verify first.\",\"param\":\"reasoning.summary\"}}" };
    const call = events(&.{
        \\{"type":"response.created","response":{"error":null,"usage":null,"incomplete_details":null}}
        ,
        \\{"type":"response.reasoning_summary_text.delta","summary_index":0,"delta":"I should look."}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"SEALED"}}
        ,
        \\{"type":"response.function_call_arguments.delta","delta":"{}"}
        ,
        \\{"type":"response.output_item.done","item":{"type":"function_call","id":"fc_1","call_id":"call_x","name":"read_file","arguments":"{\"path\":\"a.txt\"}"}}
        ,
        \\{"type":"response.completed","response":{"usage":{"input_tokens":50,"output_tokens":5}}}
    });
    const done = events(&.{
        \\{"type":"response.output_text.delta","delta":"All good."}
        ,
        \\{"type":"response.output_item.done","item":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"All good."}]}}
        ,
        \\{"type":"response.completed","response":{"usage":{"input_tokens":60,"output_tokens":6}}}
    });
    try s.initWith(&.{ models, call, unverified, done }, using(.openai, ""));
    defer s.deinit();
    try s.h.expectVisible("gpt-6 at OpenAI");
    try testing.expectEqual(2, s.app.models.len);
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
    try s.say("read it");
    try s.h.expectVisible("● All good.");
    const asked = s.server.requests.items[2];
    try expectContains(asked, "authorization: Bearer sk-secret\r\n");
    try expectContains(asked, "{\"reasoning\":{\"summary\":\"auto\"},\"model\":\"gpt-6\",\"stream\":true,\"store\":false");
    try expectContains(asked,
        \\{"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"SEALED"},{"type":"function_call","id":"fc_1","call_id":"call_x","name":"read_file","arguments":"{\"path\":\"a.txt\"}"},{"type":"function_call_output","call_id":"call_x","output":"1\tone\n"}]
    );
    // An account that may not see thoughts still gets an answer.
    try expectContains(s.lastRequest(), "\r\n\r\n{\"model\":\"gpt-6\"");
    try testing.expectEqual(66, s.app.context_used);
}

test "Google" {
    var s: Setup = undefined;
    const models: FakeServer.Reply = .{ .body =
        \\{"models":[{"name":"models/gemini-3","inputTokenLimit":1000000,"thinking":true,"supportedGenerationMethods":["generateContent"]},{"name":"models/gemini-3-image","supportedGenerationMethods":["generateContent"]},{"name":"models/embed","supportedGenerationMethods":["embedContent"]}]}
    };
    const call = events(&.{
        \\{"interaction":{"id":"","status":"in_progress"},"event_type":"interaction.created"}
        ,
        \\{"index":0,"step":{"signature":"","summary":[{"text":"I should","type":"text"}],"type":"thought"},"event_type":"step.start"}
        ,
        \\{"index":0,"delta":{"type":"thought_summary","content":{"type":"text","text":" look."}},"event_type":"step.delta"}
        ,
        \\{"index":0,"delta":{"signature":"SIGNED","type":"thought_signature"},"event_type":"step.delta"}
        ,
        \\{"index":1,"step":{"type":"function_call","id":"f1","name":"read_file","arguments":{}},"event_type":"step.start"}
        ,
        \\{"index":1,"delta":{"type":"arguments_delta","arguments":"{\"path\":\"a.txt\"}"},"event_type":"step.delta"}
        ,
        \\{"interaction":{"status":"requires_action","usage":{"total_input_tokens":40,"total_output_tokens":4,"total_thought_tokens":3}},"event_type":"interaction.completed"}
        ,
        "[DONE]",
    });
    const done = events(&.{
        \\{"index":0,"step":{"content":[{"text":"All","type":"text"}],"type":"model_output"},"event_type":"step.start"}
        ,
        \\{"index":0,"delta":{"text":" good.","type":"text"},"event_type":"step.delta"}
        ,
        \\{"interaction":{"status":"completed","usage":{"total_input_tokens":60,"total_output_tokens":6}},"event_type":"interaction.completed"}
    });
    try s.initWith(&.{ models, call, done }, using(.google, ""));
    defer s.deinit();
    try s.h.expectVisible("gemini-3 at Google");
    try testing.expectEqual(1, s.app.models.len);
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
    try s.say("read it");
    try s.h.expectVisible("● All good.");
    try expectContains(s.lastRequest(), "x-goog-api-key: sk-secret\r\n");
    try expectContains(s.lastRequest(),
        \\{"type":"thought","signature":"SIGNED","summary":[{"type":"text","text":"I should look."}]},{"type":"function_call","id":"f1","name":"read_file","arguments":{"path":"a.txt"}},{"type":"function_result","name":"read_file","call_id":"f1","result":[{"type":"text","text":"1\tone\n"}]}]
    );
}

test "a provider with the Chat Completions API" {
    var s: Setup = undefined;
    const models: FakeServer.Reply = .{ .body = "{\"data\":[{\"id\":\"old\",\"created\":1},{\"id\":\"new\",\"created\":2,\"context_length\":100000,\"max_completion_tokens\":90000},{\"id\":\"whisper\",\"created\":3}]}" };
    const call = events(&.{
        \\{"choices":[{"delta":{"role":"assistant","content":"","reasoning_content":"I should look."},"finish_reason":null}],"usage":null}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"read_file","arguments":""}}]},"finish_reason":null}]}
        ,
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"path\":\"a.txt\"}"}}]},"finish_reason":null}]}
        ,
        \\{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}
        ,
        \\{"choices":[],"usage":{"prompt_tokens":50,"completion_tokens":5}}
        ,
        "[DONE]",
    });
    // Not all of them say that this was all.
    const done = events(&.{
        \\{"choices":[{"delta":{"content":"All good."},"finish_reason":"stop"}],"usage":{"prompt_tokens":60,"completion_tokens":6}}
    });
    const refused: FakeServer.Reply = .{ .status = "401 Unauthorized", .body = "{\"detail\":\"Invalid API Key\"}" };
    try s.initWith(&.{ models, call, done, refused }, using(.deepseek, ""));
    defer s.deinit();
    try s.h.expectVisible("new at DeepSeek");
    try testing.expectEqual(2, s.app.models.len);
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
    try s.say("read it");
    try s.h.expectVisible("● All good.");
    try testing.expectEqual(66, s.app.context_used);
    const asked = s.lastRequest();
    try testing.expect(std.mem.startsWith(u8, asked, "POST /chat/completions "));
    try expectContains(asked, "authorization: Bearer sk-secret\r\n");
    try expectContains(asked, "{\"model\":\"new\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"max_tokens\":25000,\"tools\":[{\"type\":\"function\",\"function\":{");
    try expectContains(asked,
        \\{"role":"assistant","content":"","reasoning_content":"I should look.","tool_calls":[{"id":"c1","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"a.txt\"}"}}]},{"role":"tool","tool_call_id":"c1","content":"1\tone\n"}]
    );
    try s.say("again");
    try s.h.expectVisible("DeepSeek: Invalid API Key. The API key can be changed");
    try s.say("/think");
    try s.h.expectVisible("the model decides whether it thinks");
}

test "all providers are in the list" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show });
    defer s.deinit();
    try s.h.send("/settings\r");
    try s.h.expectNotVisible("Baseten");
    const y = try rowOf(&s, "❯ Ollama");
    for (0..10) |_| _ = s.h.sendMouse(.{ .col = 5, .row = y, .button = .none, .action = .scroll_down });
    try s.h.expectVisible("❯ Baseten               needs an API key");
    click(&s, 5, try rowOf(&s, "SambaNova"));
    try s.h.expectVisible("API key for SambaNova");
}

test "a hosted conversation is summarized without its calls" {
    var s: Setup = undefined;
    try s.initWith(&.{ claude_models, claude_call, claude_answer, claude_answer }, using(.anthropic, "claude-new"));
    defer s.deinit();
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
    try s.say("read it");
    try s.say("/compact");
    try s.h.expectVisible("with a summary");
    try testing.expect(std.mem.indexOf(u8, s.lastRequest(), "tool_use") == null);
    try testing.expect(std.mem.indexOf(u8, s.lastRequest(), "SIGNED") == null);
    try expectContains(s.lastRequest(), "[Called read_file with {");
}

const with_claude: app_mod.Config = .{ .base = "", .root = "", .claude = "src/fake_claude.sh", .state = "state", .settings = .{ .provider = .claude_code } };

fn heard(s: *Setup) ![]const u8 {
    return s.file("heard");
}

test "Claude Code answers, and knows the conversation later" {
    var s: Setup = undefined;
    try s.initWith(&.{}, with_claude);
    defer s.deinit();
    try s.say("how is it?");
    try s.h.expectVisible("● It is fine.");
    try testing.expectEqual(100, s.app.context_used);
    try testing.expectEqual(1000, s.app.traits.context);
    try s.say("and now?");
    // It is still the same one.
    try testing.expectEqual(1, std.mem.count(u8, try heard(&s), "start "));
    try expectContains(try heard(&s), "\"content\":\"and now?\"");
    try s.restart(true);
    try s.say("still?");
    try expectContains(try heard(&s), "--resume s-1");
    try expectContains(try heard(&s), "\"content\":\"still?\"");
}

test "Claude Code asks here before it does something" {
    var s: Setup = undefined;
    try s.initWith(&.{}, with_claude);
    defer s.deinit();
    try s.say("do run");
    try s.h.expectVisible("● Bash echo hi");
    try s.h.expectVisible("Run this command, without a sandbox?");
    try testing.expect(std.mem.indexOf(u8, try heard(&s), "control_response") == null);
    try s.h.send("2");
    try s.settle();
    try s.h.expectVisible("⎿ hi");
    try s.h.expectVisible("● Done.");
    try expectContains(try heard(&s), "\"behavior\":\"allow\",\"updatedInput\":{\"command\":\"echo hi\",\"description\":\"x\"}");
    // It does not ask again for the same.
    try s.say("do run");
    try testing.expect(s.app.phase == .idle);
    try testing.expectEqual(2, std.mem.count(u8, try heard(&s), "\"allow\""));
    try s.say("do edit");
    try s.h.expectVisible("● Edit a.txt");
    try s.h.send("3");
    try s.settle();
    try testing.expect(s.app.phase == .idle);
    try expectContains(try heard(&s), "\"interrupt\":true");
    try s.h.expectNotVisible("error_during_execution");
}

test "Claude Code asks for two things at once" {
    var s: Setup = undefined;
    try s.initWith(&.{}, with_claude);
    defer s.deinit();
    try s.say("do two");
    try s.waitVisible("● Bash echo two");
    try s.h.send("1");
    try s.settle();
    try testing.expect(s.app.phase == .approving);
    try s.h.send("1");
    try s.settle();
    try s.h.expectVisible("● Both done.");
}

test "Claude Code in plan mode and in auto mode" {
    var s: Setup = undefined;
    try s.initWith(&.{}, with_claude);
    defer s.deinit();
    s.app.mode = .plan;
    try s.say("do run");
    try s.h.expectVisible("● Not now.");
    try expectContains(try heard(&s), "--permission-mode plan");
    try s.say("do plan");
    try s.h.expectVisible("Carry out this plan?");
    try s.h.expectVisible("First this.");
    try s.h.send("1");
    try s.settle();
    try testing.expectEqual(.ask, s.app.mode);
    s.app.mode = .auto;
    try s.say("do run");
    try testing.expect(s.app.phase == .idle);
    try testing.expect(std.mem.indexOf(u8, try heard(&s), "set_permission_mode") == null);
    s.app.mode = .plan;
    try s.say("hello");
    try expectContains(try heard(&s), "{\"subtype\":\"set_permission_mode\",\"mode\":\"plan\"}");
}

test "Claude Code is stopped, or stops" {
    var s: Setup = undefined;
    try s.initWith(&.{}, with_claude);
    defer s.deinit();
    try s.h.send("do hang\r");
    try s.waitVisible("● Wait");
    _ = s.h.press(.escape);
    try s.settle();
    try testing.expect(s.app.agent == null);
    try s.say("do die");
    try s.waitVisible("Claude Code has stopped. out of luck");
    // It gets all of it, as it may know nothing.
    try s.say("again");
    try expectContains(try heard(&s), "User: do hang");
    try s.say("do lose");
    try s.h.expectVisible("No conversation found");
    try s.say("once more");
    try s.h.expectVisible("● It is fine.");
    try s.h.send("do hang\r");
    try s.waitVisible("● Wait");
    try s.say("instead");
    try expectContains(try heard(&s), "\"content\":\"instead\"");
}

test "from Claude Code to another provider and back" {
    var s: Setup = undefined;
    try s.initWith(&.{ tags, show, tags, show, answer("From tiny.") }, with_claude);
    defer s.deinit();
    try s.say("do run");
    try s.h.send("1");
    try s.settle();
    try s.h.send("/settings\r");
    for (0..4) |_| _ = s.h.press(.up);
    try s.h.send("\r");
    try s.settle();
    try testing.expectEqual(.ollama, s.app.provider);
    // The list of its models is open.
    try s.h.send("\r");
    try s.settle();
    try s.say("and you?");
    try s.h.expectVisible("● From tiny.");
    // It is told what the other one did.
    try expectContains(s.lastRequest(), "echo hi");
    try expectContains(s.lastRequest(), "Done.");
    try testing.expect(s.app.agent == null);
    try s.h.send("/settings\r");
    try s.h.expectVisible("with its own login");
    for (0..4) |_| _ = s.h.press(.down);
    try s.h.send("\r");
    try s.settle();
    try testing.expectEqual(.claude_code, s.app.provider);
    try s.h.send("\r");
    try s.settle();
    try s.say("back");
    try expectContains(try heard(&s), "Assistant: From tiny.");
}

test "the model can be changed while Claude Code works" {
    var s: Setup = undefined;
    try s.initWith(&.{}, with_claude);
    defer s.deinit();
    // The question stays, and so does the one who asked it.
    try s.h.send("do run\r/model opus\r");
    try s.settle();
    try testing.expectEqualStrings("opus", s.app.config.model);
    try testing.expect(s.app.phase == .approving);
    try s.h.send("1");
    try s.settle();
    try s.h.expectVisible("● Done.");
    try testing.expect(std.mem.indexOf(u8, try heard(&s), "--model opus") == null);
    try s.say("and now?");
    try expectContains(try heard(&s), "--model opus");
    try expectContains(try heard(&s), "--resume s-1");

    try s.h.send("do hang\r");
    try s.waitVisible("● Wait");
    try s.h.send("/model haiku\r");
    try s.waitLookup();
    try testing.expectEqualStrings("haiku", s.app.config.model);
    try testing.expect(s.app.phase == .agent);
    try testing.expect(s.app.agent != null);
    _ = s.h.press(.escape);
    try s.settle();
    try s.say("again");
    try expectContains(try heard(&s), "--model haiku");
}

test "Claude Code does not run where the sandbox is broken" {
    var s: Setup = undefined;
    var config = with_claude;
    config.sandbox = .{ .broken = "There is no bwrap." };
    try s.initWith(&.{}, config);
    defer s.deinit();
    try s.say("hello");
    try s.h.expectVisible("There is no bwrap.");
    try testing.expectError(error.FileNotFound, heard(&s));
}

/// Drops an image on the input, and returns its data as it is sent.
fn dropImage(s: *Setup, name: []const u8, comptime rest: []const u8) ![]const u8 {
    const bytes = "\x89PNG\r\n\x1a\n" ++ rest;
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes });
    const a = s.arena.allocator();
    _ = s.h.paste(try std.fmt.allocPrint(a, "'{s}/{s}' ", .{ s.app.config.root, name }));
    const encoder = std.base64.standard.Encoder;
    return encoder.encode(try a.alloc(u8, encoder.calcSize(bytes.len)), bytes);
}

const show_vision: FakeServer.Reply = .{ .body = "{\"capabilities\":[\"tools\",\"vision\"]}" };

test "a dropped image goes out with the message" {
    var s: Setup = undefined;
    try s.initWith(&.{ tags, show_vision, answer("A cat."), answer("Two."), tags, show_vision, answer("Still.") }, .{ .base = "", .root = "", .state = "state" });
    defer s.deinit();
    const a = s.arena.allocator();
    const first = try dropImage(&s, "my cat.png", "1");
    try testing.expectEqualStrings("[my cat.png] ", s.app.input.text());
    try s.h.expectVisible("[my cat.png]");
    try s.say("what is it?");
    try s.h.expectVisible("> [my cat.png] what is it?");
    const with_first = try std.fmt.allocPrint(a, "\"content\":\"[my cat.png] what is it?\",\"images\":[\"{s}\"]", .{first});
    try expectContains(s.lastRequest(), with_first);

    // Another one of the same name, and one that was taken out again.
    _ = try dropImage(&s, "gone.png", "3");
    s.app.input.clear();
    const second = try dropImage(&s, "my cat.png", "2");
    try s.say("and this?");
    try expectContains(s.lastRequest(), try std.fmt.allocPrint(a, "\"content\":\"[my cat.png 2] and this?\",\"images\":[\"{s}\"]", .{second}));

    try s.restart(true);
    try s.say("sure?");
    try expectContains(s.lastRequest(), with_first);
}

test "an image dropped in Zestty goes out with the message" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show_vision, answer("A cat.") });
    defer s.deinit();
    const a = s.arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try env.put("ZESTTY_IMAGES", s.app.config.root);
    s.app.config.environ = &env;
    // It keeps a link to the file that was dropped.
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "my cat.png", .data = "\x89PNG\r\n\x1a\n1" });
    try s.tmp.dir.symLink(testing.io, "my cat.png", "13.png", .{});

    try s.h.send("\x1b[200~[Image 14] \x1b[201~");
    try s.h.expectVisible("The image cannot be read");
    s.app.input.clear();
    try s.h.send("\x1b[200~[Image 13] /tmp/notes.md \x1b[201~");
    try testing.expectEqualStrings("[Image 13] /tmp/notes.md ", s.app.input.text());
    try s.say("what is it?");
    try expectContains(s.lastRequest(), "\"content\":\"[Image 13] /tmp/notes.md what is it?\",\"images\":[\"iVBORw0KGgox\"]");
}

test "Claude Code gets images, and those from before too" {
    var s: Setup = undefined;
    try s.initWith(&.{}, with_claude);
    defer s.deinit();
    const a = s.arena.allocator();
    const first = try dropImage(&s, "a.png", "1");
    try s.say("what is it?");
    const image = "{{\"type\":\"image\",\"source\":{{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"{s}\"}}}}";
    try expectContains(try heard(&s), try std.fmt.allocPrint(a, "\"content\":[" ++ image ++ ",{{\"type\":\"text\",\"text\":\"[a.png] what is it?\"}}]", .{first}));
    const second = try dropImage(&s, "b.png", "2");
    try s.say("and this?");
    try expectContains(try heard(&s), try std.fmt.allocPrint(a, "\"content\":[" ++ image ++ ",{{\"type\":\"text\",\"text\":\"[b.png] and this?\"}}]", .{second}));
    // It has forgotten the conversation, so it gets all of it.
    try s.say("do lose");
    try s.say("once more");
    try expectContains(try heard(&s), try std.fmt.allocPrint(a, "\"content\":[" ++ image ++ "," ++ image ++ ",{{\"type\":\"text\",\"text\":\"This is our", .{ first, second }));
}

test "a pasted path that is no image stays a path" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show_vision });
    defer s.deinit();
    _ = s.h.paste("/no/such/file.png");
    try testing.expectEqualStrings("/no/such/file.png", s.app.input.text());
    try s.h.expectVisible("The image cannot be read");
}

test "a model that cannot see gets no image" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show });
    defer s.deinit();
    _ = try dropImage(&s, "a.png", "1");
    try s.say("look");
    try s.h.expectVisible("tiny cannot see images.");
    try testing.expectEqualStrings("[a.png] look", s.app.input.text());
    try testing.expectEqual(2, s.server.requests.items.len);
}

test "a refused image is explained" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show_vision, .{ .status = "400 Bad Request", .body = "{\"error\":\"No.\"}" } });
    defer s.deinit();
    _ = try dropImage(&s, "a.png", "1");
    try s.say("look");
    try s.h.expectVisible("Ollama: No.");
    try s.h.expectVisible("This may be because of an image");
}

test "each provider gets images in its own form" {
    const chat_mod = @import("chat.zig");
    const provider = @import("provider.zig");
    var chat: chat_mod.Chat = .init(testing.allocator);
    defer chat.deinit();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    (try chat.add(.user, "look")).images = &.{.{ .mime = "image/png", .data = "AAAA" }};
    const request: chat_mod.Request = .{ .model = "m", .system = "S", .context = 4096, .think = null, .tools = null };
    for ([_]struct { provider.Kind, []const u8 }{
        .{
            .ollama,
            \\{"role":"user","content":"look","images":["AAAA"]}
        },
        .{
            .anthropic,
            \\{"role":"user","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AAAA"}},{"type":"text","text":"look"}]}
        },
        .{
            .openai,
            \\{"role":"user","content":[{"type":"input_image","detail":"auto","image_url":"data:image/png;base64,AAAA"},{"type":"input_text","text":"look"}]}
        },
        .{
            .google,
            \\{"type":"user_input","content":[{"type":"image","mime_type":"image/png","data":"AAAA"},{"type":"text","text":"look"}]}
        },
        .{
            .mistral,
            \\{"role":"user","content":[{"type":"image_url","image_url":{"url":"data:image/png;base64,AAAA"}},{"type":"text","text":"look"}]}
        },
    }) |case| try expectContains(try provider.write(case[0], scratch.allocator(), &chat, request), case[1]);
}

test "tab title shows the folder, and a spinner during activity" {
    var s: Setup = undefined;
    try s.init(&.{
        tags,
        show,
        .{ .body = "{\"message\":{\"content\":\"Well\"},\"done\":false}\n", .hang = true },
        calls("write_file", "{\"path\":\"a.txt\",\"content\":\"hi\"}"),
        answer("Done."),
    });
    defer s.deinit();
    const folder = std.fs.path.basename(s.app.config.root);
    s.h.render();
    try testing.expectEqualStrings(folder, s.app.currentTitle());

    try s.h.send("go\r");
    try s.waitVisible("● Well");
    var expected: [264]u8 = undefined;
    const before = s.app.ticks;
    const frame1 = (zui.Spinner{ .counter = before }).currentFrame();
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{s} {s}", .{ frame1, folder }), s.app.currentTitle());

    _ = s.h.tick();
    s.h.render();
    try testing.expectEqual(before + 1, s.app.ticks);
    const frame2 = (zui.Spinner{ .counter = s.app.ticks }).currentFrame();
    try testing.expect(!std.mem.eql(u8, frame1, frame2));
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{s} {s}", .{ frame2, folder }), s.app.currentTitle());

    _ = s.h.press(.escape);
    _ = s.h.tick();
    s.h.render();
    try testing.expectEqualStrings(folder, s.app.currentTitle());

    try s.h.send("edit\r");
    try s.settle();
    try testing.expect(s.app.phase == .approving);
    s.h.render();
    try testing.expectEqualStrings(folder, s.app.currentTitle());
}

test "tab title handles home, root, and control bytes" {
    var buf: [264]u8 = undefined;
    var app: App = try .init(testing.allocator, testing.io, .{ .base = "http://127.0.0.1:1", .root = "/Users/alex", .folder = "~" });
    defer app.deinit();
    try testing.expectEqualStrings("~", app.tabTitle(&buf));

    app.config.root = "/";
    app.config.folder = "/";
    try testing.expectEqualStrings("/", app.tabTitle(&buf));

    app.config.root = "/tmp/bad\x07folder\x1bname";
    app.config.folder = "/tmp/bad\x07folder\x1bname";
    try testing.expectEqualStrings("badfoldername", app.tabTitle(&buf));
}

test "suspending clears the tab title until the next frame" {
    var s: Setup = undefined;
    try s.init(&.{ tags, show });
    defer s.deinit();
    const folder = std.fs.path.basename(s.app.config.root);
    s.h.render();
    try testing.expectEqualStrings(folder, s.app.currentTitle());
    _ = s.h.pressWith(.{ .char = 'z' }, .{ .ctrl = true });
    try testing.expectEqualStrings("", s.app.currentTitle());
    _ = s.h.tick();
    s.h.render();
    try testing.expectEqualStrings(folder, s.app.currentTitle());
}
