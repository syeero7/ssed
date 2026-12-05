const std = @import("std");
const posix = std.posix;
const mem = std.mem;
const Io = std.Io;

pub const WindowSize = struct { row: usize, col: usize };

pub const EscapeCode = struct {
    pub const control_sequence_introducer = "\x1b[";

    writer: *Io.Writer,

    /// methods doesn't call stdout_writer.flush()
    pub fn init(stdout_writer: *Io.Writer) EscapeCode {
        return .{ .writer = stdout_writer };
    }

    pub fn showCursor(self: @This()) !void {
        try self.innerWrite("?25h");
    }

    pub fn hideCursor(self: @This()) !void {
        try self.innerWrite("?25l");
    }

    pub fn clearLine(self: @This()) !void {
        try self.innerWrite("K");
    }

    pub fn clearScreen(self: @This()) !void {
        try self.innerWrite("2J");
    }

    pub fn resetCursor(self: @This()) !void {
        try self.innerWrite("H");
    }

    pub fn setCursor(self: @This(), cursor_y: usize, cursor_x: usize) !void {
        try self.innerPrint("{d};{d}H", .{ cursor_y, cursor_x });
    }

    pub fn cursorRight(self: @This(), cursor_x: usize) !void {
        try self.innerPrint("{d}C", .{cursor_x});
    }

    pub fn cursorDown(self: @This(), cursor_y: usize) !void {
        try self.innerPrint("{d}B", .{cursor_y});
    }

    pub fn reportCursorPosition(self: @This()) !void {
        try self.innerWrite("6n");
    }

    pub fn invertColor(self: @This()) !void {
        try self.innerWrite("7m");
    }

    pub fn resetColor(self: @This()) !void {
        try self.innerWrite("m");
    }

    fn innerPrint(self: @This(), comptime seq_suffix_fmt: []const u8, args: anytype) !void {
        try self.writer.print(control_sequence_introducer ++ seq_suffix_fmt, args);
    }

    fn innerWrite(self: @This(), comptime seq_suffix: []const u8) !void {
        try self.writer.writeAll(control_sequence_introducer ++ seq_suffix);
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

pub fn getWindowSize(writer: *Io.Writer, reader: *Io.Reader) !WindowSize {
    var window_size: posix.winsize = undefined;
    const code = posix.system.ioctl(posix.STDOUT_FILENO, posix.T.IOCGWINSZ, @intFromPtr(&window_size));
    if (code == -1 or window_size.col == 0) {
        const position = try getCursorPosition(writer, reader);
        window_size.row = @intCast(position.row);
        window_size.col = @intCast(position.col);
    }

    window_size.row -= 2;
    return .{
        .row = @intCast(window_size.row),
        .col = @intCast(window_size.col),
    };
}

pub fn getCursorPosition(writer: *Io.Writer, reader: *Io.Reader) !WindowSize {
    const escape_code = EscapeCode.init(writer);
    try escape_code.cursorRight(999);
    try escape_code.cursorDown(999);
    try escape_code.reportCursorPosition();
    try writer.flush();

    const sequence = try reader.takeDelimiterExclusive('R');
    const seq_suffix = mem.cutPrefix(u8, sequence, EscapeCode.control_sequence_introducer).?;
    const row_str, const col_str = mem.cutScalar(u8, seq_suffix, ';').?;

    return .{
        .row = try std.fmt.parseInt(u16, row_str, 10),
        .col = try std.fmt.parseInt(u16, col_str, 10),
    };
}
