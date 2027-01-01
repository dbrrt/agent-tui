const std = @import("std");
const zui = @import("zui");
const app_mod = @import("app.zig");
const clean = @import("clean.zig");
const clipboard = @import("clipboard.zig");
const keys_mod = @import("keys.zig");
const mcp = @import("mcp.zig");
const ollama = @import("ollama.zig");
const sandbox_mod = @import("sandbox.zig");
const settings_mod = @import("settings.zig");
const App = app_mod.App;

const usage =
    \\Usage: agent-tui [--continue] [--model <name>] [--host <address>] [--context <tokens>]
    \\       agent-tui sandbox <command> [arguments]    Run a command in the sandbox
    \\
    \\A coding agent in your terminal, for models that run in Ollama or at one
    \\of 24 other providers, such as Anthropic, OpenAI and Google. It works on
    \\the current directory. Type /settings to choose the provider and set an
    \\API key.
    \\
    \\  -h, --help            Show this help
    \\  --version             Show the version
    \\  -c, --continue        Go on with the last conversation in this directory
    \\  -m, --model <name>    The model. Otherwise the one you chose last, or for
    \\                        Ollama $AGENT_TUI_MODEL or the first in its list
    \\  --host <address>      Use Ollama, at this address. Without it, Ollama is
    \\                        at $OLLAMA_HOST or 127.0.0.1:11434
    \\  --no-sandbox          Run commands without the sandbox
    \\  --context <tokens>    Size of the context. By default 32768 for Ollama,
    \\                        where more needs more memory, and at most 200000
    \\                        for the others. A size that you set for a model
    \\                        with /context comes first
    \\
;

