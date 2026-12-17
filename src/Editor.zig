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

    pub fn clear(self: *@This()) void {
        @memset(&self.buffer, 0);
        self.text = "";
        self.timestamp = .{ .raw = .zero, .clock = .awake };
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
line_starts: std.ArrayList(usize),
file: ?Io.File = null,

has_unsaved_text: bool = false,
filename: ?[]const u8 = null,
should_free_filename: bool = false,
status_msg: StatusMsg = .init(),
escape_code: term.EscapeCode,
render_buffer: ?std.ArrayList(u8) = null,
search_last_match: ?usize = null,

pub fn init(
    allocator: Allocator,
    reader: *Io.Reader,
    writer: *Io.Writer,
    gap_buffer: *GapBuffer,
    filename: ?[]const u8,
) !Editor {
    const buffer_length = gap_buffer.length();
    var line_starts: std.ArrayList(usize) = .empty;
    errdefer line_starts.deinit(allocator);

    try line_starts.append(allocator, 0);
    for (0..buffer_length) |index| {
        if (gap_buffer.charAt(index) != '\n') continue;
        if (index == buffer_length - 1) break;
        try line_starts.append(allocator, index + 1);
    }

    return .{
        .reader = reader,
        .writer = writer,
        .gap_buffer = gap_buffer,
        .escape_code = .init(writer),
        .line_starts = line_starts,
        .filename = filename,
    };
}

pub fn deinit(self: *Editor, io: Io, allocator: Allocator) void {
    if (self.render_buffer) |*buf| buf.deinit(allocator);
    if (self.should_free_filename) allocator.free(self.filename.?);
    if (self.file) |file| file.close(io);
    self.line_starts.deinit(allocator);

    self.escape_code.clearScreen() catch {};
    self.escape_code.resetCursor() catch {};
    self.writer.flush() catch {};
}

pub fn save(self: *Editor, io: Io, file: Io.File) !void {
    var buffer: [1024]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    const writer = &file_writer.interface;

    try writer.writeAll(self.gap_buffer.getPrefix());
    try writer.writeAll(self.gap_buffer.getSuffix());
    try writer.flush();
    self.has_unsaved_text = false;
}

pub fn render(self: *Editor, io: Io, allocator: Allocator, window_size: term.WindowSize) !void {
    self.scroll(window_size);
    try self.escape_code.hideCursor();
    try self.escape_code.resetCursor();

    // TODO: show line numbers

    const has_text_to_render = self.filename != null and self.gap_buffer.length() > 0;
    const line_starts = self.line_starts.items;

    for (0..window_size.row) |i| {
        const row_index = i + self.cursor_offset_y;
        if (!has_text_to_render and i == window_size.row / 2) {
            try self.writeWelcomeMsg(window_size.col);
            continue;
        }

        try self.escape_code.clearLine();
        if (has_text_to_render and row_index < line_starts.len) {
            try self.writeRow(allocator, row_index, window_size.col);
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

pub fn handleKeyPress(
    self: *Editor,
    io: Io,
    allocator: Allocator,
    key: kbd.Key,
    quit: *bool,
    window_size: term.WindowSize,
) !void {
    switch (key) {
        .arrow_left => self.move(.left),
        .arrow_down => self.move(.down),
        .arrow_up => self.move(.up),
        .arrow_right => self.move(.right),
        .page_up, .page_down => {
            const direction: CursorDirection = if (key == .page_up) blk: {
                self.cursor_y = self.cursor_offset_y;
                break :blk .up;
            } else blk: {
                const row_end = self.cursor_offset_y + (window_size.row - 1);
                const line_count = self.line_starts.items.len;
                self.cursor_y = if (row_end > line_count) line_count else row_end;
                break :blk .down;
            };

            for (0..window_size.row) |_| self.move(direction);
        },
        .home => self.cursor_x = 0,
        .end => self.cursor_x = self.getCursorLineLength(),
        .enter => try self.insert(allocator, '\n'),
        .force_quit => {
            quit.* = true;
            return;
        },
        .delete, .backspace => {
            if (key == .delete) self.move(.right);
            try self.delete(allocator);
        },
        .other => |byte| switch (byte) {
            kbd.ctrlKey('q') => {
                if (self.has_unsaved_text) {
                    try self.status_msg.set(io, "WARNING! file has unsaved changes. press Ctrl+Alt+Q to quit without saving", .{});
                    return;
                }

                quit.* = true;
                return;
            },
            kbd.ctrlKey('h'), kbd.ctrlKey('l') => return,
            kbd.ctrlKey('f') => try self.search(io, allocator, window_size),
            kbd.ctrlKey('s') => {
                if (!self.has_unsaved_text or self.filename == null) return;

                if (self.file == null) {
                    var buffer: [256]u8 = undefined;
                    const filename = self.filename orelse blk: {
                        const input = self.prompt(io, allocator, &buffer, "save as", window_size, null) catch |err| switch (err) {
                            error.InputTooLong => {
                                try self.status_msg.set(io, "filepath is too long", .{});
                                return;
                            },
                            else => return err,
                        } orelse return self.status_msg.set(io, "save aborted", .{});

                        break :blk input;
                    };

                    self.file = try Io.Dir.cwd().createFile(io, filename, .{});
                    if (self.filename == null) {
                        self.filename = try allocator.dupe(u8, filename);
                        self.should_free_filename = true;
                    }
                }

                if (self.file) |file| self.save(io, file) catch |err| {
                    try self.status_msg.set(io, "save failed! err: {s}", .{@errorName(err)});
                    return;
                };

                try self.status_msg.set(io, "{d} bytes written to disk", .{self.gap_buffer.length()});
                return;
            },
            // TODO: add vim like modes (insert,normal)
            else => try self.insert(allocator, byte),
        },
        else => {},
    }
}

fn writeRow(self: *Editor, allocator: Allocator, row_index: usize, window_col_size: usize) !void {
    var len: usize = 0;
    var buffer: [256]u8 = undefined;
    var should_clear_heap_buffer = false;
    const buffer_to_use: enum { stack, heap } = .stack;
    const start, const end = self.getLineOffsets(row_index);
    defer if (should_clear_heap_buffer) self.render_buffer.?.clearRetainingCapacity();

    for (start..end) |index| {
        const byte = self.gap_buffer.charAt(index);
        if (byte == '\r' or byte == '\n') continue;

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
    const line_count = self.line_starts.items.len;
    // TODO: show current and max columns
    try self.escape_code.invertColor();
    var status_left_buffer: [64]u8 = undefined;
    const filename = if (self.filename) |filename| if (filename.len > 30) filename[0..30] else filename else "[No Name]";
    const modified_status = if (self.has_unsaved_text) "(modified)" else "";
    const status_line_left = try mem.print(&status_left_buffer, " {s} {s}", .{ filename, modified_status });

    var status_right_buffer: [24]u8 = undefined;
    const status_line_right = try mem.print(&status_right_buffer, "{d}/{d} ", .{ self.cursor_y + 1, line_count });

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

fn insert(self: *Editor, allocator: Allocator, byte: u8) !void {
    var len: usize = 0;
    var bytes: [2]u8 = undefined;
    var index: usize = 0;

    const line_starts = self.line_starts.items;
    if (self.cursor_y < line_starts.len) {
        index = line_starts[self.cursor_y] + self.cursor_x;
        bytes[0] = byte;
        len = 1;
    } else blk: {
        index = self.gap_buffer.length();
        if (index > 0 and self.gap_buffer.charAt(index - 1) == '\n') {
            bytes[0] = byte;
            len = 1;
            break :blk;
        }

        bytes[0] = '\n';
        bytes[1] = byte;
        len = 2;
    }

    try self.gap_buffer.insert(allocator, bytes[0..len], index);
    try self.updateLineCache(allocator, index);
    self.cursor_x += 1;
    if (bytes[0] == '\n') {
        self.cursor_y += 1;
        self.cursor_x = 0;
    }
    self.has_unsaved_text = true;
}

fn delete(self: *Editor, allocator: Allocator) !void {
    const line_starts = self.line_starts.items;
    const index = if (self.cursor_y < line_starts.len) line_starts[self.cursor_y] + self.cursor_x else self.gap_buffer.length();
    if (index == 0) return;

    const deleted_bytes = self.gap_buffer.delete(index, 1).?;
    const prev_line_last_character = if (self.cursor_y > 0) blk: {
        self.cursor_y -= 1;
        defer self.cursor_y += 1;
        const len = self.getCursorLineLength();
        break :blk if (len > 0) len - 1 else 0;
    } else 0;

    try self.updateLineCache(allocator, index);
    if (deleted_bytes[0] == '\n' and self.cursor_y > 0) self.cursor_y -= 1;
    self.cursor_x = if (self.cursor_x > 0) self.cursor_x - 1 else prev_line_last_character;
    self.has_unsaved_text = true;
}

fn updateLineCache(self: *Editor, allocator: Allocator, start: usize) !void {
    _ = start;
    // HACK:  should only clear from current line start
    self.line_starts.clearRetainingCapacity();
    const buffer_length = self.gap_buffer.length();

    try self.line_starts.append(allocator, 0);
    for (0..buffer_length) |i| {
        if (self.gap_buffer.charAt(i) != '\n') continue;
        if (i == buffer_length - 1) break;
        try self.line_starts.append(allocator, i + 1);
    }
}

fn searchCallback(self: *Editor, query: []const u8, key: kbd.Key) void {
    var index: usize = 0;
    const direction: enum { forward, backward } = sw: switch (key) {
        .enter, .escape => {
            self.search_last_match = null;
            return;
        },
        .arrow_right, .arrow_down => {
            index = (self.search_last_match orelse 0) + query.len;
            break :sw .forward;
        },
        .arrow_left, .arrow_up => {
            index = self.search_last_match orelse return;
            break :sw .backward;
        },
        .delete, .backspace, .other => {
            self.search_last_match = null;
            break :sw .forward;
        },
        else => .forward,
    };
    const prefix = self.gap_buffer.getPrefix();
    const suffix = self.gap_buffer.getSuffix();
    const line_start_slice = self.line_starts.items;

    if (index < prefix.len) {
        switch (direction) {
            .forward => if (mem.findPos(u8, prefix, index, query)) |match| {
                const line_start = if (mem.findScalarLast(u8, prefix[0..match], '\n')) |i| i + 1 else 0;
                const line_index = mem.findScalar(usize, line_start_slice, line_start).?;
                self.cursor_y = line_index;
                self.cursor_x = match - line_start;
                self.search_last_match = match;
                self.cursor_offset_y = line_start_slice.len;
            },
            .backward => if (mem.findLast(u8, prefix[0..index], query)) |match| {
                const line_start = if (mem.findScalarLast(u8, prefix[0..match], '\n')) |i| i + 1 else 0;
                const line_index = mem.findScalar(usize, line_start_slice, line_start).?;
                self.cursor_y = line_index;
                self.cursor_x = match - line_start;
                self.search_last_match = match;
                self.cursor_offset_y = line_start_slice.len;
            },
        }
    } else {
        std.debug.assert(index >= prefix.len and index < self.gap_buffer.length());
        switch (direction) {
            .forward => if (mem.findPos(u8, suffix, index - prefix.len, query)) |match| {
                const line_start = blk: {
                    if (mem.findScalarLast(u8, suffix[0..match], '\n')) |i| break :blk prefix.len + i + 1;
                    if (mem.findScalarLast(u8, prefix, '\n')) |i| break :blk i + 1;
                    break :blk 0;
                };
                const line_index = mem.findScalar(usize, line_start_slice, line_start).?;
                self.cursor_y = line_index;
                self.cursor_x = (prefix.len + match) - line_start;
                self.search_last_match = prefix.len + match;
                self.cursor_offset_y = line_start_slice.len;
            },
            .backward => if (mem.findLast(u8, suffix[0..(index - prefix.len)], query)) |match| {
                const line_start = blk: {
                    if (mem.findScalarLast(u8, suffix[0..match], '\n')) |i| break :blk prefix.len + i + 1;
                    if (mem.findScalarLast(u8, prefix, '\n')) |i| break :blk i + 1;
                    break :blk 0;
                };
                const line_index = mem.findScalar(usize, line_start_slice, line_start).?;
                self.cursor_y = line_index;
                self.cursor_x = (prefix.len + match) - line_start;
                self.search_last_match = prefix.len + match;
                self.cursor_offset_y = line_start_slice.len;
            } else if (mem.findLast(u8, prefix, query)) |match| {
                const line_start = if (mem.findScalarLast(u8, prefix[0..match], '\n')) |i| i + 1 else 0;
                const line_index = mem.findScalar(usize, line_start_slice, line_start).?;
                self.cursor_y = line_index;
                self.cursor_x = match - line_start;
                self.search_last_match = match;
                self.cursor_offset_y = line_start_slice.len;
            },
        }
    }
}

fn search(self: *Editor, io: Io, allocator: Allocator, window_size: term.WindowSize) !void {
    const cursor_y = self.cursor_y;
    const cursor_x = self.cursor_x;
    const offset_y = self.cursor_offset_y;
    const offset_x = self.cursor_offset_x;

    var buffer: [64]u8 = undefined;
    _ = self.prompt(io, allocator, &buffer, "Search", window_size, searchCallback) catch |err| switch (err) {
        error.InputTooLong => {
            try self.status_msg.set(io, "search query is too long", .{});
            return;
        },
        else => return err,
    } orelse {
        self.cursor_y = cursor_y;
        self.cursor_x = cursor_x;
        self.cursor_offset_y = offset_y;
        self.cursor_offset_x = offset_x;
    };
}

fn prompt(
    self: *Editor,
    io: Io,
    allocator: Allocator,
    buffer: []u8,
    comptime fmt_prefix: []const u8,
    window_size: term.WindowSize,
    callback: ?fn (*Editor, []const u8, kbd.Key) void,
) !?[]const u8 {
    var len: usize = 0;

    try self.status_msg.set(io, fmt_prefix ++ ": {s}", .{buffer[0..len]});
    try self.render(io, allocator, window_size);
    defer self.status_msg.clear();

    while (true) {
        const key = kbd.readKey(self.reader) catch |err| switch (err) {
            error.EndOfStream => continue,
            else => return err,
        };

        defer if (callback) |cb| switch (key) {
            .enter, .escape => @call(.auto, cb, .{ self, buffer[0..@min(len, buffer.len)], key }),
            else => {},
        };

        switch (key) {
            .enter => return buffer[0..len],
            .escape => return null,
            .delete, .backspace => {
                if (len > 0) len -= 1;
                if (callback) |cb| @call(.auto, cb, .{ self, buffer[0..len], key });
            },
            .other => |byte| {
                if (std.ascii.isControl(byte)) continue;
                if (len >= buffer.len) return error.InputTooLong;

                buffer[len] = byte;
                len += 1;

                if (callback) |cb| @call(.auto, cb, .{ self, buffer[0..len], key });
            },
            .arrow_up,
            .arrow_down,
            .arrow_left,
            .arrow_right,
            => if (callback) |cb| @call(.auto, cb, .{ self, buffer[0..@min(len, buffer.len)], key }),
            else => continue,
        }

        try self.status_msg.set(io, fmt_prefix ++ ": {s}", .{buffer[0..len]});
        try self.render(io, allocator, window_size);
    }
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
    const line_count = self.line_starts.items.len;
    switch (direction) {
        .up => {
            if (self.cursor_y > 0) self.cursor_y -= 1;
        },
        .down => {
            if (self.cursor_y < line_count) self.cursor_y += 1;
        },
        .left => {
            if (self.cursor_x > 0) {
                self.cursor_x -= 1;
                return;
            }

            if (self.cursor_y > 0) {
                self.cursor_y -= 1;
                self.cursor_x = self.getCursorLineLength();
            }
        },
        .right => {
            const row_length = self.getCursorLineLength();
            if (self.cursor_x < row_length) {
                self.cursor_x += 1;
                return;
            }

            if (self.cursor_x == row_length) {
                if (self.cursor_y < line_count) self.cursor_y += 1;
                self.cursor_x = 0;
            }
        },
    }

    const row_length = self.getCursorLineLength();
    if (self.cursor_x > row_length) self.cursor_x = row_length;
}

fn getCursorLineLength(self: Editor) usize {
    const start, var end = self.getLineOffsets(self.cursor_y);
    const index = if (end > 0) end - 1 else return end;
    if (self.gap_buffer.charAt(index) == '\n') end -= 1;
    return end - start;
}

/// return line start and line end including '\n'
fn getLineOffsets(self: Editor, line_index: usize) struct { usize, usize } {
    const line_starts = self.line_starts.items;
    if (line_index >= line_starts.len) return .{ 0, 0 };
    const start = if (line_index < line_starts.len) line_starts[line_index] else 0;
    const end = if (line_index + 1 < line_starts.len) line_starts[line_index + 1] else self.gap_buffer.length();
    return .{ start, end };
}

fn updateCursorRenderX(self: *Editor) void {
    var cursor_x: usize = 0;
    const start, const end = self.getLineOffsets(self.cursor_y);

    self.cursor_render_x = 0;
    for (start..end) |index| {
        if (cursor_x == self.cursor_x) break;
        defer cursor_x += 1;
        if (self.gap_buffer.charAt(index) != '\t') {
            self.cursor_render_x += 1;
            continue;
        }

        self.cursor_render_x += getNextTabStop(self.cursor_render_x);
    }
}
