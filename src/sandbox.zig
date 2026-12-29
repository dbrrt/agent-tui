//! Runs programs in a box made by bubblewrap: only the project can be
//! written, the rest of the home directory is not there, and the network goes
//! no further than a list of domains.
//!
//! The box has no network of its own. A proxy in this process listens on a
//! socket that is put into the box, and connects to what is on the list. In
//! the box, a second copy of this program passes a local port on to that
//! socket, and starts the command. See `sandbox_init.zig`.
//!
//! This limits what a mistaken or misled model can do. It is no defense
//! against someone who knows a hole in the kernel.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;

/// The first argument with which this program starts itself in the box.
pub const init_command = "__sandbox-init";
const inside_dir = "/run/agent-tui";
pub const inside_program = inside_dir ++ "/agent-tui";
pub const inside_socket = inside_dir ++ "/net/proxy";
pub const port = 8118;
const proxy_url = std.fmt.comptimePrint("http://127.0.0.1:{d}", .{port});

/// Where most programs get what they are built from.
const usual_domains = [_][]const u8{
    "github.com",
    "api.github.com",
    "codeload.github.com",
    "*.githubusercontent.com",
    "registry.npmjs.org",
    "registry.yarnpkg.com",
    "pypi.org",
    "files.pythonhosted.org",
    "crates.io",
    "index.crates.io",
    "static.crates.io",
    "proxy.golang.org",
    "sum.golang.org",
    "ziglang.org",
};

/// Nothing else of the environment gets in, as there may be keys in it.
const usual_variables = [_][]const u8{ "PATH", "HOME", "USER", "LOGNAME", "SHELL", "LANG", "LANGUAGE", "TERM", "COLORTERM", "NO_COLOR", "TZ" };

/// What of the system can be read, if it is there.
const system_paths = [_][]const u8{ "/usr", "/bin", "/sbin", "/lib", "/lib32", "/lib64", "/libx32", "/etc", "/opt", "/nix", "/snap", "/home/linuxbrew" };

/// Parts of the project that programs outside of the box run commands from.
const guarded = [_]struct { dir: []const u8, inside: []const []const u8 }{
    .{ .dir = ".git", .inside = &.{ "hooks", "config" } },
    .{ .dir = ".claude", .inside = &.{ "settings.json", "settings.local.json" } },
};

pub const Mount = struct {
    path: []const u8,
    dest: []const u8 = "",
    writable: bool = false,
};

/// What the user's file says.
pub const Config = struct {
    enabled: bool = true,
    domains: []const []const u8 = &usual_domains,
    mounts: []const Mount = &.{},
    variables: []const []const u8 = &.{},
};

/// Reads the file. If it cannot be used, the box is as tight as without it.
pub fn readConfig(arena: Allocator, io: Io, path: []const u8, home: []const u8, problems: *std.ArrayList([]const u8)) !Config {
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try problems.append(arena, try std.fmt.allocPrint(arena, "Cannot read {s} ({t}).", .{ path, err }));
            return .{};
        },
    };
    return parseConfig(arena, text, path, home, problems);
}

fn parseConfig(arena: Allocator, text: []const u8, path: []const u8, home: []const u8, problems: *std.ArrayList([]const u8)) !Config {
    const File = struct {
        enabled: bool = true,
        network: struct { allow: []const []const u8 = &.{}, defaults: bool = true } = .{},
        mounts: []const struct { path: []const u8, mode: enum { ro, rw } = .ro, dest: []const u8 = "" } = &.{},
        env: []const []const u8 = &.{},
    };
    // Unknown fields are refused, since a typo could leave something open.
    const file = std.json.parseFromSliceLeaky(File, arena, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try problems.append(arena, try std.fmt.allocPrint(arena, "{s} is not valid ({t}). The sandbox is as it is without it.", .{ path, err }));
            return .{};
        },
    };
    var domains: std.ArrayList([]const u8) = .empty;
    if (file.network.defaults) try domains.appendSlice(arena, &usual_domains);
    for (file.network.allow) |domain| {
        if (isDomain(domain)) try domains.append(arena, try std.ascii.allocLowerString(arena, domain)) else try problems.append(arena, try std.fmt.allocPrint(arena, "{f} in {s} is not a domain. It is written like example.com or *.example.com.", .{ std.json.fmt(domain, .{}), path }));
    }
    var mounts: std.ArrayList(Mount) = .empty;
    for (file.mounts) |mount| {
        const from = try inHome(arena, mount.path, home);
        const dest = if (mount.dest.len > 0) try inHome(arena, mount.dest, home) else from;
        if (std.fs.path.isAbsolute(from) and std.fs.path.isAbsolute(dest)) {
            try mounts.append(arena, .{ .path = from, .dest = dest, .writable = mount.mode == .rw });
        } else try problems.append(arena, try std.fmt.allocPrint(arena, "{f} in {s} has to be a whole path, or start with ~/.", .{ std.json.fmt(mount.path, .{}), path }));
    }
    return .{ .enabled = file.enabled, .domains = domains.items, .mounts = mounts.items, .variables = file.env };
}

