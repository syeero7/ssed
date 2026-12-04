const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Allocator = mem.Allocator;

const term = @import("terminal.zig");

const ctrl_seq_prefix = "\x1b[";
const editor_version = "0.0.1"; // TODO: get version from build.zig.zon
const editor_tab_size = 8;

const Editor = @This();

pub const Key = union(enum) {
    page_down,
    page_up,
    home,
    end,
    delete,
    backspace,
    escape,
    arrow_up,
    arrow_down,
    arrow_left,
    arrow_right,
    other: u8,
};

const StatusMsg = struct {
    buffer: [80]u8 = undefined,
    text: []const u8,
    timestamp: Io.Clock.Timestamp,

    pub fn init() @This() {
        return .{ .timestamp = .{ .raw = .zero, .clock = .awake }, .text = "" };
    }

    pub fn set(self: *@This(), io: Io, comptime fmt: []const u8, args: anytype) !void {
        @memset(&self.buffer, 0);
        self.text = try mem.print(&self.buffer, fmt, args);
        self.timestamp = .now(io, .awake);
    }

    pub fn get(self: @This(), io: Io) ?[]const u8 {
        if (self.timestamp.raw.nanoseconds == 0 or self.text.len == 0) return null;
        const elapsed = self.timestamp.durationTo(.now(io, .awake));
        if (elapsed.raw.toSeconds() > 5) return null;
        return self.text;
    }
};

reader: *Io.Reader,
writer: *Io.Writer,

editor_rows: [][]const u8,
render_rows: [][]const u8,

cursor: term.Cursor,
filename: []const u8,
status_msg: StatusMsg = .init(),

pub fn init(
    reader: *Io.Reader,
    writer: *Io.Writer,
    editor_rows: [][]const u8,
    render_rows: [][]const u8,
    filename: ?[]const u8,
) Editor {
    return .{
        .reader = reader,
        .writer = writer,
        .editor_rows = editor_rows,
        .render_rows = render_rows,
        .cursor = .init(writer),
        .filename = filename orelse "[No Name]",
    };
}

pub fn deinit(self: *Editor, allocator: Allocator) void {
    for (self.editor_rows, self.render_rows) |s1, s2| {
        allocator.free(s1);
        allocator.free(s2);
    }

    allocator.free(self.editor_rows);
    allocator.free(self.render_rows);

    self.writer.writeAll(ctrl_seq_prefix ++ "2J") catch {}; // clear the screen
    self.cursor.reset() catch {};
    self.writer.flush() catch {};
}

pub fn render(self: *Editor, io: Io, window_size: term.WindowSize) !void {
    const editor_rows = self.editor_rows;
    const render_rows = self.render_rows;
    const has_rows_to_draw = self.render_rows.len > 0;

    self.cursor.render_x = if (self.cursor.currentRow(editor_rows)) |row| getCursorRenderX(row, self.cursor.x) else self.cursor.x;
    self.cursor.scroll(window_size);
    try self.cursor.hide();
    try self.cursor.reset();

    for (0..window_size.row) |i| {
        const current_row_index = i + self.cursor.offset_y;
        if (!has_rows_to_draw and i == window_size.row / 2) {
            try self.writeWelcomeMsg(window_size.col);
            continue;
        }

        try self.cursor.clearLine();
        if (has_rows_to_draw and current_row_index < render_rows.len) {
            const current_row = render_rows[current_row_index];
            if (current_row.len > self.cursor.offset_x) {
                const length = self.cursor.offset_x + window_size.col;
                const row_end = if (current_row.len > length) length else current_row.len;
                try self.writer.writeAll(current_row[self.cursor.offset_x..row_end]);
            }
        } else {
            try self.writer.writeByte('~');
        }

        try self.writer.writeAll("\r\n");
    }

    try self.writeStatusLine(io, window_size.col);

    try self.cursor.render();
    try self.cursor.show();
    try self.writer.flush();
}

pub fn handleKeyPress(self: *Editor, key: Key, quit: *bool, window_size: term.WindowSize) void {
    const editor_rows = self.editor_rows;

    switch (key) {
        .arrow_left => self.cursor.move(.left, editor_rows),
        .arrow_down => self.cursor.move(.down, editor_rows),
        .arrow_up => self.cursor.move(.up, editor_rows),
        .arrow_right => self.cursor.move(.right, editor_rows),
        .page_up, .page_down => {
            const direction: term.Cursor.Direction = blk: {
                if (key == .page_up) {
                    self.cursor.y = self.cursor.offset_y;
                    break :blk .up;
                }

                const row_end = self.cursor.offset_y + (window_size.row - 1);
                self.cursor.y = if (row_end > editor_rows.len) editor_rows.len else row_end;
                break :blk .down;
            };

            for (0..window_size.row) |_| self.cursor.move(direction, editor_rows);
        },
        .home => self.cursor.x = 0,
        .end => self.cursor.x = if (self.cursor.currentRow(editor_rows)) |row| row.len else 0,
        .other => |byte| {
            if (byte == ctrlKey('q')) {
                quit.* = true;
                return;
            }
            switch (byte) {
                'a', 'h' => self.cursor.move(.left, editor_rows),
                's', 'j' => self.cursor.move(.down, editor_rows),
                'w', 'k' => self.cursor.move(.up, editor_rows),
                'd', 'l' => self.cursor.move(.right, editor_rows),
                else => {},
            }
        },
        else => {},
    }
}

fn writeWelcomeMsg(self: *Editor, window_col_size: usize) !void {
    const fmt = "SSED -- version {s}\r\n";
    const length = std.fmt.count(fmt, .{editor_version});
    const padding = if (window_col_size > length) (window_col_size - length) / 2 else 0;
    try self.cursor.clearLine();
    try self.writer.splatByteAll(' ', padding);
    try self.writer.print(fmt, .{editor_version});
}

fn writeStatusLine(self: *Editor, io: Io, window_col_size: usize) !void {
    const editor_rows = self.editor_rows;

    try self.writer.writeAll(ctrl_seq_prefix ++ "7m"); // switch to inverted colors
    var status_left_buffer: [64]u8 = undefined;
    const filename = if (self.filename.len > 30) self.filename[0..30] else self.filename;
    const status_line_left = try mem.print(&status_left_buffer, " {s:<[1]} - {[2]} lines", .{ filename, 30, editor_rows.len });

    var status_right_buffer: [24]u8 = undefined;
    const status_line_right = try mem.print(&status_right_buffer, "{d}/{d} ", .{ self.cursor.y + 1, editor_rows.len });

    try self.cursor.clearLine();
    try self.writer.writeAll(status_line_left);
    const status_text_length = status_line_left.len + status_line_right.len;
    if (window_col_size > status_text_length) try self.writer.splatByteAll(' ', window_col_size - status_text_length);
    try self.writer.writeAll(status_line_right);
    try self.writer.writeAll(ctrl_seq_prefix ++ "m"); // switch back to normal
    try self.writer.writeAll("\r\n");

    try self.cursor.clearLine();
    if (self.status_msg.get(io)) |msg| try self.writer.writeAll(msg);
}

fn ctrlKey(byte: u8) u8 {
    return byte & std.ascii.control_code.us;
}

fn getCursorRenderX(line: []const u8, x: usize) usize {
    var render_x: usize = 0;
    for (0..x) |i| {
        if (line[i] != '\t') {
            render_x += 1;
            continue;
        }

        render_x += editor_tab_size - (render_x % editor_tab_size);
    }

    return render_x;
}
