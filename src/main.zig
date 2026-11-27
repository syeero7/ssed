const std = @import("std");
const mem = std.mem;
const posix = std.posix;
const ascii = std.ascii;
const Io = std.Io;

const escape_seq_prefix = "\x1b[";
const editor_version = "0.0.1"; // TODO: get version from build.zig.zon

const Key = union(enum) {
    const Control = enum {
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
    };

    byte: u8,
    control: Control,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    const stdin = Io.File.stdin();
    defer stdin.close(io);

    const stdout = Io.File.stdout();
    defer stdout.close(io);

    const raw_mode = try RawMode.init();
    defer raw_mode.deinit();

    const file: ?Io.File = blk: {
        var iterator = init.minimal.args.iterate();
        defer iterator.deinit();

        if (!iterator.skip()) break :blk null;
        const path = iterator.next() orelse break :blk null;
        break :blk try Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
    };
    defer if (file) |f| f.close(io);

    var stdin_buffer: [1024]u8 = undefined;
    var stdin_reader = stdin.reader(io, &stdin_buffer);
    const reader = &stdin_reader.interface;

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = stdout.writer(io, &stdout_buffer);
    const writer = &stdout_writer.interface;

    const window_size = try getWindowSize(writer, reader);
    var cursor: struct { x: u16, y: u16 } = .{ .x = 0, .y = 0 };

    defer {
        writer.writeAll(escape_seq_prefix ++ "2J") catch {}; // clear the screen
        writer.writeAll(escape_seq_prefix ++ "H") catch {};
        writer.flush() catch {};
    }

    var editor_rows: [][]const u8 = undefined;
    defer if (file != null) {
        for (editor_rows) |row| gpa.free(row);
        gpa.free(editor_rows);
    };
    if (file) |f| {
        // HACK
        var file_buffer: [1024]u8 = undefined;
        var file_reader = f.reader(io, &file_buffer);
        const f_reader = &file_reader.interface;

        var row_list: std.ArrayList([]const u8) = .empty;
        errdefer row_list.deinit(gpa);

        const max_columns: usize = @intCast(window_size.col);
        while (true) {
            const line = f_reader.takeDelimiterExclusive('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    const truncated_line = reader.readAllocShort(gpa, max_columns) catch |err2| switch (err2) {
                        error.EndOfStream => break,
                        else => return err2,
                    };
                    errdefer gpa.free(truncated_line);
                    try row_list.append(gpa, truncated_line);

                    _ = f_reader.discardDelimiterInclusive('\n') catch |err3| switch (err3) {
                        error.EndOfStream => break,
                        else => return err3,
                    };

                    continue;
                },
                error.EndOfStream => break,
                else => return err,
            };

            f_reader.toss(1);
            const exclude_cr = mem.trimEnd(u8, line, "\r");
            const truncated_line = if (exclude_cr.len > max_columns) exclude_cr[0..max_columns] else exclude_cr;
            const line_copy = try gpa.dupe(u8, truncated_line);
            errdefer gpa.free(line_copy);
            try row_list.append(gpa, line_copy);
        }

        editor_rows = try row_list.toOwnedSlice(gpa);
    }

    const has_rows_to_draw = file != null and editor_rows.len > 0;

    while (true) {
        try writer.writeAll(escape_seq_prefix ++ "?25l"); // hide cursor
        try writer.writeAll(escape_seq_prefix ++ "H"); // reposition the cursor at top left corner. equivalent to \x1b[1;1H;

        for (0..window_size.row) |i| {
            if (!has_rows_to_draw and i == window_size.row / 2) {
                const welcome_msg_fmt = "SSED -- version {s}\r\n";
                const padding = (window_size.col - ((welcome_msg_fmt.len - 5) + editor_version.len)) / 2;

                for (0..padding - 1) |_| try writer.writeByte(' ');
                try writer.print(welcome_msg_fmt, .{editor_version});
                try writer.writeAll(escape_seq_prefix ++ "K");
                continue;
            }

            if (has_rows_to_draw and i < editor_rows.len) {
                try writer.writeAll(editor_rows[i]);
            } else {
                try writer.writeByte('~');
            }

            try writer.writeAll(escape_seq_prefix ++ "K"); // clear line from active cursor position to end of the line
            if (i < window_size.row - 1) try writer.writeAll("\r\n");
        }

        var cursor_buf: [24]u8 = undefined;
        try writer.writeAll(try mem.print(&cursor_buf, escape_seq_prefix ++ "{d};{d}H", .{ cursor.y + 1, cursor.x + 1 }));
        try writer.writeAll(escape_seq_prefix ++ "?25h"); // show cursor
        try writer.flush();

        const key = readKey(reader) catch |err| switch (err) {
            error.EndOfStream => continue,
            else => return err,
        };

        sw: switch (key) {
            .byte => |byte| {
                if (byte == ctrlKey('q')) break;
                switch (byte) {
                    'a', 'h' => cursor.x -= if (cursor.x == 0) 0 else 1,
                    's', 'j' => cursor.y = @min(cursor.y + 1, window_size.row - 1),
                    'w', 'k' => cursor.y -= if (cursor.y == 0) 0 else 1,
                    'd', 'l' => cursor.x = @min(cursor.x + 1, window_size.col - 1),
                    else => {},
                }
            },
            .control => |control| switch (control) {
                .arrow_left => continue :sw .{ .byte = 'a' },
                .arrow_down => continue :sw .{ .byte = 's' },
                .arrow_up => continue :sw .{ .byte = 'w' },
                .arrow_right => continue :sw .{ .byte = 'd' },
                .page_up, .page_down => {
                    var rows = window_size.row;
                    while (rows > 0) : (rows -= 1) {
                        if (control == .page_up) {
                            cursor.y -= if (cursor.y == 0) 0 else 1;
                        } else {
                            cursor.y = @min(cursor.y + 1, window_size.row - 1);
                        }
                    }
                },
                .home => cursor.x = 0,
                .end => cursor.x = window_size.col - 1,
                else => {},
            },
        }
    }
}