fn inHome(arena: Allocator, path: []const u8, home: []const u8) ![]const u8 {
    if (std.mem.eql(u8, path, "~")) return home;
    return if (std.mem.startsWith(u8, path, "~/")) std.fs.path.join(arena, &.{ home, path[2..] }) else path;
}

fn isDomain(text: []const u8) bool {
    const name = if (std.mem.startsWith(u8, text, "*.")) text[2..] else text;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-') return false;
    return name.len > 0 and name[0] != '.' and std.mem.indexOfScalar(u8, name, '.') != null;
}

fn isAllowed(domains: []const []const u8, host: []const u8) bool {
    const name = std.mem.trimEnd(u8, host, ".");
    if (name.len == 0) return false;
    for (domains) |domain| {
        if (std.mem.startsWith(u8, domain, "*.")) {
            if (name.len > domain.len - 1 and std.ascii.endsWithIgnoreCase(name, domain[1..])) return true;
        } else if (std.ascii.eqlIgnoreCase(name, domain)) return true;
    }
    return false;
}

fn isWithin(path: []const u8, dir: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    return path.len == dir.len or dir[dir.len - 1] == '/' or path[dir.len] == '/';
}

/// Where the home directory in the box of a project is kept, so that caches
/// last. Nothing outside of the box uses it.
pub fn homeStore(arena: Allocator, state: []const u8, root: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(root, &digest, .{});
    return std.fmt.allocPrint(arena, "{s}/sandbox/{x}", .{ state, digest[0..12] });
}

/// How programs are started.
pub const Sandbox = union(enum) {
    /// The user does not want one.
    off,
    /// There should be one, but it does not work, for this reason.
    broken: []const u8,
    on: *Box,

    /// Starts the proxy and tries the box out. `arena` has to outlive it.
    pub fn start(arena: Allocator, io: Io, options: Options) !Sandbox {
        if (!options.config.enabled) return .off;
        if (builtin.os.tag != .linux) return .{ .broken = "There is no sandbox for this system yet" };
        const box = try arena.create(Box);
        box.* = .{ .arena = arena, .io = io, .options = options };
        box.open() catch |err| {
            box.close();
            return .{ .broken = try std.fmt.allocPrint(arena, "The sandbox cannot be set up ({t})", .{err}) };
        };
        if (try box.problem()) |reason| {
            box.close();
            return .{ .broken = reason };
        }
        return .{ .on = box };
    }

    pub fn stop(self: Sandbox) void {
        if (self == .on) self.on.close();
    }

    /// What to say instead of running something.
    pub fn refusal(self: Sandbox, arena: Allocator) !?[]const u8 {
        return if (self == .broken) try std.fmt.allocPrint(arena, "{s}. Commands do not run without it, unless agent-tui is started with --no-sandbox.", .{self.broken}) else null;
    }
};

pub const Options = struct {
    config: Config = .{},
    /// The real path of the project.
    root: []const u8,
    env: *const EnvMap,
    /// Where the home directory in the box is kept, or empty to forget it.
    home_store: []const u8 = "",
    extra: Extra = .{},
};

/// More that a program needs, for a box of its own.
pub const Extra = struct {
    mounts: []const Mount = &.{},
    domains: []const []const u8 = &.{},
    variables: []const []const u8 = &.{},
};

