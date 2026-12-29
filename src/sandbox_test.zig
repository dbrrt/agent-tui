//! Runs commands in the sandbox of the real program. Left out where there is
//! no bubblewrap, unless AGENT_TUI_TEST_SANDBOX is `required`.

const std = @import("std");
const builtin = @import("builtin");
const paths = @import("paths");
const testing = std.testing;
const Io = std.Io;

const Setup = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    program: []const u8,
    root: []const u8,

    fn init(self: *Setup) !void {
        self.tmp = testing.tmpDir(.{});
        self.arena = .init(testing.allocator);
        errdefer self.deinit();
        const a = self.arena.allocator();
        const io = testing.io;
        self.program = try Io.Dir.cwd().realPathFileAlloc(io, paths.program, a);
        self.env = try testing.environ.createMap(a);
        const base = try self.tmp.dir.realPathFileAlloc(io, ".", a);
        const home = try std.fs.path.join(a, &.{ base, "home" });
        self.root = try std.fs.path.join(a, &.{ home, "project" });
        try self.tmp.dir.createDirPath(io, "home/project/.git/hooks");
        try self.tmp.dir.createDirPath(io, "home/bin");
        try self.write("home/secret", "s3cret");
        try self.write("home/project/.git/config", "[core]\n");
        try self.env.put("HOME", home);
        try self.env.put("PATH", try std.fmt.allocPrint(a, "{s}/bin:{s}", .{ home, self.env.get("PATH").? }));
        try self.env.put("MY_API_KEY", "s3cret");
        try self.env.put("XDG_CONFIG_HOME", try std.fs.path.join(a, &.{ base, "config" }));
        try self.env.put("XDG_STATE_HOME", try std.fs.path.join(a, &.{ base, "state" }));

        const required = std.mem.eql(u8, self.env.get("AGENT_TUI_TEST_SANDBOX") orelse "", "required");
        if (!required) {
            if (builtin.os.tag != .linux) return error.SkipZigTest;
            const probe = std.process.run(a, io, .{ .argv = &.{ "bwrap", "--unshare-all", "--ro-bind", "/", "/", "true" } }) catch return error.SkipZigTest;
            if (probe.term != .exited or probe.term.exited != 0) return error.SkipZigTest;
        }
    }

    fn deinit(self: *Setup) void {
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn write(self: *Setup, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn run(self: *Setup, script: []const u8) !std.process.RunResult {
        return std.process.run(self.arena.allocator(), testing.io, .{
            .argv = &.{ self.program, "sandbox", "bash", "-c", script },
            .cwd = .{ .path = self.root },
            .environ_map = &self.env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } },
        });
    }

    fn expect(self: *Setup, script: []const u8, code: u8, out: []const u8) !void {
        const result = try self.run(script);
        errdefer std.debug.print("\n{s}\ngave {any}, and said:\n{s}\n", .{ script, result.term, result.stderr });
        try testing.expectEqualStrings(out, result.stdout);
        try testing.expectEqual(std.process.Child.Term{ .exited = code }, result.term);
    }
};

test "only the project can be seen and written" {
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    try s.expect("echo new > file; cat file; pwd", 0, try std.fmt.allocPrint(s.arena.allocator(), "new\n{s}\n", .{s.root}));
    _ = try s.tmp.dir.statFile(testing.io, "home/project/file", .{});
    try s.expect("cat ~/secret 2>/dev/null; ls ~", 0, "bin\nproject\n");
    try s.expect("echo x 2>/dev/null > ~/bin/x || echo no; touch /usr/x 2>/dev/null || echo no; touch /etc/x 2>/dev/null || echo no", 0, "no\nno\nno\n");
    // What is written to the home directory lasts, but is not in the real one.
    try s.expect("echo cached > ~/.cache-of-mine", 0, "");
    try s.expect("cat ~/.cache-of-mine", 0, "cached\n");
    try testing.expectError(error.FileNotFound, s.tmp.dir.statFile(testing.io, "home/.cache-of-mine", .{}));
    try s.expect("env | grep -c s3cret; exit 3", 3, "0\n");
}

test "nothing is left behind that runs outside" {
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    try s.expect("echo x 2>/dev/null > .git/hooks/pre-commit || echo no; echo x 2>/dev/null >> .git/config || echo no; mv .git other 2>/dev/null || echo no; mv .git/hooks .git/h 2>/dev/null || echo no; rm -rf .git 2>/dev/null || echo no", 0, "no\nno\nno\nno\nno\n");
    // Commits still work.
    try s.expect("echo x > .git/index && cat .git/index", 0, "x\n");
}

test "the network ends at the proxy" {
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    // A server on this computer, which the sandbox must not reach.
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(testing.io, .{});
    defer server.deinit(testing.io);
    const a = s.arena.allocator();
    try s.expect(try std.fmt.allocPrint(a, "(exec 3<>/dev/tcp/127.0.0.1/{d}) 2>/dev/null || echo no", .{server.socket.address.getPort()}), 0, "no\n");
    try s.expect("(exec 3<>/dev/tcp/1.1.1.1/443) 2>/dev/null || echo no", 0, "no\n");
    const ask =
        \\ask() {{ exec 3<>/dev/tcp/127.0.0.1/8118; printf "$1 HTTP/1.1\r\n\r\n" >&3; head -1 <&3 | tr -d '\r'; }}
        \\ask '{s}'
    ;
    try s.expect(try std.fmt.allocPrint(a, ask, .{"CONNECT example.com:443"}), 0, "HTTP/1.1 403 Forbidden\n");
    try s.expect(try std.fmt.allocPrint(a, ask, .{"CONNECT github.com:22"}), 0, "HTTP/1.1 403 Forbidden\n");
    try s.expect(try std.fmt.allocPrint(a, ask, .{"nonsense"}), 0, "HTTP/1.1 400 Bad Request\n");
    // It is allowed, but there is no such host. No other network is needed.
    try s.write("config/agent-tui/sandbox.json", "{\"network\":{\"allow\":[\"agent-tui.invalid\"]}}");
    try s.expect(try std.fmt.allocPrint(a, ask, .{"CONNECT agent-tui.invalid:443"}), 0, "HTTP/1.1 502 Bad Gateway\n");
}

test "what the file allows" {
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    try s.write("home/ro/a", "1");
    try s.write("home/rw/a", "2");
    try s.write("config/agent-tui/sandbox.json", "{\"mounts\":[{\"path\":\"~/ro\"},{\"path\":\"~/rw\",\"mode\":\"rw\"},{\"path\":\"~/gone\"}],\"env\":[\"MY_API_KEY\"]}");
    try s.expect("cat ~/ro/a; echo 3 2>/dev/null > ~/ro/a || echo no; echo 3 > ~/rw/a; echo $MY_API_KEY", 0, "1no\ns3cret\n");
    try testing.expectEqualStrings("3\n", try s.tmp.dir.readFileAlloc(testing.io, "home/rw/a", s.arena.allocator(), .limited(10)));
}

test "calls to the kernel" {
    var s: Setup = undefined;
    try s.init();
    defer s.deinit();
    try s.expect("grep -E '^(Seccomp|NoNewPrivs|CapEff):' /proc/self/status | tr '\\t' ' '; unshare -U true 2>/dev/null || echo no", 0, "CapEff: 0000000000000000\nNoNewPrivs: 1\nSeccomp: 2\nno\n");
    // Threads and processes still work.
    try s.expect("for i in 1 2 3; do (echo $i) | cat; done", 0, "1\n2\n3\n");
}
