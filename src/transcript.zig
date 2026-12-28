//! Draws the conversation. The same code measures and draws, so the two
//! always agree.

const std = @import("std");
const zui = @import("zui");
const Entry = @import("chat.zig").Entry;

const Style = zui.Style;
const plain: Style = .default;
const dim = plain.withDim();

/// Rows of output that a call shows until it is expanded.
const short_output = 4;
const short_diff = 16;

pub const Options = struct {
    theme: zui.Theme = .dark,
    /// Show thoughts and whole results.
    expanded: bool = false,
    /// The key that expands, or empty.
    expand_key: []const u8 = "ctrl+o",
    /// Turns the sign of what is running on and off.
    blink: bool = false,
};

/// Writes rows from the top. Those outside the visible part only count.
const Pen = struct {
    /// Null to measure.
    buf: ?*zui.Buffer,
    area: zui.Rect,
    /// Rows above the visible part.
    skip: usize,
    row: usize = 0,

    /// Where a row is on the screen, if it is.
    fn y(self: Pen, row: usize) ?u16 {
        if (self.buf == null or row < self.skip or row - self.skip >= self.area.height) return null;
        return self.area.y + @as(u16, @intCast(row - self.skip));
    }

    fn mark(self: Pen, x: u16, sign: []const u8, style: Style) void {
        if (self.y(self.row)) |at| _ = self.buf.?.setString(self.area.x + x, at, sign, self.area.width -| x, style);
    }

    fn width(self: Pen, indent: u16) u16 {
        return @max(self.area.width -| indent, 1);
    }

    /// Wrapped text, at most `max` rows of it. Returns how many were left out.
    fn text(self: *Pen, indent: u16, content: []const u8, style: Style, max: usize) usize {
        var rows = zui.text.wrap(content, self.width(indent));
        var n: usize = 0;
        while (rows.next()) |line| : (n += 1) {
            if (n >= max) continue;
            self.mark(indent, line, style);
            self.row += 1;
        }
        return n -| max;
    }

    /// A widget that scrolls by rows.
    fn widget(self: *Pen, indent: u16, content: anytype, rows: usize) void {
        const first = @max(self.row, self.skip);
        const end = @min(self.row + rows, self.skip + self.area.height);
        if (self.buf != null and first < end) {
            var shown = content;
            shown.scroll = first - self.row;
            shown.render(.init(self.area.x + indent, self.y(first).?, self.width(indent), @intCast(end - first)), self.buf.?);
        }
        self.row += rows;
    }

    fn markdown(self: *Pen, indent: u16, content: []const u8, theme: zui.Theme) void {
        const view = theme.apply(zui.Markdown{ .content = content });
        self.widget(indent, view, view.lineCount(self.width(indent)));
    }
};

fn optionsOf(entry: Entry, options: Options) Options {
    var own = options;
    own.expanded = options.expanded != entry.flipped;
    return own;
}

/// Rows of an entry, with the empty one below it.
pub fn measure(entry: *Entry, width: u16, general: Options) usize {
    const options = optionsOf(entry.*, general);
    const bytes = entry.text.items.len + entry.thinking.items.len + entry.diff.len;
    const known = &entry.measured;
    if (known.width != width or known.expanded != options.expanded or known.bytes != bytes or known.state != entry.state) {
        var pen: Pen = .{ .buf = null, .area = .init(0, 0, width, 0), .skip = 0 };
        draw(&pen, entry.*, options);
        known.* = .{ .width = width, .expanded = options.expanded, .bytes = bytes, .state = entry.state, .rows = pen.row };
    }
    return known.rows;
}

/// Draws an entry whose first `skip` rows are above `area`.
pub fn render(entry: Entry, area: zui.Rect, skip: usize, buf: *zui.Buffer, options: Options) void {
    var pen: Pen = .{ .buf = buf, .area = area, .skip = skip };
    draw(&pen, entry, optionsOf(entry, options));
}

fn draw(pen: *Pen, entry: Entry, options: Options) void {
    const theme = options.theme;
    switch (entry.kind) {
        .user => {
            pen.mark(0, ">", theme.accent.withBold());
            _ = pen.text(2, entry.shown orelse entry.text.items, plain.withBold(), std.math.maxInt(usize));
        },
        .assistant => {
            const text = std.mem.trim(u8, entry.text.items, " \n");
            const thinking = std.mem.trim(u8, entry.thinking.items, " \n");
            if (thinking.len > 0) {
                pen.mark(0, "✻", dim);
                var scratch: [96]u8 = undefined;
                var hint_buffer: [64]u8 = undefined;
                const hint = if (options.expanded) "" else expandHint(&hint_buffer, options);
                const seconds = @divTrunc(entry.thinking_ms + 500, 1000);
                const label = if (entry.thinking_ms == 0)
                    "Thinking…"
                else if (seconds == 0)
                    std.fmt.bufPrint(&scratch, "Thought for a moment{s}", .{hint}) catch unreachable
                else
                    std.fmt.bufPrint(&scratch, "Thought for {d}s{s}", .{ seconds, hint }) catch unreachable;
                _ = pen.text(2, label, dim.withItalic(), 1);
                if (options.expanded) _ = pen.text(2, thinking, dim.withItalic(), std.math.maxInt(usize));
                if (text.len > 0) pen.row += 1;
            }
            if (text.len > 0) {
                pen.mark(0, "●", plain);
                pen.markdown(2, text, theme);
            }
            if (thinking.len + text.len == 0) return;
        },
        .tool => drawCall(pen, entry, options),
        .note => {
            _ = pen.text(2, entry.text.items, dim, std.math.maxInt(usize));
        },
        .failure => {
            pen.mark(0, "✗", theme.danger);
            _ = pen.text(2, entry.text.items, theme.danger, std.math.maxInt(usize));
        },
    }
    pen.row += 1;
}

