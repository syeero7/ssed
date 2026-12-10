const std = @import("std");
const mem = std.mem;
const Io = std.Io;

const GapBuffer = @import("GapBuffer.zig");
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

        break :blk try Io.Dir.cwd().openFile(io, path, .{
            .allow_directory = false,
            .mode = .read_write,
        });
    };

    defer if (file) |f| {
        f.close(io);
        gpa.free(filename.?);
    };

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

    var gap_buffer: GapBuffer = if (file) |f| try .fromFile(io, gpa, f, file_length) else try .init(gpa, 1024);
    defer gap_buffer.deinit(gpa);

    var editor = try Editor.init(gpa, reader, writer, &gap_buffer, filename);
    defer editor.deinit(gpa);

    try editor.status_msg.set(io, "help: Ctrl+S to save | Ctrl+Q to quit", .{});
    try editor.render(io, gpa, window_size);

    var quit = false;
    while (!quit) {
        const key = kbd.readKey(reader) catch |err| switch (err) {
            error.EndOfStream => continue,
            else => return err,
        };

        try editor.handleKeyPress(io, gpa, key, &quit, window_size, file);
        try editor.render(io, gpa, window_size);
    }
}