pub const Box = struct {
    arena: Allocator,
    io: Io,
    options: Options,
    program: []const u8 = "",
    /// Holds the socket.
    dir: []const u8 = "",
    env: EnvMap = undefined,
    proxy: Proxy = undefined,
    proxy_runs: bool = false,

    fn open(box: *Box) !void {
        const arena = box.arena;
        const env = box.options.env;
        box.program = try std.process.executablePathAlloc(box.io, arena);
        box.env = .init(arena);
        var variables = env.iterator();
        while (variables.next()) |entry| {
            const name = entry.key_ptr.*;
            const wanted = for (usual_variables) |known| {
                if (std.mem.eql(u8, known, name)) break true;
            } else for (box.options.config.variables) |known| {
                if (std.mem.eql(u8, known, name)) break true;
            } else for (box.options.extra.variables) |known| {
                if (std.mem.eql(u8, known, name)) break true;
            } else std.mem.startsWith(u8, name, "LC_");
            if (wanted) try box.env.put(name, entry.value_ptr.*);
        }
        for ([_][]const u8{ "HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy" }) |name| try box.env.put(name, proxy_url);
        for ([_][]const u8{ "NO_PROXY", "no_proxy" }) |name| try box.env.put(name, "localhost,127.0.0.1");
        try box.env.put("AGENT_TUI_SANDBOX", "1");

        var random: [8]u8 = undefined;
        box.io.random(&random);
        // The path of a socket has to be short.
        const base = env.get("XDG_RUNTIME_DIR") orelse "/tmp";
        const dir = try std.fmt.allocPrint(arena, "{s}/agent-tui-{x}", .{ if (std.fs.path.isAbsolute(base) and base.len < 60) base else "/tmp", random });
        try Io.Dir.createDirAbsolute(box.io, dir, .fromMode(0o700));
        box.dir = dir;
        if (box.options.home_store.len > 0) _ = try Io.Dir.cwd().createDirPathStatus(box.io, box.options.home_store, .fromMode(0o700));
        try box.proxy.start(box.io, try std.fs.path.join(arena, &.{ dir, "proxy" }), try std.mem.concat(arena, []const u8, &.{ box.options.config.domains, box.options.extra.domains }));
        box.proxy_runs = true;
    }

    fn close(box: *Box) void {
        if (box.proxy_runs) box.proxy.stop();
        if (box.dir.len > 0) Io.Dir.cwd().deleteTree(box.io, box.dir) catch {};
    }

    /// Why nothing can run in the box, or null.
    fn problem(box: *Box) !?[]const u8 {
        const home = box.options.env.get("HOME") orelse "";
        if (box.options.root.len < 2 or (home.len > 1 and isWithin(home, box.options.root)))
            return "The sandbox cannot hide the home directory while it is the project. Start agent-tui in a directory below it";
        const argv = try box.command(box.arena, &.{"true"});
        const result = std.process.run(box.arena, box.io, .{
            .argv = argv,
            .environ_map = &box.env,
            .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        }) catch |err| return switch (err) {
            error.FileNotFound => "The sandbox needs bubblewrap, which is not installed. It is the package bubblewrap in most distributions",
            else => try std.fmt.allocPrint(box.arena, "bubblewrap does not start ({t})", .{err}),
        };
        if (result.term == .exited and result.term.exited == 0) return null;
        const said = std.mem.trim(u8, result.stderr, " \n");
        return try std.fmt.allocPrint(box.arena, "The sandbox does not work here ({s})", .{if (said.len > 0) said else "bubblewrap failed"});
    }

    fn exists(box: *const Box, path: []const u8) bool {
        Io.Dir.cwd().access(box.io, path, .{}) catch return false;
        return true;
    }

    /// The arguments that run `argv` in the box. The environment to start it
    /// with is `env`.
    pub fn command(box: *const Box, arena: Allocator, argv: []const []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        const add = struct {
            fn add(list: *std.ArrayList([]const u8), a: Allocator, words: []const []const u8) !void {
                try list.appendSlice(a, words);
            }
        }.add;
        const root = box.options.root;
        const home = box.options.env.get("HOME") orelse "";
        try add(&out, arena, &.{ "bwrap", "--unshare-all", "--die-with-parent", "--new-session", "--cap-drop", "ALL", "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp", "--tmpfs", "/run" });
        for (system_paths) |path| {
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            if (Io.Dir.readLinkAbsolute(box.io, path, &buffer)) |n| {
                try add(&out, arena, &.{ "--symlink", try arena.dupe(u8, buffer[0..n]), path });
            } else |_| if (box.exists(path)) try add(&out, arena, &.{ "--ro-bind", path, path });
        }
        if (home.len > 1) {
            if (box.options.home_store.len > 0) try add(&out, arena, &.{ "--bind", box.options.home_store, home }) else try add(&out, arena, &.{ "--tmpfs", home });
            // Where the user's own programs are.
            var paths = std.mem.tokenizeScalar(u8, box.options.env.get("PATH") orelse "", ':');
            while (paths.next()) |path| {
                if (path.len > home.len and isWithin(path, home) and !isWithin(root, path) and box.exists(path)) try add(&out, arena, &.{ "--ro-bind", path, path });
            }
        }
        for ([_][]const Mount{ box.options.config.mounts, box.options.extra.mounts }) |mounts| for (mounts) |mount| {
            const dest = if (mount.dest.len > 0) mount.dest else mount.path;
            // Those that are not there are left out.
            try add(&out, arena, &.{ if (mount.writable) "--bind-try" else "--ro-bind-try", mount.path, dest });
        };
        try add(&out, arena, &.{ "--bind", root, root });
        for (guarded) |guard| {
            const dir = try std.fs.path.join(arena, &.{ root, guard.dir });
            // In a work tree it is a file, that only says where the rest is.
            const stat = Io.Dir.cwd().statFile(box.io, dir, .{ .follow_symlinks = false }) catch continue;
            if (stat.kind != .directory) {
                try add(&out, arena, &.{ "--ro-bind-try", dir, dir });
                continue;
            }
            // A mount cannot be moved away to put something else there.
            try add(&out, arena, &.{ "--bind", dir, dir });
            for (guard.inside) |name| {
                const path = try std.fs.path.join(arena, &.{ dir, name });
                if (box.exists(path)) try add(&out, arena, &.{ "--ro-bind", path, path });
            }
        }
        try add(&out, arena, &.{ "--ro-bind", box.program, inside_program, "--ro-bind", box.dir, inside_dir ++ "/net", "--chdir", root, "--", inside_program, init_command });
        try add(&out, arena, argv);
        return out.items;
    }
};

