//! What the model can do to the project: read, search, edit and run commands.

const std = @import("std");
const zui = @import("zui");
const clean = @import("clean.zig");
const mcp = @import("mcp.zig");
const Sandbox = @import("sandbox.zig").Sandbox;
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Tool = enum { read_file, list_files, search, write_file, edit_file, bash };

pub const Call = struct {
    name: []const u8,
    /// A JSON object.
    args: []const u8,
    /// What a hosted provider calls it by, or empty.
    id: []const u8 = "",

    pub fn tool(self: Call) ?Tool {
        return std.meta.stringToEnum(Tool, self.name);
    }
};

pub const Result = struct { text: []const u8, ok: bool = true };

/// Bytes of a result that go to the model.
pub const max_result = 16 * 1024;
const max_file = 10 * 1024 * 1024;
const max_output = 4 * 1024 * 1024;
const max_listed = 200;

const ReadArgs = struct { path: []const u8, offset: usize = 1, limit: usize = 500 };
const ListArgs = struct { path: []const u8 = ".", pattern: []const u8 = "" };
const SearchArgs = struct { pattern: []const u8, path: []const u8 = "." };
const WriteArgs = struct { path: []const u8, content: []const u8 };
const EditArgs = struct { path: []const u8, old_string: []const u8, new_string: []const u8, replace_all: bool = false };
const BashArgs = struct { command: []const u8, timeout: u32 = 120 };

const read_schemas =
    \\{"type":"function","function":{"name":"read_file","description":"Read a text file. Lines are numbered, and the number and tab are not part of the file.","parameters":{"type":"object","required":["path"],"properties":{"path":{"type":"string","description":"Path, relative to the working directory"},"offset":{"type":"integer","description":"First line to read, from 1"},"limit":{"type":"integer","description":"How many lines to read, 500 by default"}}}}},
    \\{"type":"function","function":{"name":"list_files","description":"List files below a directory, without hidden and build directories.","parameters":{"type":"object","properties":{"path":{"type":"string","description":"Directory, the working directory by default"},"pattern":{"type":"string","description":"Glob such as *.zig or src/**/*.ts"}}}}},
    \\{"type":"function","function":{"name":"search","description":"Search file contents with an extended regular expression. Returns path:line:text.","parameters":{"type":"object","required":["pattern"],"properties":{"pattern":{"type":"string"},"path":{"type":"string","description":"File or directory, the working directory by default"}}}}}
;
const write_schemas =
    \\,{"type":"function","function":{"name":"edit_file","description":"Replace text in a file. old_string must match the file exactly, including indentation, and occur once unless replace_all is set. Read the file first.","parameters":{"type":"object","required":["path","old_string","new_string"],"properties":{"path":{"type":"string"},"old_string":{"type":"string"},"new_string":{"type":"string"},"replace_all":{"type":"boolean"}}}}},
    \\{"type":"function","function":{"name":"write_file","description":"Create a file or replace all of it. Prefer edit_file for changes to a file that exists.","parameters":{"type":"object","required":["path","content"],"properties":{"path":{"type":"string"},"content":{"type":"string"}}}}},
    \\{"type":"function","function":{"name":"bash","description":"Run a shell command in the working directory and return its output. There is no terminal and no input.","parameters":{"type":"object","required":["command"],"properties":{"command":{"type":"string"},"timeout":{"type":"integer","description":"Seconds, 120 by default and at most 600"}}}}}
;

/// Tool definitions for the request, as a JSON array.
pub fn schemas(read_only: bool) []const u8 {
    return if (read_only) "[" ++ read_schemas ++ "]" else "[" ++ read_schemas ++ write_schemas ++ "]";
}