fn drawCall(pen: *Pen, entry: Entry, options: Options) void {
    const theme = options.theme;
    const sign_style = switch (entry.state) {
        .waiting => theme.warning,
        .running => if (options.blink) dim else plain,
        .ok => theme.success,
        .failed, .rejected => theme.danger,
    };
    pen.mark(0, "●", sign_style);
    const name = title(entry);
    pen.mark(2, name, plain.withBold());

    // All of it while it waits for a yes, so that nothing goes unseen.
    const whole = options.expanded or entry.state == .waiting;
    const indent = zui.text.width(name) + 3;
    if (zui.text.width(entry.subject) < pen.area.width -| indent and std.mem.indexOfScalar(u8, entry.subject, '\n') == null) {
        _ = pen.text(indent, entry.subject, plain, 1);
    } else {
        pen.row += 1;
        more(pen, pen.text(4, entry.subject, plain, if (whole) std.math.maxInt(usize) else 2), options);
    }

    if (entry.diff.len > 0) {
        const diff = theme.apply(zui.DiffView{ .content = entry.diff });
        const rows = diff.rowCount();
        const shown = if (whole) rows else @min(rows, short_diff);
        pen.widget(4, diff, shown);
        more(pen, rows - shown, options);
    }

    const result = std.mem.trimEnd(u8, entry.shown orelse entry.text.items, " \n");
    switch (entry.state) {
        .waiting => return,
        .running => {
            pen.mark(2, "⎿", dim);
            _ = pen.text(4, "Running…", dim, 1);
            return;
        },
        .ok => if (entry.diff.len > 0 and !options.expanded) return,
        .failed, .rejected => {},
    }
    pen.mark(2, "⎿", dim);
    const style = if (entry.state == .ok) dim else theme.danger;
    if (entry.state == .ok and !options.expanded and std.mem.eql(u8, entry.call.name, "read_file")) {
        var scratch: [48]u8 = undefined;
        const lines = std.mem.count(u8, result, "\n") + 1;
        _ = pen.text(4, std.fmt.bufPrint(&scratch, "{d} {s}", .{ lines, if (lines == 1) "line" else "lines" }) catch unreachable, style, 1);
        return;
    }
    more(pen, pen.text(4, result, style, if (options.expanded) std.math.maxInt(usize) else short_output), options);
}

fn expandHint(buffer: *[64]u8, options: Options) []const u8 {
    if (options.expand_key.len == 0) return "";
    return std.fmt.bufPrint(buffer, " ({s} to show)", .{options.expand_key}) catch "";
}

fn more(pen: *Pen, rows: usize, options: Options) void {
    if (rows == 0) return;
    var scratch: [128]u8 = undefined;
    var hint: [64]u8 = undefined;
    _ = pen.text(4, std.fmt.bufPrint(&scratch, "… +{d} {s}{s}", .{ rows, if (rows == 1) "row" else "rows", expandHint(&hint, options) }) catch unreachable, dim, 1);
}

/// Whether a click on this row of the entry shows or hides the rest of it.
pub fn isToggle(entry: Entry, row: usize) bool {
    return switch (entry.kind) {
        .tool => true,
        .assistant => row == 0 and std.mem.trim(u8, entry.thinking.items, " \n").len > 0,
        else => false,
    };
}

pub fn title(entry: Entry) []const u8 {
    return switch (entry.call.tool() orelse return entry.call.name) {
        .read_file => "Read",
        .list_files => "List",
        .search => "Search",
        .write_file => "Write",
        .edit_file => "Edit",
        .bash => "Bash",
    };
}

const testing = std.testing;

test "every part of an entry is drawn where it was measured" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var said: Entry = .{ .kind = .assistant, .thinking_ms = 2000 };
    try said.thinking.appendSlice(a, "one two three four five six");
    try said.text.appendSlice(a, "# Title\n\nSome *text* that wraps a bit.\n\n```zig\nconst a = 1;\n```\n");
    var call: Entry = .{ .kind = .tool, .state = .failed, .subject = "for i in 1 2 3; do echo $i; done", .call = .{ .name = "bash", .args = "{}" }, .diff = "@@ -1 +1 @@\n-a\n+b\n" };
    try call.text.appendSlice(a, "1\n2\n3\n4\n5\n6");

    for ([_]*Entry{ &said, &call }) |entry| for ([_]bool{ false, true }) |expanded| for ([_]u16{ 1, 7, 20, 60 }) |width| {
        const options: Options = .{ .expanded = expanded };
        const rows: u16 = @intCast(measure(entry, width, options));
        var whole: zui.Buffer = try .init(a, .init(0, 0, width, rows));
        render(entry.*, whole.area, 0, &whole, options);
        // The last row is the gap, and there is something above it.
        try testing.expectEqualStrings("", try zui.testing.rowText(a, &whole, rows - 1));
        // Any part of it looks the same as in the whole.
        for (0..rows) |skip| {
            var part: zui.Buffer = try .init(a, .init(0, 0, width, 1));
            render(entry.*, part.area, skip, &part, options);
            try testing.expectEqualStrings(try zui.testing.rowText(a, &whole, @intCast(skip)), try zui.testing.rowText(a, &part, 0));
        }
    };
}
