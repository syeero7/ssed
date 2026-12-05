const std = @import("std");
const mem = std.mem;
const Io = std.Io;

const Editor = @import("Editor.zig");
const term = @import("terminal.zig");
const kbd = @import("keyboard.zig");

const max_input_file_size = 1024 * 1024;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var filename: ?[]const u8 = null;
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
        errdefer gpa.free(filename.?);

        break :blk try Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
    };

    defer if (file) |f| {
        f.close(io);
        gpa.free(filename.?);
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
    const editor_rows = try fileToEditorRows(io, gpa, file.?, window_size);
    var editor = Editor.init(reader, writer, editor_rows, filename);
    defer editor.deinit(gpa);

    try editor.status_msg.set(io, "help: Ctrl-Q to quit", .{});
    try editor.render(io, gpa, window_size);

    var quit = false;
    while (!quit) {
        const key = kbd.readKey(reader) catch |err| switch (err) {
            error.EndOfStream => continue,
            else => return err,
        };

        editor.handleKeyPress(key, &quit, window_size);
        try editor.render(io, gpa, window_size);
    }
}

fn fileToEditorRows(
    io: Io,
    gpa: mem.Allocator,
    file: Io.File,
    window_size: term.WindowSize,
) ![][]const u8 {
    var buffer: [1024]u8 = undefined;
    var file_reader = file.reader(io, &buffer);
    const reader = &file_reader.interface;

    var row_list: std.ArrayList([]const u8) = .empty;
    errdefer row_list.deinit(gpa);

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
                continue;
            },
            error.EndOfStream => break,
            else => return err,
        };

        reader.toss(1);
        const line_copy = try gpa.dupe(u8, mem.trimEnd(u8, line, "\r"));
        errdefer gpa.free(line_copy);
        try row_list.append(gpa, line_copy);
    }

    return row_list.toOwnedSlice(gpa);
}
