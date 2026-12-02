const std = @import("std");
const posix = std.posix;
const mem = std.mem;
const Io = std.Io;

// TODO: duplicate
const ctrl_seq_prefix = "\x1b[";

pub const Cursor = struct {
    x: u16 = 0,
    y: u16 = 0,
    offset_y: u16 = 0,
    offset_x: u16 = 0,
    render_x: u16 = 0,
    stdout_writer: *Io.Writer,

    pub const Position = struct { x: u16, y: u16 };

    pub const Direction = enum {
        up,
        down,
        left,
        right,
    };

    /// methods doesn't call stdout_writer.flush()
    pub fn init(stdout_writer: *Io.Writer) @This() {
        return .{ .stdout_writer = stdout_writer };
    }

    pub fn show(self: @This()) !void {
        try self.stdout_writer.writeAll(ctrl_seq_prefix ++ "?25h");
    }

    pub fn hide(self: @This()) !void {
        try self.stdout_writer.writeAll(ctrl_seq_prefix ++ "?25l");
    }

    pub fn scroll(self: *@This(), window_size: posix.winsize) void {
        if (self.y < self.offset_y) self.offset_y = self.y;
        if (self.y >= self.offset_y + window_size.row) self.offset_y = self.y - (window_size.row - 1);

        if (self.x < self.offset_x) self.offset_x = self.render_x;
        if (self.x >= self.offset_x + window_size.col) self.offset_x = self.render_x - (window_size.col - 1);
    }

    pub fn move(self: *@This(), direction: Direction, editor_rows: []const []const u8) void {
        switch (direction) {
            .up => {
                if (self.y > 0) self.y -= 1;
            },
            .down => {
                if (self.y < @as(u16, @intCast(editor_rows.len))) self.y += 1;
            },
            .left => {
                if (self.x > 0) {
                    self.x -= 1;
                    return;
                }
                if (self.y > 0) {
                    self.y -= 1;
                    const row = self.currentRow(editor_rows) orelse return;
                    self.x = @intCast(row.len);
                }
            },
            .right => {
                const row = self.currentRow(editor_rows) orelse return;
                const row_length: u16 = @intCast(row.len);
                if (self.x < row_length) {
                    self.x += 1;
                    return;
                }
                if (self.x == row_length) {
                    self.y += 1;
                    self.x = 0;
                }
            },
        }

        const row_length: u16 = if (self.currentRow(editor_rows)) |row| @intCast(row.len) else 0;
        if (self.x > row_length) self.x = row_length;
    }

    pub fn currentRow(self: @This(), rows: []const []const u8) ?[]const u8 {
        const index: usize = @intCast(self.y);
        if (index >= rows.len) return null;
        return rows[index];
    }

    /// clear from active cursor position to end of the line
    pub fn clearLine(self: @This()) !void {
        try self.stdout_writer.writeAll(ctrl_seq_prefix ++ "K");
    }

    pub fn render(self: @This()) !void {
        var buffer: [24]u8 = undefined;
        const sequence = try mem.print(&buffer, ctrl_seq_prefix ++ "{d};{d}H", .{
            (self.y - self.offset_y) + 1,
            (self.render_x - self.offset_x) + 1,
        });
        try self.stdout_writer.writeAll(sequence);
    }

    ///  reposition the cursor at top left corner
    pub fn reset(self: @This()) !void {
        try self.stdout_writer.writeAll(ctrl_seq_prefix ++ "H");
    }
};

pub const RawMode = struct {
    termios: posix.termios,

    pub fn init() !@This() {
        const termios = try posix.tcgetattr(posix.STDIN_FILENO);
        var raw = termios;

        inline for ([_][]const u8{ "ECHO", "ICANON", "ISIG", "IEXTEN" }) |flag| {
            @field(raw.lflag, flag) = false;
        }

        inline for ([_][]const u8{ "IXON", "ICRNL", "BRKINT", "INPCK", "ISTRIP" }) |flag| {
            @field(raw.iflag, flag) = false;
        }

        raw.oflag.OPOST = false;
        raw.cflag.CSIZE = .CS8;

        raw.cc[@as(usize, @intCast(@backingInt(posix.V.MIN)))] = 0;
        raw.cc[@as(usize, @intCast(@backingInt(posix.V.TIME)))] = 1;

        try posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, raw);
        return .{ .termios = termios };
    }

    pub fn deinit(self: @This()) void {
        posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, self.termios) catch |err| {
            std.debug.print("raw mode deinit failed: {any}", .{err});
        };
    }
};

pub fn getWindowSize(writer: *Io.Writer, reader: *Io.Reader) !posix.winsize {
    var window_size: posix.winsize = undefined;
    const code = posix.system.ioctl(posix.STDOUT_FILENO, posix.T.IOCGWINSZ, @intFromPtr(&window_size));
    if (code == -1 or window_size.col == 0) {
        const position = try getCursorPosition(writer, reader);
        window_size.row = position.y;
        window_size.col = position.x;
    }

    window_size.row -= 2;
    return window_size;
}

pub fn getCursorPosition(writer: *Io.Writer, reader: *Io.Reader) !Cursor.Position {
    try writer.writeAll(ctrl_seq_prefix ++ "999C" ++ ctrl_seq_prefix ++ "999B"); // move cursor right 999 then cursor down 999
    try writer.writeAll(ctrl_seq_prefix ++ "6n"); // report active cursor position
    try writer.flush();

    const sequence = try reader.takeDelimiterExclusive('R');
    const sequence_rest = mem.cutPrefix(u8, sequence, ctrl_seq_prefix).?;
    const row_str, const col_str = mem.cutScalar(u8, sequence_rest, ';').?;
    return .{
        .y = try std.fmt.parseInt(u16, row_str, 10),
        .x = try std.fmt.parseInt(u16, col_str, 10),
    };
}
