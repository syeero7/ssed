const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Allocator = mem.Allocator;

const GapBuffer = @import("GapBuffer.zig");
const term = @import("terminal.zig");
const kbd = @import("keyboard.zig");

const editor_version = "0.0.1"; // TODO: get version from build.zig.zon
const editor_tab_size = 8;

const Editor = @This();

const CursorDirection = enum {
    up,
    down,
    left,
    right,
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

cursor_x: usize = 0,
cursor_y: usize = 0,
cursor_offset_y: usize = 0,
cursor_offset_x: usize = 0,
cursor_render_x: usize = 0,

gap_buffer: *GapBuffer,
total_rows: usize = 0,
cursor_row: []const u8,

filename: ?[]const u8 = null,
status_msg: StatusMsg = .init(),
escape_code: term.EscapeCode,
render_buffer: ?std.ArrayList(u8) = null,

pub fn init(
    reader: *Io.Reader,
    writer: *Io.Writer,
    gap_buffer: *GapBuffer,
    filename: ?[]const u8,
) Editor {
    const prefix = gap_buffer.getPrefix();
    const first_line_end = mem.findScalar(u8, prefix, '\n') orelse prefix.len;

    return .{
        .reader = reader,
        .writer = writer,
        .gap_buffer = gap_buffer,
        .escape_code = .init(writer),
        .cursor_row = prefix[0..first_line_end],
        .filename = filename,
    };
}

pub fn deinit(self: *Editor, allocator: Allocator) void {
    if (self.render_buffer != null) self.render_buffer.?.deinit(allocator);

    self.escape_code.clearScreen() catch {};
    self.escape_code.resetCursor() catch {};
    self.writer.flush() catch {};
}

pub fn render(self: *Editor, io: Io, allocator: Allocator, window_size: term.WindowSize) !void {
    const prefix = self.gap_buffer.getPrefix();
    const suffix = self.gap_buffer.getSuffix();
    const has_rows_to_draw = (prefix.len > 0 or suffix.len > 0) and self.filename != null;

    self.scroll(window_size);
    try self.escape_code.hideCursor();
    try self.escape_code.resetCursor();

    // TODO: soft wrap lines
    // TODO: show line numbers
    for (0..window_size.row) |i| {
        const row_index = i + self.cursor_offset_y;
        if (!has_rows_to_draw and i == window_size.row / 2) {
            try self.writeWelcomeMsg(window_size.col);
            continue;
        }

        try self.escape_code.clearLine();
        if (has_rows_to_draw and row_index < editor_rows.len) {
            try self.writeRow(allocator, editor_rows[row_index], window_size.col);
        } else {
            try self.writer.writeByte('~');
        }

        try self.writer.writeAll("\r\n");
    }

    try self.writeStatusLine(io, window_size.col);

    try self.escape_code.setCursor(
        (self.cursor_y - self.cursor_offset_y) + 1,
        (self.cursor_render_x - self.cursor_offset_x) + 1,
    );
    try self.escape_code.showCursor();
    try self.writer.flush();
}

pub fn handleKeyPress(self: *Editor, key: kbd.Key, quit: *bool, window_size: term.WindowSize) void {
    const editor_rows = self.editor_rows;

    switch (key) {
        .arrow_left => self.move(.left),
        .arrow_down => self.move(.down),
        .arrow_up => self.move(.up),
        .arrow_right => self.move(.right),
        .page_up, .page_down => {
            const direction: CursorDirection = blk: {
                if (key == .page_up) {
                    self.cursor_y = self.cursor_offset_y;
                    break :blk .up;
                }

                const row_end = self.cursor_offset_y + (window_size.row - 1);
                self.cursor_y = if (row_end > editor_rows.len) editor_rows.len else row_end;
                break :blk .down;
            };

            for (0..window_size.row) |_| self.move(direction);
        },
        .home => self.cursor_x = 0,
        .end => self.cursor_x = if (self.getCursorRow()) |row| row.len else 0,
        .other => |byte| {
            if (kbd.isCtrl('q', byte)) {
                quit.* = true;
                return;
            }
            switch (byte) {
                'a', 'h' => self.move(.left),
                's', 'j' => self.move(.down),
                'w', 'k' => self.move(.up),
                'd', 'l' => self.move(.right),
                else => {},
            }
        },
        else => {},
    }
}

fn writeRow(self: *Editor, allocator: Allocator, row: []const u8, window_col_size: usize) !void {
    var len: usize = 0;
    var buffer: [256]u8 = undefined;
    var should_clear_heap_buffer = false;
    const buffer_to_use: enum { stack, heap } = .stack;
    defer if (should_clear_heap_buffer) self.render_buffer.?.clearRetainingCapacity();

    for (row) |byte| {
        sw: switch (buffer_to_use) {
            .heap => {
                if (self.render_buffer == null) self.render_buffer = try .initCapacity(allocator, buffer.len);
                const heap_buffer = &self.render_buffer.?;
                if (!should_clear_heap_buffer) {
                    should_clear_heap_buffer = true;
                    try heap_buffer.appendSlice(allocator, buffer[0..len]);
                }

                if (byte == '\t') {
                    try heap_buffer.appendNTimes(allocator, ' ', getNextTabStop(heap_buffer.items.len));
                    continue;
                }

                try heap_buffer.append(allocator, byte);
            },
            .stack => {
                if (len == buffer.len) continue :sw .heap;
                if (byte == '\t') {
                    const tabs = getNextTabStop(len);
                    if (len + tabs > buffer.len) continue :sw .heap;
                    for (0..tabs) |_| {
                        buffer[len] = ' ';
                        len += 1;
                    }

                    continue;
                }

                buffer[len] = byte;
                len += 1;
            },
        }
    }

    const line = blk: {
        if (self.render_buffer) |buf| if (buf.items.len > 0) break :blk buf.items;
        break :blk buffer[0..len];
    };

    if (line.len > self.cursor_offset_x) {
        const length = self.cursor_offset_x + window_col_size;
        const row_end = if (line.len > length) length else line.len;
        try self.writer.writeAll(line[self.cursor_offset_x..row_end]);
    }
}

fn getNextTabStop(index: usize) usize {
    return editor_tab_size - (index % editor_tab_size);
}

fn writeWelcomeMsg(self: *Editor, window_col_size: usize) !void {
    const fmt = "SSED -- version {s}\r\n";
    const length = std.fmt.count(fmt, .{editor_version});
    const padding = if (window_col_size > length) (window_col_size - length) / 2 else 0;

    try self.escape_code.clearLine();
    try self.writer.splatByteAll(' ', padding);
    try self.writer.print(fmt, .{editor_version});
}

fn writeStatusLine(self: *Editor, io: Io, window_col_size: usize) !void {
    const editor_rows = self.editor_rows;
    // TODO: show current and max columns
    try self.escape_code.invertColor();
    var status_left_buffer: [64]u8 = undefined;
    const filename = if (self.filename) |filename| if (filename.len > 30) filename[0..30] else filename else "[No Name]";
    const status_line_left = try mem.print(&status_left_buffer, " {s:<[1]} - {[2]} lines", .{ filename, 30, editor_rows.len });

    var status_right_buffer: [24]u8 = undefined;
    const status_line_right = try mem.print(&status_right_buffer, "{d}/{d} ", .{ self.cursor_y + 1, editor_rows.len });

    try self.escape_code.clearLine();
    try self.writer.writeAll(status_line_left);
    const status_text_length = status_line_left.len + status_line_right.len;
    if (window_col_size > status_text_length) try self.writer.splatByteAll(' ', window_col_size - status_text_length);
    try self.writer.writeAll(status_line_right);
    try self.escape_code.resetColor();
    try self.writer.writeAll("\r\n");

    try self.escape_code.clearLine();
    if (self.status_msg.get(io)) |msg| try self.writer.writeAll(msg);
}

fn scroll(self: *Editor, window_size: term.WindowSize) void {
    self.updateCursorRenderX();

    if (self.cursor_y < self.cursor_offset_y) self.cursor_offset_y = self.cursor_y;
    if (self.cursor_y >= self.cursor_offset_y + window_size.row)
        self.cursor_offset_y = self.cursor_y - (window_size.row - 1);

    if (self.cursor_x < self.cursor_offset_x) self.cursor_offset_x = self.cursor_render_x;
    if (self.cursor_render_x >= self.cursor_offset_x + window_size.col)
        self.cursor_offset_x = self.cursor_render_x - (window_size.col - 1);
}

fn move(self: *Editor, direction: CursorDirection) void {
    const editor_rows = self.editor_rows;
    switch (direction) {
        .up => {
            if (self.cursor_y > 0) self.cursor_y -= 1;
        },
        .down => {
            if (self.cursor_y < editor_rows.len) self.cursor_y += 1;
        },
        .left => {
            if (self.cursor_x > 0) {
                self.cursor_x -= 1;
                return;
            }

            if (self.cursor_y > 0) {
                self.cursor_y -= 1;
                self.cursor_x = if (self.getCursorRow()) |row| row.len else return;
            }
        },
        .right => {
            const row = self.getCursorRow() orelse return;
            if (self.cursor_x < row.len) {
                self.cursor_x += 1;
                return;
            }

            if (self.cursor_x == row.len) {
                self.cursor_y += 1;
                self.cursor_x = 0;
            }
        },
    }

    const row_length = if (self.getCursorRow()) |row| row.len else 0;
    if (self.cursor_x > row_length) self.cursor_x = row_length;
}

fn getCursorRow(self: *Editor) ?[]const u8 {
    if (self.cursor_y >= self.editor_rows.len) return null;
    return self.editor_rows[self.cursor_y];
}

fn updateCursorRenderX(self: *Editor) void {
    self.cursor_row = self.getCursorRow() orelse {
        self.cursor_render_x = self.cursor_x;
        return;
    };

    self.cursor_render_x = 0;
    for (0..self.cursor_x) |i| {
        if (self.cursor_row[i] != '\t') {
            self.cursor_render_x += 1;
            continue;
        }

        self.cursor_render_x += getNextTabStop(self.cursor_render_x);
    }
}