const version = @import("build_options").version;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("agent-tui: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

/// A directory of ours in one of the user's, or null if there is no home.
fn userDir(arena: std.mem.Allocator, env: *const std.process.Environ.Map, variable: []const u8, in_home: []const u8) !?[]const u8 {
    if (env.get(variable)) |dir| if (std.fs.path.isAbsolute(dir)) return try std.fs.path.join(arena, &.{ dir, "agent-tui" });
    const home = env.get("HOME") orelse return null;
    if (!std.fs.path.isAbsolute(home)) return null;
    return try std.fs.path.join(arena, &.{ home, in_home, "agent-tui" });
}

fn startSandbox(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, root: []const u8, problems: *std.ArrayList([]const u8)) !sandbox_mod.Sandbox {
    var config: sandbox_mod.Config = .{};
    // Only the user's own. A project must not open its own box.
    if (try userDir(arena, env, "XDG_CONFIG_HOME", ".config")) |dir| {
        config = try sandbox_mod.readConfig(arena, io, try std.fs.path.join(arena, &.{ dir, "sandbox.json" }), env.get("HOME") orelse "", problems);
    }
    const state = try userDir(arena, env, "XDG_STATE_HOME", ".local/state");
    return .start(arena, io, .{
        .config = config,
        .root = root,
        .env = env,
        .home_store = if (state) |dir| try sandbox_mod.homeStore(arena, dir, root) else "",
    });
}

/// `agent-tui sandbox`, to try out what works in it.
fn runInSandbox(init: std.process.Init, argv: []const []const u8) !void {
    const arena = init.arena.allocator();
    if (argv.len == 0) fail("sandbox needs a command", .{});
    var problems: std.ArrayList([]const u8) = .empty;
    const root = try std.Io.Dir.cwd().realPathFileAlloc(init.io, ".", arena);
    const sandbox = try startSandbox(arena, init.io, init.environ_map, root, &problems);
    for (problems.items) |problem| std.debug.print("agent-tui: {s}\n", .{problem});
    const box = switch (sandbox) {
        .on => |box| box,
        .off => fail("the sandbox is turned off in sandbox.json", .{}),
        .broken => |reason| fail("{s}.", .{reason}),
    };
    var child = try std.process.spawn(init.io, .{ .argv = try box.command(arena, argv), .environ_map = &box.env });
    const term = try child.wait(init.io);
    sandbox.stop();
    std.process.exit(if (term == .exited) term.exited else 1);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const env = init.environ_map;
    const args = try init.minimal.args.toSlice(arena);

    if (args.len > 1 and std.mem.eql(u8, args[1], sandbox_mod.init_command)) {
        // Whatever is wrong here must not end in running without limits.
        const code = @import("sandbox_init.zig").run(io, args[2..]) catch |err| fail("the sandbox cannot be set up ({t})", .{err});
        std.process.exit(code);
    }
    if (args.len > 1 and std.mem.eql(u8, args[1], "sandbox")) return runInSandbox(init, args[2..]);

    var no_sandbox = false;
    var host = env.get("OLLAMA_HOST") orelse "";
    var model: []const u8 = "";
    var context: ?usize = null;
    var wants_ollama = false;
    var continues = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const is = struct {
            fn is(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.is;
        if (is(arg, "-h") or is(arg, "--help")) return std.Io.File.stdout().writeStreamingAll(io, usage);
        if (is(arg, "--version")) return std.Io.File.stdout().writeStreamingAll(io, version ++ "\n");
        if (is(arg, "-c") or is(arg, "--continue")) {
            continues = true;
            continue;
        }
        if (is(arg, "--no-sandbox")) {
            no_sandbox = true;
            continue;
        }
        const known = is(arg, "-m") or is(arg, "--model") or is(arg, "--host") or is(arg, "--context");
        if (!known) fail("unknown argument {s}, see --help", .{arg});
        i += 1;
        if (i == args.len) fail("{s} needs a value", .{arg});
        if (is(arg, "--host")) {
            host = args[i];
            wants_ollama = true;
        } else if (is(arg, "--context")) {
            const tokens = std.fmt.parseInt(usize, args[i], 10) catch 0;
            context = tokens;
            if (tokens < settings_mod.Context.min or tokens > settings_mod.Context.max) fail("--context needs a number of at least 4096", .{});
        } else model = args[i];
    }
    if (host.len == 0) host = "127.0.0.1";
    const base = ollama.baseUrl(arena, host) catch fail("{s} is not an address", .{host});

    const cwd = std.Io.Dir.cwd();
    const root = try cwd.realPathFileAlloc(io, ".", arena);
    const home = env.get("HOME") orelse "";
    const in_home = home.len > 1 and std.mem.startsWith(u8, root, home) and (root.len == home.len or root[home.len] == '/');
    const state = try userDir(arena, env, "XDG_STATE_HOME", ".local/state");
    var servers: std.ArrayList(mcp.Config) = .empty;
    var problems: std.ArrayList([]const u8) = .empty;
    var keys: keys_mod.Keys = .{};
    var settings: settings_mod.Settings = .{};
    var settings_file: []const u8 = "";
    // The user's own come first, so that a project cannot replace them.
    if (try userDir(arena, env, "XDG_CONFIG_HOME", ".config")) |dir| {
        try mcp.readConfig(arena, io, try std.fs.path.join(arena, &.{ dir, "mcp.json" }), false, &servers, &problems);
        try keys_mod.readConfig(arena, io, try std.fs.path.join(arena, &.{ dir, "keys.json" }), &keys, &problems);
        const path = try std.fs.path.join(arena, &.{ dir, "settings.json" });
        if (settings_mod.load(arena, io, path)) |loaded| {
            settings = loaded;
            settings_file = path;
        } else |err| try problems.append(arena, try std.fmt.allocPrint(arena, "Cannot read {s} ({t}). It is left as it is, and what you set is not saved.", .{ path, err }));
    }
    try mcp.readConfig(arena, io, ".mcp.json", true, &servers, &problems);
    const sandbox = if (no_sandbox) .off else try startSandbox(arena, io, env, root, &problems);
    defer sandbox.stop();
    if (wants_ollama) settings.provider = .ollama;
    if (model.len == 0 and settings.provider == .ollama) model = env.get("AGENT_TUI_MODEL") orelse "";
    var config: app_mod.Config = .{
        .base = base,
        .settings = settings,
        .settings_file = settings_file,
        .model = model,
        .context = context orelse 32 * 1024,
        .context_given = context != null,
        .root = root,
        .folder = if (in_home) try std.fmt.allocPrint(arena, "~{s}", .{root[home.len..]}) else root,
        .state = state orelse "",
        .continues = continues,
        .servers = servers.items,
        .problems = problems.items,
        .environ = env,
        .keys = keys,
        .clipboard = try .detect(arena, env),
        .sandbox = sandbox,
        .terminal_title = true,
    };
    for ([_][]const u8{ "AGENTS.md", "CLAUDE.md" }) |name| {
        const text = cwd.readFileAlloc(io, name, arena, .limited(1024 * 1024)) catch continue;
        // A quarter of the context at most.
        config.instructions = try clean.clipped(arena, try clean.plain(arena, text), config.context);
        config.instructions_file = name;
        break;
    }

    var app: App = try .init(init.gpa, io, config);
    defer app.deinit();
    zui.run(App, &app, .{
        .allocator = init.gpa,
        .io = io,
        .mouse = true,
        .mouse_motion = true,
        .paste = true,
        .kitty_keys = true,
        .colors = .detect(env),
        .symbols = .detect(env),
    }) catch |err| switch (err) {
        error.NotATerminal => {
            std.debug.print("agent-tui: needs an interactive terminal\n", .{});
            std.process.exit(1);
        },
        else => return err,
    };
}

test {
    _ = clean;
    _ = clipboard;
    _ = keys_mod;
    _ = @import("image.zig");
    _ = ollama;
    _ = app_mod;
    _ = mcp;
    _ = settings_mod;
    _ = @import("claude.zig");
    _ = sandbox_mod;
    _ = @import("sandbox_init.zig");
    _ = @import("client.zig");
    _ = @import("compatible.zig");
    _ = @import("provider.zig");
    _ = @import("chat.zig");
    _ = @import("store.zig");
    _ = @import("tools.zig");
    _ = @import("transcript.zig");
}