fn readKey(reader: *Io.Reader) !Key {
    const byte = try reader.takeByte();
    if (byte != ascii.control_code.esc) return .{ .byte = byte };
    var sequence_buf: [3]u8 = undefined;
    sequence_buf[0] = reader.takeByte() catch return .{ .control = .escape };
    sequence_buf[1] = reader.takeByte() catch return .{ .control = .escape };

    if (sequence_buf[0] == 'O') switch (sequence_buf[1]) {
        'H' => return .{ .control = .home },
        'F' => return .{ .control = .end },
        else => {},
    };

    if (sequence_buf[0] != '[') return .{ .control = .escape };
    if (sequence_buf[1] >= '0' and sequence_buf[1] <= '9') {
        sequence_buf[2] = reader.takeByte() catch return .{ .control = .escape };
        if (sequence_buf[2] == '~') switch (sequence_buf[1]) {
            '5' => return .{ .control = .page_up },
            '6' => return .{ .control = .page_down },
            '3' => return .{ .control = .delete },
            '1', '7' => return .{ .control = .home },
            '4', '8' => return .{ .control = .end },
            else => {},
        };

        return .{ .control = .escape };
    }

    switch (sequence_buf[1]) {
        'A' => return .{ .control = .arrow_up },
        'B' => return .{ .control = .arrow_down },
        'C' => return .{ .control = .arrow_right },
        'D' => return .{ .control = .arrow_left },
        'H' => return .{ .control = .home },
        'F' => return .{ .control = .end },
        else => {},
    }

    return .{ .control = .escape };
}

fn ctrlKey(byte: u8) u8 {
    return byte & ascii.control_code.us;
}

fn getWindowSize(writer: *Io.Writer, reader: *Io.Reader) !posix.winsize {
    var window_size: posix.winsize = undefined;
    const err = posix.system.ioctl(posix.STDOUT_FILENO, posix.T.IOCGWINSZ, @intFromPtr(&window_size));
    if (err != -1 and window_size.col > 0) return window_size;

    const size = try getCursorPosition(writer, reader);
    window_size.row = size.row;
    window_size.col = size.col;
    return window_size;
}

fn getCursorPosition(writer: *Io.Writer, reader: *Io.Reader) !struct { row: u16, col: u16 } {
    try writer.writeAll(escape_seq_prefix ++ "999C" ++ escape_seq_prefix ++ "999B"); // move cursor right 999 then cursor down 999
    try writer.writeAll(escape_seq_prefix ++ "6n"); // report active cursor position
    try writer.flush();

    const sequence = try reader.takeDelimiterExclusive('R');
    const sequence_rest = mem.cutPrefix(u8, sequence, escape_seq_prefix) orelse return error.EscSeqPrefixNotFound;
    const row_str, const col_str = mem.cutScalar(u8, sequence_rest, ';') orelse return error.RowColSepatatorNotFound;

    const row = try std.fmt.parseInt(u16, row_str, 10);
    const col = try std.fmt.parseInt(u16, col_str, 10);
    return .{ .row = row, .col = col };
}

const RawMode = struct {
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
            std.debug.print("raw mode deinit err: {any}\r\n", .{err});
            return;
        };
    }
};