fn parse(comptime T: type, arena: Allocator, call: Call) !T {
    return std.json.parseFromSliceLeaky(T, arena, call.args, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

/// The path or command of a call, for its title.
pub fn subject(arena: Allocator, call: Call) Allocator.Error![]const u8 {
    const text = switch (call.tool() orelse return clean.revealed(arena, call.args)) {
        .read_file, .write_file, .edit_file => field(arena, call, "path"),
        .bash => field(arena, call, "command"),
        .search => field(arena, call, "pattern"),
        .list_files => field(arena, call, "pattern") orelse field(arena, call, "path") orelse ".",
    };
    return clean.revealed(arena, text orelse call.args);
}

fn field(arena: Allocator, call: Call, name: []const u8) ?[]const u8 {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, call.args, .{}) catch return null;
    if (value != .object) return null;
    const found = value.object.get(name) orelse return null;
    return if (found == .string and found.string.len > 0) found.string else null;
}

pub const Access = enum {
    /// Only looks at the project.
    read,
    /// Changes a file of the project.
    edit,
    /// Anything else. Always needs a yes.
    outside,
};

/// What a call touches. `root` is the real path of the working directory.
pub fn access(arena: Allocator, io: Io, root: []const u8, call: Call) Access {
    // An unknown tool does nothing but say so.
    const tool = call.tool() orelse return .read;
    if (tool == .bash) return .outside;
    const path = resolve(arena, root, field(arena, call, "path") orelse ".") catch return .outside;
    if (!isInside(io, root, path)) return .outside;
    return switch (tool) {
        .read_file, .list_files, .search => .read,
        // Git runs what is in there, such as hooks.
        .write_file, .edit_file => if (hasGitDir(path[root.len..])) .outside else .edit,
        .bash => unreachable,
    };
}

fn hasGitDir(path: []const u8) bool {
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| if (std.ascii.eqlIgnoreCase(part, ".git")) return true;
    return false;
}

/// The absolute path that both the check and the tool itself use, so that
/// they cannot disagree about `..` after a link.
fn resolve(arena: Allocator, root: []const u8, path: []const u8) ![]const u8 {
    if (std.mem.eql(u8, path, "~") or std.mem.startsWith(u8, path, "~/")) return error.HomeNotExpanded;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.BadPathName;
    return std.fs.path.resolve(arena, &.{ root, path });
}

/// Whether `path` stays below `root` after following links. Works for files
/// that do not exist yet.
fn isInside(io: Io, root: []const u8, path: []const u8) bool {
    var at = path;
    while (true) {
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        if (Io.Dir.cwd().realPathFile(io, at, &buffer)) |n| return isBelow(root, buffer[0..n]) else |err| {
            if (err != error.FileNotFound) return false;
            // A link to nowhere would be followed when the file is created.
            if (Io.Dir.cwd().readLink(io, at, &buffer)) |_| return false else |_| {}
        }
        at = std.fs.path.dirname(at) orelse return false;
    }
}

fn isBelow(root: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len == root.len or path[root.len] == '/' or std.mem.endsWith(u8, root, "/");
}

pub const Preview = union(enum) {
    /// A unified diff, empty if nothing changes.
    diff: []const u8,
    /// Why the call cannot work.
    failed: []const u8,
};

/// What an edit would change, without changing it.
pub fn preview(arena: Allocator, io: Io, root: []const u8, call: Call) Allocator.Error!Preview {
    const change = plan(arena, io, root, call) catch |err| return .{ .failed = try explain(arena, err) };
    const old = try clean.plain(arena, change.old);
    const new = try clean.plain(arena, change.new);
    const diff = try zui.diff.unified(arena, old, new, .{});
    // The title names the file already.
    return .{ .diff = diff[std.mem.indexOf(u8, diff, "@@") orelse 0 ..] };
}

const Change = struct { path: []const u8, old: []const u8, new: []const u8, exists: bool };

fn plan(arena: Allocator, io: Io, root: []const u8, call: Call) !Change {
    if (call.tool().? == .write_file) {
        const args = try parse(WriteArgs, arena, call);
        const path = try resolve(arena, root, args.path);
        const old: ?[]const u8 = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        return .{ .path = path, .old = old orelse "", .new = args.content, .exists = old != null };
    }
    const args = try parse(EditArgs, arena, call);
    const path = try resolve(arena, root, args.path);
    const old = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file));
    if (args.old_string.len == 0) return error.EmptyOldString;
    if (std.mem.eql(u8, args.old_string, args.new_string)) return error.NothingToChange;
    const count = std.mem.count(u8, old, args.old_string);
    if (count == 0) return error.OldStringNotFound;
    if (count > 1 and !args.replace_all) return error.OldStringNotUnique;
    return .{
        .path = path,
        .old = old,
        .new = try std.mem.replaceOwned(u8, arena, old, args.old_string, args.new_string),
        .exists = true,
    };
}

