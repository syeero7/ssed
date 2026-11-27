const std = @import("std");
const mem = std.mem;
const posix = std.posix;
const ascii = std.ascii;
const Io = std.Io;

const term = @import("terminal.zig");

const ctrl_seq_prefix = "\x1b[";
const editor_version = "0.0.1"; // TODO: get version from build.zig.zon

const Key = union(enum) {
    const Other = enum {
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
    other: Other,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    const stdin = Io.File.stdin();
    defer stdin.close(io);

    const stdout = Io.File.stdout();
    defer stdout.close(io);

    const raw_mode = try term.RawMode.init();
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

    const window_size = try term.getWindowSize(writer, reader);
    var cursor = term.Cursor.init(writer);

    defer {
        writer.writeAll(ctrl_seq_prefix ++ "2J") catch {}; // clear the screen
        cursor.reset() catch {};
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
        try cursor.hide();
        try cursor.reset();

        for (0..window_size.row) |i| {
            if (!has_rows_to_draw and i == window_size.row / 2) {
                const welcome_msg_fmt = "SSED -- version {s}\r\n";
                const padding = (window_size.col - ((welcome_msg_fmt.len - 5) + editor_version.len)) / 2;

                for (0..padding - 1) |_| try writer.writeByte(' ');
                try writer.print(welcome_msg_fmt, .{editor_version});
                try cursor.clearLine();
                continue;
            }

            if (has_rows_to_draw and i < editor_rows.len) {
                try writer.writeAll(editor_rows[i]);
            } else {
                try writer.writeByte('~');
            }

            try cursor.clearLine();
            if (i < window_size.row - 1) try writer.writeAll("\r\n");
        }

        try cursor.render();
        try cursor.show();
        try writer.flush();

        const key = readKey(reader) catch |err| switch (err) {
            error.EndOfStream => continue,
            else => return err,
        };

        switch (key) {
            .byte => |byte| {
                if (byte == ctrlKey('q')) break;
                switch (byte) {
                    'a', 'h' => cursor.move(.left, window_size),
                    's', 'j' => cursor.move(.down, window_size),
                    'w', 'k' => cursor.move(.up, window_size),
                    'd', 'l' => cursor.move(.right, window_size),
                    else => {},
                }
            },
            .other => |other| switch (other) {
                .arrow_left => cursor.move(.left, window_size),
                .arrow_down => cursor.move(.down, window_size),
                .arrow_up => cursor.move(.up, window_size),
                .arrow_right => cursor.move(.right, window_size),
                .page_up, .page_down => {
                    const direction: term.Cursor.Direction = if (other == .page_up) .up else .down;
                    for (0..window_size.row) |_| cursor.move(direction, window_size);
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
    sequence_buf[0] = reader.takeByte() catch return .{ .other = .escape };
    sequence_buf[1] = reader.takeByte() catch return .{ .other = .escape };

    if (sequence_buf[0] == 'O') switch (sequence_buf[1]) {
        'H' => return .{ .other = .home },
        'F' => return .{ .other = .end },
        else => {},
    };

    if (sequence_buf[0] != '[') return .{ .other = .escape };
    if (sequence_buf[1] >= '0' and sequence_buf[1] <= '9') {
        sequence_buf[2] = reader.takeByte() catch return .{ .other = .escape };
        if (sequence_buf[2] == '~') switch (sequence_buf[1]) {
            '5' => return .{ .other = .page_up },
            '6' => return .{ .other = .page_down },
            '3' => return .{ .other = .delete },
            '1', '7' => return .{ .other = .home },
            '4', '8' => return .{ .other = .end },
            else => {},
        };

        return .{ .other = .escape };
    }

    switch (sequence_buf[1]) {
        'A' => return .{ .other = .arrow_up },
        'B' => return .{ .other = .arrow_down },
        'C' => return .{ .other = .arrow_right },
        'D' => return .{ .other = .arrow_left },
        'H' => return .{ .other = .home },
        'F' => return .{ .other = .end },
        else => {},
    }

    return .{ .other = .escape };
}

fn ctrlKey(byte: u8) u8 {
    return byte & ascii.control_code.us;
}
