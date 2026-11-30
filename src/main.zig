const std = @import("std");
const mem = std.mem;
const posix = std.posix;
const ascii = std.ascii;
const Io = std.Io;

const term = @import("terminal.zig");

const ctrl_seq_prefix = "\x1b[";
const editor_version = "0.0.1"; // TODO: get version from build.zig.zon

const Key = union(enum) {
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

        const max_columns: usize = @intCast(window_size.col * 2);
        while (true) {
            const line = f_reader.takeDelimiterExclusive('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    const truncated_line = reader.readAllocShort(gpa, max_columns) catch |err2| switch (err2) {
                        error.EndOfStream => break,
                        else => return err2,
                    };
                    errdefer gpa.free(truncated_line);
                    try row_list.append(gpa, truncated_line);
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
        cursor.scroll(window_size);
        try cursor.hide();
        try cursor.reset();

        for (0..window_size.row) |i| {
            const current_row_index = i + cursor.offset_y;
            if (!has_rows_to_draw and i == window_size.row / 2) {
                const welcome_msg_fmt = "SSED -- version {s}\r\n";
                const padding = (window_size.col - ((welcome_msg_fmt.len - 5) + editor_version.len)) / 2;

                for (0..padding - 1) |_| try writer.writeByte(' ');
                try writer.print(welcome_msg_fmt, .{editor_version});
                try cursor.clearLine();
                continue;
            }

            if (has_rows_to_draw and current_row_index < editor_rows.len) {
                const current_row = editor_rows[current_row_index];
                if (current_row.len > cursor.offset_x) {
                    const length = cursor.offset_x + window_size.col;
                    const row_end = if (current_row.len > length) length else current_row.len;
                    try writer.writeAll(current_row[cursor.offset_x..row_end]);
                }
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

        const max_cursor_position: term.Cursor.Position = .{
            .y = @intCast(editor_rows.len),
            .x = window_size.col,
        };

        switch (key) {
            .arrow_left => cursor.move(.left, max_cursor_position),
            .arrow_down => cursor.move(.down, max_cursor_position),
            .arrow_up => cursor.move(.up, max_cursor_position),
            .arrow_right => cursor.move(.right, max_cursor_position),
            .page_up, .page_down => {
                const direction: term.Cursor.Direction = if (key == .page_up) .up else .down;
                for (0..max_cursor_position.y) |_| cursor.move(direction, max_cursor_position);
            },
            .home => cursor.x = 0,
            .end => cursor.x = max_cursor_position.x - 1,
            .other => |byte| {
                if (byte == ctrlKey('q')) break;
                switch (byte) {
                    'a', 'h' => cursor.move(.left, max_cursor_position),
                    's', 'j' => cursor.move(.down, max_cursor_position),
                    'w', 'k' => cursor.move(.up, max_cursor_position),
                    'd', 'l' => cursor.move(.right, max_cursor_position),
                    else => {},
                }
            },
            else => {},
        }
    }
}

fn readKey(reader: *Io.Reader) !Key {
    const @"1st_byte" = try reader.takeByte();
    if (@"1st_byte" != '\x1b') return .{ .other = @"1st_byte" };

    const @"2nd_byte" = try reader.takeByte();
    const @"3rd_byte" = try reader.takeByte();

    switch (@"2nd_byte") {
        'O' => switch (@"3rd_byte") {
            'H' => return .home,
            'F' => return .end,
            else => {},
        },
        '[' => switch (@"3rd_byte") {
            '0'...'9' => {
                const @"4th_byte" = try reader.takeByte();
                if (@"4th_byte" == '~') switch (@"3rd_byte") {
                    '5' => return .page_up,
                    '6' => return .page_down,
                    '3' => return .delete,
                    '1', '7' => return .home,
                    '4', '8' => return .end,
                    else => {},
                };
            },
            'A' => return .arrow_up,
            'B' => return .arrow_down,
            'C' => return .arrow_right,
            'D' => return .arrow_left,
            'H' => return .home,
            'F' => return .end,
            else => {},
        },
        else => {},
    }

    return .escape;
}

fn ctrlKey(byte: u8) u8 {
    return byte & ascii.control_code.us;
}