/// Runs a call to its end. The result says what went wrong, for the model to
/// try something else.
pub fn run(arena: Allocator, io: Io, root: []const u8, sandbox: Sandbox, call: Call) Result {
    return runTool(arena, io, root, sandbox, call) catch |err|
        .{ .text = explain(arena, err) catch "Out of memory", .ok = false };
}

fn runTool(arena: Allocator, io: Io, root: []const u8, sandbox: Sandbox, call: Call) !Result {
    const tool = call.tool() orelse return error.UnknownTool;
    const result: Result = switch (tool) {
        .read_file => try readFile(arena, io, root, try parse(ReadArgs, arena, call)),
        .list_files => try listFiles(arena, io, root, try parse(ListArgs, arena, call)),
        .search => try search(arena, io, root, try parse(SearchArgs, arena, call)),
        .write_file, .edit_file => blk: {
            const change = try plan(arena, io, root, call);
            if (std.fs.path.dirname(change.path)) |dir| try Io.Dir.cwd().createDirPath(io, dir);
            try replaceFile(io, change);
            break :blk .{ .text = if (change.exists) "The file was changed." else "The file was created." };
        },
        .bash => try bash(arena, io, root, sandbox, try parse(BashArgs, arena, call)),
    };
    return .{ .text = try clean.clipped(arena, try clean.plain(arena, result.text), max_result), .ok = result.ok };
}

/// Writes a file as a whole, so that there is never half of one.
fn replaceFile(io: Io, change: Change) !void {
    const cwd = Io.Dir.cwd();
    const in_place: Io.Dir.WriteFileOptions = .{ .sub_path = change.path, .data = change.new };
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var path = change.path;
    var permissions: Io.File.Permissions = .default_file;
    if (change.exists) {
        const stat = try cwd.statFile(io, change.path, .{});
        // Its other names have to stay the same file.
        if (stat.kind != .file or stat.nlink > 1) return cwd.writeFile(io, in_place);
        // A new file would get around the protection of the old one.
        try cwd.access(io, change.path, .{ .write = true });
        // A link stays one.
        path = buffer[0..try cwd.realPathFile(io, change.path, &buffer)];
        permissions = stat.permissions;
    }
    var file = cwd.createFileAtomic(io, path, .{ .permissions = permissions, .replace = true }) catch |err| switch (err) {
        // The file may be writable where its directory is not.
        error.AccessDenied, error.PermissionDenied => return cwd.writeFile(io, in_place),
        else => return err,
    };
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, change.new);
    // Those above are without what the umask takes away.
    if (change.exists) try file.file.setPermissions(io, permissions);
    try file.replace(io);
}

fn explain(arena: Allocator, err: anyerror) Allocator.Error![]const u8 {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => "No such file or directory.",
        error.IsDir => "That is a directory. Use list_files.",
        error.NotDir => "A part of the path is not a directory.",
        error.AccessDenied, error.PermissionDenied => "Permission denied.",
        error.StreamTooLong => "The file is larger than 10 MiB.",
        error.HomeNotExpanded => "~ is not expanded. Use a full path.",
        error.BinaryFile => "That is a binary file.",
        error.EmptyOldString => "old_string is empty. Use write_file to create a file.",
        error.NothingToChange => "old_string and new_string are the same.",
        error.OldStringNotFound => "old_string is not in the file. Read the file again and copy the text exactly.",
        error.OldStringNotUnique => "old_string occurs more than once. Add surrounding lines, or set replace_all.",
        error.UnknownTool => "There is no such tool.",
        error.MissingField => "A required argument is missing.",
        error.Canceled => "Interrupted by the user.",
        error.SyntaxError, error.UnexpectedToken, error.UnexpectedEndOfInput, error.InvalidCharacter, error.InvalidNumber, error.Overflow => "The arguments are not valid.",
        else => std.fmt.allocPrint(arena, "Failed: {t}", .{err}),
    };
}

