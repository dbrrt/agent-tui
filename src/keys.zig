//! Which key does what, and the file in which the user can change that.

const std = @import("std");
const zui = @import("zui");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Key = zui.Key;

pub const Action = enum { copy, paste, newline, mode, expand, think, scroll_up, scroll_down, help, @"suspend", quit };

pub const Chord = struct {
    key: Key,
    /// As it is shown, such as `ctrl+o`.
    name: []const u8,
};

pub const Keys = struct {
    chords: std.EnumArray(Action, []const Chord) = defaults,

    pub fn find(self: *const Keys, key: Key) ?Action {
        const wanted = normal(key);
        for (std.enums.values(Action)) |action| {
            for (self.chords.get(action)) |chord| if (std.meta.eql(chord.key, wanted)) return action;
        }
        return null;
    }

    /// The key to show for an action, or empty if it has none.
    pub fn name(self: *const Keys, action: Action) []const u8 {
        const chords = self.chords.get(action);
        return if (chords.len > 0) chords[0].name else "";
    }
};

const defaults: std.EnumArray(Action, []const Chord) = .init(.{
    .copy = chordsOf(&.{ "alt+c", "ctrl+shift+c" }),
    .paste = chordsOf(&.{ "ctrl+v", "ctrl+shift+v" }),
    .newline = chordsOf(&.{"alt+enter"}),
    .mode = chordsOf(&.{"shift+tab"}),
    .expand = chordsOf(&.{"ctrl+o"}),
    .think = chordsOf(&.{"alt+t"}),
    .scroll_up = chordsOf(&.{ "pageup", "shift+pageup" }),
    .scroll_down = chordsOf(&.{ "pagedown", "shift+pagedown" }),
    .help = chordsOf(&.{"?"}),
    .@"suspend" = chordsOf(&.{"ctrl+z"}),
    .quit = chordsOf(&.{"ctrl+c"}),
});

fn chordsOf(comptime names: []const []const u8) []const Chord {
    comptime {
        @setEvalBranchQuota(100_000);
        var chords: [names.len]Chord = undefined;
        for (&chords, names) |*chord, text| chord.* = .{ .key = zui.keymap.parseChord(text).?, .name = text };
        const done = chords;
        return &done;
    }
}

/// Terminals send alt+shift+t as either that or alt+T.
fn normal(key: Key) Key {
    var out = key;
    if (key.code == .char and key.code.char >= 'A' and key.code.char <= 'Z') {
        out.code = .{ .char = key.code.char + ('a' - 'A') };
        out.mods.shift = true;
    }
    return out;
}

/// Whether the key writes something in the input.
pub fn isText(key: Key) bool {
    return key.code == .char and !key.mods.ctrl and !key.mods.alt;
}

/// Keys for writing, choosing and answering stay what they are.
fn isFree(action: Action, key: Key) bool {
    if (isText(key)) return action == .help and key.code.char != ' ' and key.code.char != '/';
    if (key.mods != Key.Mods{}) return true;
    return switch (key.code) {
        .f, .page_up, .page_down, .insert => true,
        else => false,
    };
}

/// Changes `keys` to what the file says. What cannot be used is explained in
/// `problems`, and the rest still counts.
pub fn readConfig(arena: Allocator, io: Io, path: []const u8, keys: *Keys, problems: *std.ArrayList([]const u8)) !void {
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return,
        error.OutOfMemory => return error.OutOfMemory,
        else => return problems.append(arena, try std.fmt.allocPrint(arena, "Cannot read {s} ({t}).", .{ path, err })),
    };
    try parse(arena, text, path, keys, problems);
}

