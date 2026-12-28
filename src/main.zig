const std = @import("std");
const zui = @import("zui");
const app_mod = @import("app.zig");
const clean = @import("clean.zig");
const clipboard = @import("clipboard.zig");
const keys_mod = @import("keys.zig");
const mcp = @import("mcp.zig");
const ollama = @import("ollama.zig");
const App = app_mod.App;

const usage =
    \\Usage: agent-tui [--continue] [--model <name>] [--host <address>] [--context <tokens>]
    \\
    \\A coding agent in your terminal, for models that run in Ollama. It works on
    \\the current directory.
    \\
    \\  -h, --help            Show this help
    \\  --version             Show the version
    \\  -c, --continue        Go on with the last conversation in this directory
    \\  -m, --model <name>    The model, or $AGENT_TUI_MODEL. Otherwise the first
    \\                        one that Ollama lists
    \\  --host <address>      Where Ollama is, or $OLLAMA_HOST. Otherwise
    \\                        127.0.0.1:11434
    \\  --context <tokens>    Size of the context, 32768 by default. More needs
    \\                        more memory
    \\
;

const version = "0.1.0";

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

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const env = init.environ_map;
    const args = try init.minimal.args.toSlice(arena);

    var host = env.get("OLLAMA_HOST") orelse "";
    var model = env.get("AGENT_TUI_MODEL") orelse "";
    var context: usize = 32 * 1024;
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
        const known = is(arg, "-m") or is(arg, "--model") or is(arg, "--host") or is(arg, "--context");
        if (!known) fail("unknown argument {s}, see --help", .{arg});
        i += 1;
        if (i == args.len) fail("{s} needs a value", .{arg});
        if (is(arg, "--host")) {
            host = args[i];
        } else if (is(arg, "--context")) {
            context = std.fmt.parseInt(usize, args[i], 10) catch 0;
            if (context < 4096 or context > 16 * 1024 * 1024) fail("--context needs a number of at least 4096", .{});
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
    // The user's own come first, so that a project cannot replace them.
    if (try userDir(arena, env, "XDG_CONFIG_HOME", ".config")) |dir| {
        try mcp.readConfig(arena, io, try std.fs.path.join(arena, &.{ dir, "mcp.json" }), false, &servers, &problems);
        try keys_mod.readConfig(arena, io, try std.fs.path.join(arena, &.{ dir, "keys.json" }), &keys, &problems);
    }
    try mcp.readConfig(arena, io, ".mcp.json", true, &servers, &problems);
    var config: app_mod.Config = .{
        .base = base,
        .model = model,
        .context = context,
        .root = root,
        .folder = if (in_home) try std.fmt.allocPrint(arena, "~{s}", .{root[home.len..]}) else root,
        .state = state orelse "",
        .continues = continues,
        .servers = servers.items,
        .problems = problems.items,
        .environ = env,
        .keys = keys,
        .clipboard = try .detect(arena, env),
    };
    for ([_][]const u8{ "AGENTS.md", "CLAUDE.md" }) |name| {
        const text = cwd.readFileAlloc(io, name, arena, .limited(1024 * 1024)) catch continue;
        // A quarter of the context at most.
        config.instructions = try clean.clipped(arena, try clean.plain(arena, text), context);
        config.instructions_file = name;
        break;
    }

    var app: App = try .init(init.gpa, io, config);
    defer app.deinit();
    zui.run(App, &app, .{
        .allocator = init.gpa,
        .io = io,
        .mouse = true,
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
    _ = ollama;
    _ = app_mod;
    _ = mcp;
    _ = @import("chat.zig");
    _ = @import("store.zig");
    _ = @import("tools.zig");
    _ = @import("transcript.zig");
}