fn readFile(arena: Allocator, io: Io, root: []const u8, args: ReadArgs) !Result {
    const path = try resolve(arena, root, args.path);
    // Opening a pipe or a device could wait forever.
    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    if (stat.kind == .directory) return error.IsDir;
    if (stat.kind != .file) return error.NotAFile;
    const text = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file));
    if (std.mem.indexOfScalar(u8, text[0..@min(text.len, 8192)], 0) != null) return error.BinaryFile;
    if (text.len == 0) return .{ .text = "(the file is empty)" };

    const first = @max(args.offset, 1);
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, if (text[text.len - 1] == '\n') text[0 .. text.len - 1] else text, '\n');
    var number: usize = 0;
    var shown: usize = 0;
    var next: ?usize = null;
    while (lines.next()) |line| {
        number += 1;
        if (number < first or next != null) continue;
        const cut = line[0..@min(line.len, 2000)];
        // Leave room for the note below.
        if (shown == args.limit or out.items.len + cut.len + 20 > max_result - 200) {
            next = number;
            continue;
        }
        try out.print(arena, "{d}\t{s}{s}\n", .{ number, cut, if (cut.len < line.len) " [line cut]" else "" });
        shown += 1;
    }
    if (shown == 0) try out.print(arena, "(the file has only {d} lines)", .{number});
    if (next) |line| try out.print(arena, "(the file has {d} lines, continue with offset {d})", .{ number, line });
    return .{ .text = out.items };
}

const skipped_dirs = [_][]const u8{ "node_modules", "zig-out", "zig-pkg", "zig-cache", "target", "__pycache__", "vendor" };

fn isSkipped(name: []const u8) bool {
    if (name[0] == '.') return true;
    for (skipped_dirs) |dir| if (std.mem.eql(u8, name, dir)) return true;
    return false;
}

fn listFiles(arena: Allocator, io: Io, root: []const u8, args: ListArgs) !Result {
    const path = try resolve(arena, root, args.path);
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walkSelectively(arena);
    defer walker.deinit();

    var found: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            // One that cannot be read is left out.
            if (!isSkipped(entry.basename)) walker.enter(io, entry) catch |err| if (err == error.Canceled) return err;
            continue;
        }
        const name = if (std.mem.indexOfScalar(u8, args.pattern, '/') == null) entry.basename else entry.path;
        if (args.pattern.len > 0 and !matches(args.pattern, name)) continue;
        try found.append(arena, try arena.dupe(u8, entry.path));
        if (found.items.len == 100_000) break;
    }
    if (found.items.len == 0) return .{ .text = "No files found." };
    std.mem.sort([]const u8, found.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    const shown = found.items[0..@min(found.items.len, max_listed)];
    var text = try std.mem.join(arena, "\n", shown);
    if (shown.len < found.items.len)
        text = try std.fmt.allocPrint(arena, "{s}\n({d} more, use a pattern or a subdirectory)", .{ text, found.items.len - shown.len });
    return .{ .text = text };
}

/// `*` and `?` stay within one part of a path, and `**` does not.
fn matches(pattern: []const u8, name: []const u8) bool {
    // Where to try again: after the last star, one character further.
    var p: usize = 0;
    var n: usize = 0;
    var star: ?struct { p: usize, n: usize } = null;
    var deep: ?struct { p: usize, n: usize } = null;
    while (true) {
        if (p < pattern.len and std.mem.startsWith(u8, pattern[p..], "**")) {
            p += 2;
            // `a/**/b` also matches `a/b`.
            if (p < pattern.len and pattern[p] == '/') p += 1;
            deep = .{ .p = p, .n = n };
            star = null;
            continue;
        }
        if (p < pattern.len and pattern[p] == '*') {
            p += 1;
            star = .{ .p = p, .n = n };
            continue;
        }
        if (n == name.len and p == pattern.len) return true;
        if (n < name.len and p < pattern.len and
            (pattern[p] == name[n] or (pattern[p] == '?' and name[n] != '/')))
        {
            p += 1;
            n += 1;
            continue;
        }
        if (star) |*s| if (s.n < name.len and name[s.n] != '/') {
            s.n += 1;
            p = s.p;
            n = s.n;
            continue;
        };
        if (deep) |*d| if (d.n < name.len) {
            d.n += 1;
            p = d.p;
            n = d.n;
            star = null;
            continue;
        };
        return false;
    }
}