/// Connects to the domains on a list, for those who can reach its socket.
pub const Proxy = struct {
    io: Io,
    domains: []const []const u8,
    server: Io.net.Server,
    future: Io.Future(void),

    const max_head = 64 * 1024;

    fn start(self: *Proxy, io: Io, path: []const u8, domains: []const []const u8) !void {
        const address: Io.net.UnixAddress = try .init(path);
        self.* = .{ .io = io, .domains = domains, .server = try address.listen(io, .{}), .future = undefined };
        errdefer self.server.deinit(io);
        self.future = try io.concurrent(serve, .{self});
    }

    fn stop(self: *Proxy) void {
        self.future.cancel(self.io);
        self.server.deinit(self.io);
    }

    fn serve(self: *Proxy) void {
        var connections: Io.Group = .init;
        defer connections.cancel(self.io);
        while (true) {
            const client = self.server.accept(self.io) catch |err| switch (err) {
                error.Canceled => return,
                else => {
                    self.io.sleep(.fromMilliseconds(100), .awake) catch return;
                    continue;
                },
            };
            connections.concurrent(self.io, handle, .{ self, client }) catch client.close(self.io);
        }
    }

    fn handle(self: *Proxy, client: Io.net.Stream) Io.Cancelable!void {
        defer client.close(self.io);
        self.answer(client) catch |err| if (err == error.Canceled) return error.Canceled;
    }

    fn answer(self: *Proxy, client: Io.net.Stream) !void {
        const io = self.io;
        var read_buffer: [max_head]u8 = undefined;
        var write_buffer: [1024]u8 = undefined;
        var reader = client.reader(io, &read_buffer);
        var writer = client.writer(io, &write_buffer);
        const out = &writer.interface;
        // All of the head has to fit into the buffer.
        var size: usize = 0;
        const head = while (true) {
            if (std.mem.indexOf(u8, reader.interface.buffered(), "\r\n\r\n")) |end| break reader.interface.buffered()[0 .. end + 4];
            size = reader.interface.buffered().len;
            if (size == read_buffer.len) return;
            _ = try reader.interface.peekGreedy(size + 1);
        };
        const target = Target.parse(head) orelse return refuse(out, "400 Bad Request", "This is not a request for a proxy.\n");
        // Other ports would open what runs next to a web server.
        if (!isAllowed(self.domains, target.host) or (target.port != 443 and target.port != 80)) {
            var text: [400]u8 = undefined;
            return refuse(out, "403 Forbidden", std.fmt.bufPrint(&text, "The sandbox of agent-tui does not allow {s}:{d}. The user can add it to sandbox.json.\n", .{ target.host, target.port }) catch "Not allowed.\n");
        }
        const upstream = connect(io, target.host, target.port) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            return refuse(out, "502 Bad Gateway", "The sandbox of agent-tui cannot connect to it.\n");
        };
        defer upstream.close(io);
        if (target.is_tunnel) {
            reader.interface.toss(head.len);
            try out.writeAll("HTTP/1.1 200 Connection established\r\n\r\n");
            try out.flush();
        }
        try relay(io, client, &reader.interface, upstream);
    }

    /// Asks the resolver of the system, which knows about VPNs and
    /// /etc/hosts. That of Zig gives up on names with many addresses.
    fn connect(io: Io, host: []const u8, wanted_port: u16) !Io.net.Stream {
        var memory: [32 * 1024]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&memory);
        const result = std.process.run(fixed.allocator(), io, .{
            .argv = &.{ "getent", "ahosts", "--", host },
            .stdout_limit = .limited(8 * 1024),
            .timeout = .{ .duration = .{ .raw = .fromSeconds(15), .clock = .awake } },
        }) catch |err| switch (err) {
            error.FileNotFound => {
                const name: Io.net.HostName = try .init(host);
                return name.connect(io, wanted_port, .{ .mode = .stream });
            },
            else => |e| return e,
        };
        var last: anyerror = error.UnknownHostName;
        var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
        while (lines.next()) |line| {
            // Each address is there once for each kind of socket.
            if (std.mem.indexOf(u8, line, "STREAM") == null) continue;
            const text = line[0 .. std.mem.indexOfScalar(u8, line, ' ') orelse continue];
            const address = Io.net.IpAddress.parse(text, wanted_port) catch continue;
            return address.connect(io, .{ .mode = .stream }) catch |err| {
                if (err == error.Canceled) return err;
                last = err;
                continue;
            };
        }
        return last;
    }

    fn refuse(out: *Io.Writer, status: []const u8, body: []const u8) !void {
        try out.print("HTTP/1.1 {s}\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, body.len, body });
        try out.flush();
    }

    const Target = struct {
        host: []const u8,
        port: u16,
        is_tunnel: bool,

        fn parse(head: []const u8) ?Target {
            const line = head[0 .. std.mem.indexOf(u8, head, "\r\n") orelse return null];
            var words = std.mem.splitScalar(u8, line, ' ');
            const is_tunnel = std.mem.eql(u8, words.first(), "CONNECT");
            const url = words.next() orelse return null;
            const authority = if (is_tunnel) url else plain: {
                const start_text = "http://";
                if (!std.ascii.startsWithIgnoreCase(url, start_text)) return null;
                const rest = url[start_text.len..];
                break :plain rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
            };
            // Names only, since an address says nothing about whose it is.
            const colon = std.mem.indexOfScalar(u8, authority, ':');
            const host = authority[0 .. colon orelse authority.len];
            for (host) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-' and byte != '_') return null;
            if (host.len == 0 or host.len > 253) return null;
            const wanted: u16 = if (colon) |at| std.fmt.parseInt(u16, authority[at + 1 ..], 10) catch return null else if (is_tunnel) 443 else 80;
            return .{ .host = host, .port = wanted, .is_tunnel = is_tunnel };
        }
    };
};

