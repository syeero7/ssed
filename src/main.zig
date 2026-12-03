const std = @import("std");
const mem = std.mem;
const posix = std.posix;
const ascii = std.ascii;
const Io = std.Io;

const term = @import("terminal.zig");

const ctrl_seq_prefix = "\x1b[";
const editor_version = "0.0.1"; // TODO: get version from build.zig.zon
const editor_tab_size = 8;
const max_input_file_size = 1024 * 1024;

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

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var filename: []const u8 = undefined;
    var file_length: u64 = 0;

    const file: ?Io.File = blk: {
        var iterator = init.minimal.args.iterate();
        defer iterator.deinit();

        if (!iterator.skip()) break :blk null;
        const path = iterator.next() orelse break :blk null;

        file_length = (try Io.Dir.cwd().statFile(io, path, .{})).size;
        if (file_length > max_input_file_size) {
            std.log.err("file is too large. max file size is 1MB", .{});
            return;
        }

        filename = try gpa.dupe(u8, path);
        errdefer gpa.free(filename);

        break :blk try Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
    };

    defer if (file) |f| {
        f.close(io);
        gpa.free(filename);
    };

    // TODO:
    if (file == null) return error.FileRequired;

    const stdin = Io.File.stdin();
    defer stdin.close(io);

    const stdout = Io.File.stdout();
    defer stdout.close(io);

    const raw_mode = try term.RawMode.init();
    defer raw_mode.deinit();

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

    // FIXME: without a file row slices are undefined.
    // TODO: use a better data structure to store text. (gap buffer, rope)
    var editor_rows: [][]const u8 = undefined;
    var render_rows: [][]const u8 = undefined;
    defer if (file != null) {
        for (editor_rows, render_rows) |s1, s2| {
            gpa.free(s1);
            gpa.free(s2);
        }

        gpa.free(editor_rows);
        gpa.free(render_rows);
    };
    if (file) |f| {
        // HACK
        var file_buffer: [1024]u8 = undefined;
        var file_reader = f.reader(io, &file_buffer);
        const f_reader = &file_reader.interface;

        var row_list: std.ArrayList([]const u8) = .empty;
        errdefer row_list.deinit(gpa);

        var render_list: std.ArrayList([]const u8) = .empty;
        errdefer render_list.deinit(gpa);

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

                    const render_line = try getRenderLine(gpa, truncated_line);
                    errdefer gpa.free(render_line);
                    try render_list.append(gpa, render_line);
                    continue;
                },
                error.EndOfStream => break,
                else => return err,
            };

            f_reader.toss(1);
            const line_copy = try gpa.dupe(u8, mem.trimEnd(u8, line, "\r"));
            errdefer gpa.free(line_copy);
            try row_list.append(gpa, line_copy);

            const render_line = try getRenderLine(gpa, line_copy);
            errdefer gpa.free(render_line);
            try render_list.append(gpa, render_line);
        }

        editor_rows = try row_list.toOwnedSlice(gpa);
        render_rows = try render_list.toOwnedSlice(gpa);
    }

    const has_rows_to_draw = file != null and render_rows.len > 0;
    var status_msg = StatusMsg.init();
    try status_msg.set(io, "help: Ctrl-Q to quit", .{});

    while (true) {
        cursor.render_x = if (cursor.currentRow(editor_rows)) |row| getCursorRenderX(row, cursor.x) else cursor.x;
        cursor.scroll(window_size);
        try cursor.hide();
        try cursor.reset();

        for (0..window_size.row) |i| {
            const current_row_index = i + cursor.offset_y;
            if (!has_rows_to_draw and i == window_size.row / 2) {
                const welcome_msg_fmt = "SSED -- version {s}\r\n";
                const padding = (window_size.col - std.fmt.count(welcome_msg_fmt, .{editor_version})) / 2;
                try cursor.clearLine();
                try writer.splatByteAll(' ', padding);
                try writer.print(welcome_msg_fmt, .{editor_version});
                continue;
            }

            try cursor.clearLine();
            if (has_rows_to_draw and current_row_index < render_rows.len) {
                const current_row = render_rows[current_row_index];
                if (current_row.len > cursor.offset_x) {
                    const length = cursor.offset_x + window_size.col;
                    const row_end = if (current_row.len > length) length else current_row.len;
                    try writer.writeAll(current_row[cursor.offset_x..row_end]);
                }
            } else {
                try writer.writeByte('~');
            }

            try writer.writeAll("\r\n");
        }

        try writer.writeAll(ctrl_seq_prefix ++ "7m"); // switch to inverted colors
        var status_left_buffer: [64]u8 = undefined;
        const status_line_left = try mem.print(&status_left_buffer, " {s:<[1]} - {[2]} lines", .{
            if (file == null) "[No Name]" else if (filename.len > 30) filename[0..30] else filename,
            30,
            editor_rows.len,
        });

        var status_right_buffer: [24]u8 = undefined;
        const status_line_right = try mem.print(&status_right_buffer, "{d}/{d} ", .{ cursor.y + 1, editor_rows.len });

        try cursor.clearLine();
        try writer.writeAll(status_line_left);
        const status_text_length = status_line_left.len + status_line_right.len;
        if (window_size.col > status_text_length) try writer.splatByteAll(' ', window_size.col - status_text_length);
        try writer.writeAll(status_line_right);
        try writer.writeAll(ctrl_seq_prefix ++ "m"); // switch back to normal
        try writer.writeAll("\r\n");

        try cursor.clearLine();
        if (status_msg.get(io)) |msg| try writer.writeAll(msg);

        try cursor.render();
        try cursor.show();
        try writer.flush();

        const key = readKey(reader) catch |err| switch (err) {
            error.EndOfStream => continue,
            else => return err,
        };

        switch (key) {
            .arrow_left => cursor.move(.left, editor_rows),
            .arrow_down => cursor.move(.down, editor_rows),
            .arrow_up => cursor.move(.up, editor_rows),
            .arrow_right => cursor.move(.right, editor_rows),
            .page_up, .page_down => {
                const direction: term.Cursor.Direction = blk: {
                    if (key == .page_up) {
                        cursor.y = cursor.offset_y;
                        break :blk .up;
                    }

                    const row_end = cursor.offset_y + (window_size.row - 1);
                    cursor.y = if (row_end > editor_rows.len) @intCast(editor_rows.len) else row_end;
                    break :blk .down;
                };

                for (0..window_size.row) |_| cursor.move(direction, editor_rows);
            },
            .home => cursor.x = 0,
            .end => cursor.x = if (cursor.currentRow(editor_rows)) |row| @intCast(row.len) else 0,
            .other => |byte| {
                if (byte == ctrlKey('q')) break;
                switch (byte) {
                    'a', 'h' => cursor.move(.left, editor_rows),
                    's', 'j' => cursor.move(.down, editor_rows),
                    'w', 'k' => cursor.move(.up, editor_rows),
                    'd', 'l' => cursor.move(.right, editor_rows),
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

fn getRenderLine(allocator: mem.Allocator, line: []const u8) ![]u8 {
    var render_line: std.ArrayList(u8) = try .initCapacity(allocator, line.len);
    errdefer render_line.deinit(allocator);

    for (line) |byte| {
        if (byte != '\t') {
            try render_line.append(allocator, byte);
            continue;
        }

        try render_line.append(allocator, ' ');
        while (render_line.items.len % editor_tab_size != 0) try render_line.append(allocator, ' ');
    }

    return render_line.toOwnedSlice(allocator);
}

fn getCursorRenderX(line: []const u8, x: u16) u16 {
    var render_x: u16 = 0;
    for (0..@intCast(x)) |i| {
        if (line[i] != '\t') {
            render_x += 1;
            continue;
        }

        render_x += editor_tab_size - (render_x % editor_tab_size);
    }

    return render_x;
}