fn search(arena: Allocator, io: Io, root: []const u8, args: SearchArgs) !Result {
    const path = try resolve(arena, root, args.path);
    var argv: std.ArrayList([]const u8) = .empty;
    // On macOS, `.?*` would also be `./src` and leave out everything.
    try argv.appendSlice(arena, &.{ "grep", "-rnIE", "--exclude-dir=.[!./]*" });
    for (skipped_dirs) |dir| try argv.append(arena, try std.fmt.allocPrint(arena, "--exclude-dir={s}", .{dir}));
    // Shorter paths when it is in the project.
    const below = isBelow(root, path) and path.len > root.len + 1;
    const target = if (std.mem.eql(u8, path, root)) "." else if (below) path[root.len + 1 ..] else path;
    try argv.appendSlice(arena, &.{ "-e", args.pattern, "--", target });

    const output = try spawn(arena, io, root, argv.items, null, 30);
    if (output.text.len == 0 and output.code == 1) return .{ .text = "No matches." };
    if (output.code) |code| if (code > 1 and output.text.len == 0) return .{ .text = "grep failed. Check the pattern and the path.", .ok = false };
    if (!std.mem.eql(u8, target, ".")) return .{ .text = output.text };
    const text = try std.mem.replaceOwned(u8, arena, output.text, "\n./", "\n");
    return .{ .text = if (std.mem.startsWith(u8, text, "./")) text[2..] else text };
}

fn bash(arena: Allocator, io: Io, root: []const u8, sandbox: Sandbox, args: BashArgs) !Result {
    if (try sandbox.refusal(arena)) |text| return .{ .ok = false, .text = text };
    const seconds = std.math.clamp(args.timeout, 1, 600);
    // The outer shell joins both outputs in the order they were written.
    const plain = [_][]const u8{ "/bin/sh", "-c", "exec bash -c \"$1\" 2>&1", "sh", args.command };
    const output = try spawn(arena, io, root, if (sandbox == .on) try sandbox.on.command(arena, &plain, .{}) else &plain, if (sandbox == .on) &sandbox.on.env else null, seconds);
    // Clipped here, so that the note at the end is kept.
    const text = try clean.clipped(arena, std.mem.trimEnd(u8, output.text, " \n"), max_result - 200);
    const gap = if (text.len > 0) "\n" else "";
    if (output.timed_out) return .{ .ok = false, .text = try std.fmt.allocPrint(arena, "{s}{s}(stopped after {d} seconds)", .{ text, gap, seconds }) };
    if (output.too_long) return .{ .ok = false, .text = try std.fmt.allocPrint(arena, "{s}{s}(stopped, too much output)", .{ text, gap }) };
    const code = output.code orelse return .{ .ok = false, .text = try std.fmt.allocPrint(arena, "{s}{s}(ended by a signal)", .{ text, gap }) };
    if (code != 0) return .{ .ok = false, .text = try std.fmt.allocPrint(arena, "{s}{s}(exit code {d})", .{ text, gap, code }) };
    return .{ .text = if (text.len == 0) "(no output)" else text };
}

const Output = struct {
    text: []const u8,
    /// Null if it did not exit by itself.
    code: ?u8 = null,
    timed_out: bool = false,
    too_long: bool = false,
};

/// Runs a program in a process group of its own, so that all it started can
/// be stopped with it.
fn spawn(arena: Allocator, io: Io, cwd: []const u8, argv: []const []const u8, env: ?*const std.process.Environ.Map, seconds: u32) !Output {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    });
    defer if (child.id) |pid| {
        std.posix.kill(-pid, .KILL) catch {};
        child.kill(io);
    };

    const deadline: Io.Timeout = (Io.Timeout{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } }).toDeadline(io);
    var buffer: Io.File.MultiReader.Buffer(1) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(arena, io, buffer.toStreams(), &.{child.stdout.?});
    defer streams.deinit();
    const reader = streams.reader(0);
    while (streams.fill(64, deadline)) |_| {
        if (reader.buffered().len > max_output) return .{ .text = try arena.dupe(u8, reader.buffered()), .too_long = true };
    } else |err| switch (err) {
        error.EndOfStream => {},
        error.Timeout => return .{ .text = try arena.dupe(u8, reader.buffered()), .timed_out = true },
        else => |e| return e,
    }
    try streams.checkAnyError();
    const text = try arena.dupe(u8, reader.buffered());
    // It may close its output and go on.
    const term = try child.wait(io);
    return .{ .text = text, .code = if (term == .exited) term.exited else null };
}

