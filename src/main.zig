const std = @import("std");
const mem = std.mem;
const Io = std.Io;

const Editor = @import("Editor.zig");
const term = @import("terminal.zig");

const max_input_file_size = 1024 * 1024;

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

    // FIXME: without a file row slices are undefined.
    // TODO: use a better data structure to store text. (gap buffer, rope)
    const editor_rows, const render_rows = try fileToEditorRows(io, gpa, file.?, window_size);
    var editor = Editor.init(reader, writer, editor_rows, render_rows, filename);
    defer editor.deinit(gpa);

    try editor.status_msg.set(io, "help: Ctrl-Q to quit", .{});
    try editor.render(io, window_size);

    var quit = false;
    while (!quit) {
        const key = readKey(reader) catch |err| switch (err) {
            error.EndOfStream => continue,
            else => return err,
        };

        editor.handleKeyPress(key, &quit, window_size);
        try editor.render(io, window_size);
    }
}

fn readKey(reader: *Io.Reader) !Editor.Key {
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

const editor_tab_size = 8;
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

fn fileToEditorRows(
    io: Io,
    gpa: mem.Allocator,
    file: Io.File,
    window_size: term.WindowSize,
) !struct { [][]const u8, [][]const u8 } {
    var buffer: [1024]u8 = undefined;
    var file_reader = file.reader(io, &buffer);
    const reader = &file_reader.interface;

    var row_list: std.ArrayList([]const u8) = .empty;
    errdefer row_list.deinit(gpa);

    var render_list: std.ArrayList([]const u8) = .empty;
    errdefer render_list.deinit(gpa);

    const max_columns = window_size.col * 2;

    while (true) {
        const line = reader.takeDelimiterExclusive('\n') catch |err| switch (err) {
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

        reader.toss(1);
        const line_copy = try gpa.dupe(u8, mem.trimEnd(u8, line, "\r"));
        errdefer gpa.free(line_copy);
        try row_list.append(gpa, line_copy);

        const render_line = try getRenderLine(gpa, line_copy);
        errdefer gpa.free(render_line);
        try render_list.append(gpa, render_line);
    }

    const editor_rows = try row_list.toOwnedSlice(gpa);
    errdefer gpa.free(editor_rows);
    const render_rows = try render_list.toOwnedSlice(gpa);
    return .{ editor_rows, render_rows };
}