/// Passes on what comes in from either side until both are done. `reader` is
/// that of `a`, and may already hold something.
pub fn relay(io: Io, a: Io.net.Stream, reader: *Io.Reader, b: Io.net.Stream) !void {
    var buffer: [16 * 1024]u8 = undefined;
    var other = b.reader(io, &buffer);
    var back = try io.concurrent(pass, .{ io, &other.interface, a });
    defer back.cancel(io);
    pass(io, reader, b);
    back.await(io);
}

fn pass(io: Io, from: *Io.Reader, to: Io.net.Stream) void {
    var writer = to.writer(io, &.{});
    while (true) {
        const bytes = from.peekGreedy(1) catch break;
        writer.interface.writeAll(bytes) catch break;
        from.toss(bytes.len);
    }
    // The other direction may still have something to say.
    to.shutdown(io, .send) catch {};
}

const testing = std.testing;

test "domains" {
    const domains = [_][]const u8{ "example.com", "*.example.org" };
    for ([_][]const u8{ "example.com", "EXAMPLE.com", "example.com.", "a.example.org", "a.b.example.org" }) |host| try testing.expect(isAllowed(&domains, host));
    for ([_][]const u8{ "", ".", "evil.com", "a.example.com", "example.org", ".example.org", "notexample.org", "example.com.evil.com" }) |host| try testing.expect(!isAllowed(&domains, host));
    for ([_][]const u8{ "example.com", "*.a-b.example" }) |text| try testing.expect(isDomain(text));
    for ([_][]const u8{ "", "*", "*.", "*.com", "com", "https://a.com", "a.*.com", ".a.com", "a.com:22" }) |text| try testing.expect(!isDomain(text));
}