/// A call running on another thread. Poll `isDone`, then read `result`.
pub const Job = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    sandbox: Sandbox,
    call: Call,
    /// Where the tool is, if it is not one of those here.
    remote: ?mcp.Remote,
    result: Result = .{ .text = "" },
    done: std.atomic.Value(bool) = .init(false),
    future: Io.Future(void) = undefined,

    pub fn start(gpa: Allocator, io: Io, root: []const u8, sandbox: Sandbox, call: Call, remote: ?mcp.Remote) !*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .root = root, .sandbox = sandbox, .call = call, .remote = remote };
        job.future = try io.concurrent(work, .{job});
        return job;
    }

    fn work(job: *Job) void {
        const arena = job.arena.allocator();
        job.result = if (job.remote) |remote| remote.server.call(arena, remote.own_name, job.call.args) else run(arena, job.io, job.root, job.sandbox, job.call);
        job.done.store(true, .release);
    }

    pub fn isDone(job: *const Job) bool {
        return job.done.load(.acquire);
    }

    /// Stops the call if it is still running, and frees the result.
    pub fn destroy(job: *Job) void {
        job.future.cancel(job.io);
        job.arena.deinit();
        job.gpa.destroy(job);
    }
};

const testing = std.testing;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    root: []const u8,

    fn init() !Fixture {
        var self: Fixture = .{ .arena = .init(testing.allocator), .tmp = testing.tmpDir(.{ .iterate = true }), .root = "" };
        self.root = try self.tmp.dir.realPathFileAlloc(testing.io, ".", self.arena.allocator());
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn do(self: *Fixture, name: []const u8, args: []const u8) Result {
        return run(self.arena.allocator(), testing.io, self.root, .off, .{ .name = name, .args = args });
    }

    fn accessOf(self: *Fixture, name: []const u8, args: []const u8) Access {
        return access(self.arena.allocator(), testing.io, self.root, .{ .name = name, .args = args });
    }

    fn expect(self: *Fixture, name: []const u8, args: []const u8, ok: bool, text: []const u8) !void {
        const result = self.do(name, args);
        try testing.expectEqualStrings(text, result.text);
        try testing.expectEqual(ok, result.ok);
    }
};

test "the definitions are valid JSON and name every tool" {
    for ([_]bool{ true, false }) |read_only| {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, schemas(read_only), .{});
        defer parsed.deinit();
        try testing.expectEqual(if (read_only) @as(usize, 3) else std.enums.values(Tool).len, parsed.value.array.items.len);
        for (parsed.value.array.items) |item|
            try testing.expect(std.meta.stringToEnum(Tool, item.object.get("function").?.object.get("name").?.string) != null);
    }
}

test "reading a file in parts" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("a.txt", "one\ntwo\nthree\n");
    try f.expect("read_file", "{\"path\":\"a.txt\"}", true, "1\tone\n2\ttwo\n3\tthree\n");
    try f.expect("read_file", "{\"path\":\"a.txt\",\"offset\":2,\"limit\":1}", true, "2\ttwo\n(the file has 3 lines, continue with offset 3)");
    try f.expect("read_file", "{\"path\":\"a.txt\",\"offset\":9}", true, "(the file has only 3 lines)");
    try f.expect("read_file", "{\"path\":\"none\"}", false, "No such file or directory.");
    try f.expect("read_file", "{\"path\":\".\"}", false, "That is a directory. Use list_files.");
    try f.expect("read_file", "{}", false, "A required argument is missing.");
    try f.expect("read_file", "[1", false, "The arguments are not valid.");
    try f.expect("fly", "{}", false, "There is no such tool.");
    try f.write("b.bin", "a\x00b");
    try f.expect("read_file", "{\"path\":\"b.bin\"}", false, "That is a binary file.");
    try f.write("long.txt", "some words on a line\n" ** 3000);
    const long = f.do("read_file", "{\"path\":\"long.txt\",\"limit\":3000}");
    try testing.expect(long.text.len <= max_result);
    try testing.expect(std.mem.indexOf(u8, long.text, "continue with offset") != null);
}

