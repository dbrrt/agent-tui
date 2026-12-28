//! Images that go to the model with a message. A terminal pastes the path of
//! a file that is dropped on it.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Some providers take at most 5 MB, after it is encoded.
pub const max_file = 3_750_000;

/// Roughly what an image takes of the context, in bytes of text.
pub const context_bytes = 6000;

pub const Image = struct {
    /// Stands for it in the text of the message.
    marker: []const u8 = "",
    /// Its media type, such as "image/png".
    mime: []const u8,
    /// In Base64.
    data: []const u8,

    pub fn url(self: Image, arena: Allocator) ![]const u8 {
        return std.fmt.allocPrint(arena, "data:{s};base64,{s}", .{ self.mime, self.data });
    }

    pub fn dupe(self: Image, arena: Allocator) !Image {
        return .{ .marker = try arena.dupe(u8, self.marker), .mime = try arena.dupe(u8, self.mime), .data = try arena.dupe(u8, self.data) };
    }
};

/// Reads an image without a marker.
pub fn read(arena: Allocator, io: Io, path: []const u8) !Image {
    const stat = try Io.Dir.cwd().statFile(io, path, .{});
    // Reading a pipe could take forever.
    if (stat.kind != .file) return error.NotAnImage;
    if (stat.size > max_file) return error.ImageTooLarge;
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file + 1));
    const mime = mimeOf(bytes) orelse return error.NotAnImage;
    const encoder = std.base64.standard.Encoder;
    return .{ .mime = mime, .data = encoder.encode(try arena.alloc(u8, encoder.calcSize(bytes.len)), bytes) };
}

/// What it is by its first bytes, since the name may be wrong.
fn mimeOf(bytes: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return "image/jpeg";
    if (std.mem.startsWith(u8, bytes, "GIF8")) return "image/gif";
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return "image/webp";
    return null;
}

/// The paths in a pasted text, if it has nothing but absolute paths of
/// images. Otherwise there are none.
pub fn paths(arena: Allocator, pasted: []const u8) ![]const []const u8 {
    const text = std.mem.trim(u8, pasted, " \t\n");
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (isBlank(text[i])) {
            i += 1;
            continue;
        }
        var word: std.ArrayList(u8) = .empty;
        var quote: ?u8 = null;
        while (i < text.len and (quote != null or !isBlank(text[i]))) : (i += 1) {
            const byte = text[i];
            if (quote == byte) {
                quote = null;
            } else if (quote == null and (byte == '\'' or byte == '"')) {
                quote = byte;
            } else if (byte == '\\' and quote != '\'' and i + 1 < text.len) {
                i += 1;
                try word.append(arena, text[i]);
            } else try word.append(arena, byte);
        }
        const path = fromUrl(word.items);
        if (quote != null or !isImagePath(path)) {
            // Some terminals do not escape anything.
            if (std.mem.indexOfScalar(u8, text, '\n') != null or !isImagePath(text)) return &.{};
            return arena.dupe([]const u8, &.{text});
        }
        try out.append(arena, path);
    }
    return out.items;
}

fn isBlank(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n';
}

fn fromUrl(word: []u8) []const u8 {
    for ([_][]const u8{ "file://localhost/", "file:///" }) |prefix|
        if (std.mem.startsWith(u8, word, prefix)) return std.Uri.percentDecodeInPlace(word[prefix.len - 1 ..]);
    return word;
}

fn isImagePath(path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return false;
    const extension = std.fs.path.extension(path);
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp" }) |known| if (std.ascii.eqlIgnoreCase(extension, known)) return true;
    return false;
}

const testing = std.testing;

test "paths as terminals paste them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "/tmp/a.png", &.{"/tmp/a.png"} },
        .{ "/tmp/My\\ Pic\\ \\(1\\).PNG ", &.{"/tmp/My Pic (1).PNG"} },
        .{ "'/tmp/My Pic.jpg'", &.{"/tmp/My Pic.jpg"} },
        .{ "'/tmp/it'\\''s.jpg'", &.{"/tmp/it's.jpg"} },
        .{ "/tmp/My Pic.jpg", &.{"/tmp/My Pic.jpg"} },
        .{ "/tmp/it's.jpg", &.{"/tmp/it's.jpg"} },
        .{ "file:///tmp/My%20Pic.webp\n", &.{"/tmp/My Pic.webp"} },
        .{ "/a.png /b\\ c.gif\n\"/d.jpeg\"", &.{ "/a.png", "/b c.gif", "/d.jpeg" } },
        .{ "a.png", &.{} },
        .{ "/tmp/a.txt", &.{} },
        .{ "look at /tmp/a.png", &.{} },
        .{ "/tmp/a.png\nis wrong", &.{} },
        .{ "", &.{} },
    }) |case| {
        const found = try paths(a, case[0]);
        errdefer std.debug.print("for: {s}\n", .{case[0]});
        try testing.expectEqual(case[1].len, found.len);
        for (case[1], found) |expected, path| try testing.expectEqualStrings(expected, path);
    }
}

test "images are known by what is in them" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const path = try std.fs.path.join(a, &.{ dir, "a.png" });
    try testing.expectError(error.FileNotFound, read(a, testing.io, path));
    try testing.expectError(error.NotAnImage, read(a, testing.io, dir));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.png", .data = "text" });
    try testing.expectError(error.NotAnImage, read(a, testing.io, path));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.png", .data = "\xff\xd8\xff\xe0" });
    const image = try read(a, testing.io, path);
    try testing.expectEqualStrings("data:image/jpeg;base64,/9j/4A==", try image.url(a));
    const large = try a.alloc(u8, max_file + 1);
    @memset(large, 0);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.png", .data = large });
    try testing.expectError(error.ImageTooLarge, read(a, testing.io, path));
}