fn parse(arena: Allocator, text: []const u8, path: []const u8, keys: *Keys, problems: *std.ArrayList([]const u8)) !void {
    const Names = union(enum) {
        one: []const u8,
        many: []const []const u8,

        pub fn jsonParse(a: Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            switch (try source.peekNextTokenType()) {
                .null => {
                    _ = try source.next();
                    return .{ .many = &.{} };
                },
                .string => return .{ .one = try std.json.innerParse([]const u8, a, source, options) },
                else => return .{ .many = try std.json.innerParse([]const []const u8, a, source, options) },
            }
        }
    };
    const file = std.json.parseFromSliceLeaky(std.json.ArrayHashMap(Names), arena, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return problems.append(arena, try std.fmt.allocPrint(arena, "{s} is not a valid list of keys ({t}).", .{ path, err })),
    };

    var changed: std.EnumArray(Action, ?[]const Chord) = .initFill(null);
    var entries = file.map.iterator();
    while (entries.next()) |entry| {
        const action = std.meta.stringToEnum(Action, entry.key_ptr.*) orelse {
            try problems.append(arena, try std.fmt.allocPrint(arena, "There is no action {f} to bind in {s}.", .{ std.json.fmt(entry.key_ptr.*, .{}), path }));
            continue;
        };
        const names = switch (entry.value_ptr.*) {
            .one => |*one| one[0..1],
            .many => |many| many,
        };
        var chords: std.ArrayList(Chord) = .empty;
        next: for (names) |written| {
            const problem = problem: {
                const lower = try std.ascii.allocLowerString(arena, written);
                const key = normal(zui.keymap.parseChord(lower) orelse break :problem "is not a key");
                if (!isFree(action, key)) break :problem "cannot be bound, it is needed for writing";
                for (std.enums.values(Action)) |other| for (changed.get(other) orelse &.{}) |taken| {
                    if (std.meta.eql(taken.key, key)) break :problem "is bound twice";
                };
                for (chords.items) |known| if (std.meta.eql(known.key, key)) continue :next;
                const out = try arena.alloc(u8, 32);
                try chords.append(arena, .{ .key = key, .name = zui.keymap.chordName(key, out) });
                continue :next;
            };
            try problems.append(arena, try std.fmt.allocPrint(arena, "{f} for {t} in {s} {s}.", .{ std.json.fmt(written, .{}), action, path, problem }));
        }
        // A mistake does not take the usual key away.
        if (names.len == 0 or chords.items.len > 0) changed.set(action, chords.items);
    }

    for (std.enums.values(Action)) |action| {
        if (changed.get(action)) |chords| {
            keys.chords.set(action, chords);
            continue;
        }
        var left: std.ArrayList(Chord) = .empty;
        next: for (keys.chords.get(action)) |chord| {
            for (std.enums.values(Action)) |other| for (changed.get(other) orelse &.{}) |taken| {
                if (std.meta.eql(taken.key, chord.key)) continue :next;
            };
            try left.append(arena, chord);
        }
        keys.chords.set(action, left.items);
    }
}

const testing = std.testing;

fn keyOf(text: []const u8) Key {
    return zui.keymap.parseChord(text).?;
}

test "the usual keys" {
    const keys: Keys = .{};
    var seen: usize = 0;
    for (std.enums.values(Action)) |action| for (keys.chords.get(action)) |known| {
        // No two actions share one, and the name is how it is written.
        try testing.expectEqual(action, keys.find(known.key).?);
        var out: [32]u8 = undefined;
        try testing.expectEqualStrings(known.name, zui.keymap.chordName(known.key, &out));
        try testing.expect(isFree(action, known.key));
        seen += 1;
    };
    try testing.expect(seen >= std.enums.values(Action).len);
    try testing.expectEqual(null, keys.find(keyOf("c")));
    try testing.expectEqual(.copy, keys.find(.{ .code = .{ .char = 'C' }, .mods = .{ .ctrl = true } }).?);
}

test "the file changes keys" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var keys: Keys = .{};
    var problems: std.ArrayList([]const u8) = .empty;
    try parse(arena.allocator(),
        \\{"copy": "Ctrl+Y", "expand": ["f2", "ctrl+z"], "think": null}
    , "keys.json", &keys, &problems);
    try testing.expectEqual(0, problems.items.len);
    try testing.expectEqual(.copy, keys.find(keyOf("ctrl+y")).?);
    try testing.expectEqualStrings("ctrl+y", keys.name(.copy));
    try testing.expectEqual(null, keys.find(keyOf("alt+c")));
    try testing.expectEqual(.expand, keys.find(keyOf("f2")).?);
    try testing.expectEqual(null, keys.find(keyOf("ctrl+o")));
    try testing.expectEqual(null, keys.find(keyOf("alt+t")));
    // It was taken from another action, and what is not named stays.
    try testing.expectEqual(.expand, keys.find(keyOf("ctrl+z")).?);
    try testing.expectEqualStrings("", keys.name(.@"suspend"));
    try testing.expectEqual(.quit, keys.find(keyOf("ctrl+c")).?);
}

test "mistakes in the file are explained" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var keys: Keys = .{};
    var problems: std.ArrayList([]const u8) = .empty;
    try parse(arena.allocator(),
        \\{"fly": "f1", "copy": "cntrl+c", "think": "x", "mode": "enter", "expand": "f3", "paste": "f3"}
    , "keys.json", &keys, &problems);
    try testing.expectEqual(5, problems.items.len);
    try testing.expectEqualStrings("There is no action \"fly\" to bind in keys.json.", problems.items[0]);
    try testing.expectEqualStrings("\"cntrl+c\" for copy in keys.json is not a key.", problems.items[1]);
    try testing.expectEqualStrings("\"f3\" for paste in keys.json is bound twice.", problems.items[4]);
    try testing.expectEqual(.copy, keys.find(keyOf("alt+c")).?);
    try testing.expectEqual(.paste, keys.find(keyOf("ctrl+v")).?);
    try testing.expectEqual(.expand, keys.find(keyOf("f3")).?);
    for ([_][]const u8{ "", "[]", "{\"copy\": 1}" }) |bad| {
        problems.clearRetainingCapacity();
        try parse(arena.allocator(), bad, "keys.json", &keys, &problems);
        try testing.expectEqual(1, problems.items.len);
    }
}