test "editing and writing" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("a.txt", "x = 1\ny = 1\n");
    try f.expect("edit_file", "{\"path\":\"a.txt\",\"old_string\":\"= 1\",\"new_string\":\"= 2\"}", false, "old_string occurs more than once. Add surrounding lines, or set replace_all.");
    try f.expect("edit_file", "{\"path\":\"a.txt\",\"old_string\":\"z\",\"new_string\":\"q\"}", false, "old_string is not in the file. Read the file again and copy the text exactly.");
    const call: Call = .{ .name = "edit_file", .args = "{\"path\":\"a.txt\",\"old_string\":\"x = 1\",\"new_string\":\"x = 2\"}" };
    const change = try preview(f.arena.allocator(), testing.io, f.root, call);
    try testing.expect(std.mem.indexOf(u8, change.diff, "-x = 1\n+x = 2\n") != null);
    try f.expect("read_file", "{\"path\":\"a.txt\",\"limit\":1}", true, "1\tx = 1\n(the file has 2 lines, continue with offset 2)");
    try f.expect(call.name, call.args, true, "The file was changed.");
    try f.expect("read_file", "{\"path\":\"a.txt\"}", true, "1\tx = 2\n2\ty = 1\n");
    try f.expect("write_file", "{\"path\":\"new/deep/b.txt\",\"content\":\"hi\"}", true, "The file was created.");
    try f.expect("read_file", "{\"path\":\"new/deep/b.txt\"}", true, "1\thi\n");
}

test "a changed file keeps its permissions, and a link stays a link" {
    var f: Fixture = try .init();
    defer f.deinit();
    const dir = f.tmp.dir;
    const io = testing.io;
    try f.write("run.sh", "one\n");
    try dir.setFilePermissions(io, "run.sh", .fromMode(0o777), .{});
    try dir.symLink(io, "run.sh", "link", .{});
    try f.expect("edit_file", "{\"path\":\"link\",\"old_string\":\"one\",\"new_string\":\"two\"}", true, "The file was changed.");
    try f.expect("read_file", "{\"path\":\"run.sh\"}", true, "1\ttwo\n");
    try testing.expectEqual(0o777, @intFromEnum((try dir.statFile(io, "run.sh", .{})).permissions) & 0o777);
    try testing.expectEqual(.sym_link, (try dir.statFile(io, "link", .{ .follow_symlinks = false })).kind);

    // Both names of a file show the change.
    try dir.hardLink("run.sh", dir, "other", io, .{});
    try f.expect("write_file", "{\"path\":\"other\",\"content\":\"three\"}", true, "The file was changed.");
    try f.expect("read_file", "{\"path\":\"run.sh\"}", true, "1\tthree\n");

    try f.write("fixed", "one\n");
    try dir.setFilePermissions(io, "fixed", .fromMode(0o444), .{});
    try f.expect("write_file", "{\"path\":\"fixed\",\"content\":\"two\"}", false, "Permission denied.");
    try f.expect("read_file", "{\"path\":\"fixed\"}", true, "1\tone\n");
    // Nothing temporary is left.
    try f.expect("list_files", "{}", true, "fixed\nlink\nother\nrun.sh");
}

test "listing and searching" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("src/main.zig", "needle\n");
    try f.write("src/deep/util.zig", "hay\n");
    try f.write("README.md", "needle too\n");
    try f.write("node_modules/x.zig", "needle\n");
    try f.write(".hidden/x.zig", "needle\n");
    try f.expect("list_files", "{}", true, "README.md\nsrc/deep/util.zig\nsrc/main.zig");
    try f.expect("list_files", "{\"pattern\":\"*.zig\"}", true, "src/deep/util.zig\nsrc/main.zig");
    try f.expect("list_files", "{\"pattern\":\"*.c\"}", true, "No files found.");
    try f.expect("search", "{\"pattern\":\"need.e$\"}", true, "src/main.zig:1:needle\n");
    try f.expect("search", "{\"pattern\":\"nothing\"}", true, "No matches.");
    try f.expect("search", "{\"pattern\":\"-v\",\"path\":\"src\"}", true, "No matches.");
}

