//! Makes text from programs, files and models safe to store and to draw.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Valid UTF-8 without escape sequences or control characters, other than
/// tabs and line breaks. JSON cannot hold anything else.
pub fn plain(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) {
        const byte = text[i];
        if (byte == 0x1b) {
            i = afterEscape(text, i);
        } else if (byte < 0x20 or byte == 0x7f) {
            if (byte == '\n' or byte == '\t') try out.append(arena, byte);
            i += 1;
        } else if (sequenceAt(text, i)) |sequence| {
            try out.appendSlice(arena, sequence);
            i += sequence.len;
        } else {
            try out.appendSlice(arena, "\u{fffd}");
            i += 1;
        }
    }
    return out.items;
}

fn sequenceAt(text: []const u8, i: usize) ?[]const u8 {
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return null;
    if (i + len > text.len) return null;
    _ = std.unicode.utf8Decode(text[i..][0..len]) catch return null;
    return text[i..][0..len];
}

fn afterEscape(text: []const u8, start: usize) usize {
    var i = start + 1;
    if (i >= text.len) return i;
    switch (text[i]) {
        '[' => {
            i += 1;
            while (i < text.len and (text[i] < 0x40 or text[i] > 0x7e)) {
                // Not a sequence after all, so do not swallow what follows.
                if (text[i] < 0x20 or text[i] > 0x7e) return i;
                i += 1;
            }
            return @min(i + 1, text.len);
        },
        ']' => {
            while (i < text.len) : (i += 1) {
                if (text[i] == 0x07) return i + 1;
                if (text[i] == '\n') return i;
                if (text[i] == 0x1b) return @min(i + 2, text.len);
            }
            return i;
        },
        else => return i + @intFromBool(text[i] >= 0x20 and text[i] < 0x7f),
    }
}

/// With tabs as spaces, since the screen has no room for a tab.
pub fn withoutTabs(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return std.mem.replaceOwned(u8, arena, text, "\t", "    ");
}

/// Spells out characters that would not show, so that what is approved is
/// what runs.
pub fn revealed(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) {
        const sequence = sequenceAt(text, i) orelse text[i..][0..1];
        const cp: u21 = if (sequence.len == 1) sequence[0] else std.unicode.utf8Decode(sequence) catch unreachable;
        i += sequence.len;
        if (cp == '\n') {
            try out.append(arena, '\n');
        } else if (cp == '\t') {
            try out.appendSlice(arena, "    ");
        } else if (isHidden(cp)) {
            try out.print(arena, "\\u{{{x}}}", .{cp});
        } else {
            try out.appendSlice(arena, sequence);
        }
    }
    return out.items;
}

fn isHidden(cp: u21) bool {
    return switch (cp) {
        0...0x1f, 0x7f...0x9f, 0xad, 0x61c, 0x180e, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff, 0xe0000...0xe007f => true,
        else => false,
    };
}

/// At most about `max` bytes: the start and the end, and how much is missing.
pub fn clipped(arena: Allocator, text: []const u8, max: usize) Allocator.Error![]const u8 {
    if (text.len <= max) return text;
    var head = max * 2 / 3;
    while (head > 0 and isContinuation(text[head])) head -= 1;
    var tail = text.len - max / 3;
    while (tail < text.len and isContinuation(text[tail])) tail += 1;
    return std.fmt.allocPrint(arena, "{s}\n[... {d} bytes left out ...]\n{s}", .{ text[0..head], tail - head, text[tail..] });
}

fn isContinuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

const testing = std.testing;

test "plain drops escapes and controls and repairs UTF-8" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("red\n\tok é", try plain(a, "\x1b[31mred\x1b[0m\r\n\tok\x07 é"));
    try testing.expectEqualStrings("title", try plain(a, "\x1b]0;evil\x07title"));
    try testing.expectEqualStrings("a\u{fffd}b", try plain(a, "a\xffb"));
    try testing.expectEqualStrings("\u{fffd}", try plain(a, "\xc3"));
    for ([_][]const u8{ "\x1b", "\x1b[", "\x1b[3", "\x1b]0;x", "\x1b]\x1b" }) |cut|
        try testing.expectEqualStrings("", try plain(a, cut));
}

test "revealed shows what would be invisible" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("ls\\u{d}\\u{202e}\nx", try revealed(arena.allocator(), "ls\r\u{202e}\nx"));
}

test "clipped keeps both ends and whole characters" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const text = "é" ** 100;
    const cut = try clipped(arena.allocator(), text, 31);
    try testing.expect(std.unicode.utf8ValidateSlice(cut));
    try testing.expect(std.mem.indexOf(u8, cut, "bytes left out") != null);
    try testing.expectEqualStrings("short", try clipped(arena.allocator(), "short", 31));
}