test "what a client asks for" {
    const Case = struct { []const u8, ?[]const u8, u16 };
    for ([_]Case{
        .{ "CONNECT a.com:443 HTTP/1.1\r\n\r\n", "a.com", 443 },
        .{ "CONNECT a.com HTTP/1.1\r\n\r\n", "a.com", 443 },
        .{ "GET http://a.com/x?y=http://b.com HTTP/1.1\r\n\r\n", "a.com", 80 },
        .{ "GET http://a.com:81?x HTTP/1.1\r\n\r\n", "a.com", 81 },
        .{ "GET /x HTTP/1.1\r\n\r\n", null, 0 },
        .{ "GET http://a.com@b.com/ HTTP/1.1\r\n\r\n", null, 0 },
        .{ "GET http://a.com:80@b.com/ HTTP/1.1\r\n\r\n", null, 0 },
        .{ "CONNECT [::1]:443 HTTP/1.1\r\n\r\n", null, 0 },
        .{ "\r\n\r\n", null, 0 },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const target = Proxy.Target.parse(case[0]);
        if (case[1]) |host| {
            try testing.expectEqualStrings(host, target.?.host);
            try testing.expectEqual(case[2], target.?.port);
        } else try testing.expectEqual(null, target);
    }
}

test "the file" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problems: std.ArrayList([]const u8) = .empty;
    const config = try parseConfig(a,
        \\{"network": {"allow": ["Example.com", "nope"], "defaults": false}, "mounts": [{"path": "~/x"}, {"path": "/y", "mode": "rw", "dest": "~/y"}, {"path": "z"}], "env": ["FOO"]}
    , "sandbox.json", "/home/me", &problems);
    try testing.expectEqual(1, config.domains.len);
    try testing.expectEqualStrings("example.com", config.domains[0]);
    try testing.expectEqual(2, config.mounts.len);
    try testing.expectEqualStrings("/home/me/x", config.mounts[0].dest);
    try testing.expect(!config.mounts[0].writable and config.mounts[1].writable);
    try testing.expectEqualStrings("/home/me/y", config.mounts[1].dest);
    try testing.expectEqual(2, problems.items.len);
    // A mistake does not open it.
    for ([_][]const u8{ "{\"enabled\": false", "{\"enabled\": false, \"netwrok\": {}}" }) |bad| {
        try testing.expect((try parseConfig(a, bad, "sandbox.json", "/home/me", &problems)).enabled);
    }
    try testing.expectEqual(4, problems.items.len);
    try testing.expect(!(try parseConfig(a, "{\"enabled\": false}", "sandbox.json", "/home/me", &problems)).enabled);
}