test "globs" {
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "*.zig", "a.zig", true },
        .{ "*.zig", "a.zigs", false },
        .{ "a?c", "abc", true },
        .{ "src/*.zig", "src/a.zig", true },
        .{ "src/*.zig", "src/a/b.zig", false },
        .{ "src/**/*.zig", "src/a/b.zig", true },
        .{ "src/**/*.zig", "src/b.zig", true },
        .{ "**/*.ts", "a/b/c.ts", true },
        .{ "**", "a/b", true },
        .{ "*a*b", "xaxxab", true },
        .{ "", "a", false },
    }) |case| try testing.expectEqual(case[2], matches(case[0], case[1]));
}

test "running commands" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.expect("bash", "{\"command\":\"echo out; echo err >&2; echo end\"}", true, "out\nerr\nend");
    try f.expect("bash", "{\"command\":\"true\"}", true, "(no output)");
    try f.expect("bash", "{\"command\":\"echo no; exit 3\"}", false, "no\n(exit code 3)");
    try f.expect("bash", "{\"command\":\"printf '\\\\033[31mred'\"}", true, "red");
}

test "a command that takes too long is stopped with what it started" {
    var f: Fixture = try .init();
    defer f.deinit();
    const started = Io.Clock.awake.now(testing.io).toMilliseconds();
    try f.expect("bash", "{\"command\":\"echo a; (sleep 3; touch late) & sleep 30\",\"timeout\":1}", false, "a\n(stopped after 1 seconds)");
    try testing.expect(Io.Clock.awake.now(testing.io).toMilliseconds() - started < 2500);
    try testing.io.sleep(.fromMilliseconds(2500), .awake);
    try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(testing.io, "late", .{}));
}

test "a job can be stopped" {
    var f: Fixture = try .init();
    defer f.deinit();
    const started = Io.Clock.awake.now(testing.io).toMilliseconds();
    const job: *Job = try .start(testing.allocator, testing.io, f.root, .off, .{ .name = "bash", .args = "{\"command\":\"sleep 30\"}" }, null);
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    try testing.expect(!job.isDone());
    job.destroy();
    try testing.expect(Io.Clock.awake.now(testing.io).toMilliseconds() - started < 5000);
}

test "only what stays in the project goes without asking" {
    var f: Fixture = try .init();
    defer f.deinit();
    try f.write("a.txt", "");
    try f.tmp.dir.symLink(testing.io, "/etc", "etc", .{});
    try f.tmp.dir.symLink(testing.io, "/tmp/agent-tui-missing", "dangling", .{});
    const cases = [_]struct { []const u8, []const u8, Access }{
        .{ "read_file", "{\"path\":\"a.txt\"}", .read },
        .{ "read_file", "{\"path\":\"no/such/file\"}", .read },
        .{ "read_file", "{\"path\":\"/etc/passwd\"}", .outside },
        .{ "read_file", "{\"path\":\"../x\"}", .outside },
        .{ "read_file", "{\"path\":\"etc/passwd\"}", .outside },
        .{ "read_file", "{\"path\":\"~/x\"}", .outside },
        .{ "list_files", "{}", .read },
        .{ "list_files", "{\"path\":\"/\"}", .outside },
        .{ "search", "{\"pattern\":\"x\",\"path\":\"etc\"}", .outside },
        .{ "write_file", "{\"path\":\"new/b.txt\",\"content\":\"\"}", .edit },
        .{ "write_file", "{\"path\":\"dangling\",\"content\":\"\"}", .outside },
        .{ "write_file", "{\"path\":\"etc/new\",\"content\":\"\"}", .outside },
        .{ "write_file", "{\"path\":\".git/hooks/pre-commit\",\"content\":\"\"}", .outside },
        .{ "bash", "{\"command\":\"ls\"}", .outside },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case[0], case[1] });
        try testing.expectEqual(case[2], f.accessOf(case[0], case[1]));
    }
    const sibling = try std.fmt.allocPrint(f.arena.allocator(), "{{\"path\":\"{s}-other/x\"}}", .{f.root});
    try testing.expectEqual(Access.outside, f.accessOf("read_file", sibling));
}
