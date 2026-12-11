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

    const filename = try getFilepath(gpa, init.minimal.args);
    defer if (filename) |name| gpa.free(name);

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

    var gap_buffer: GapBuffer = if (filename) |path| blk: {
        const file = Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false }) catch |err| switch (err) {
            error.FileNotFound => break :blk try .init(gpa, 1024),
            else => return err,
        };
        defer file.close(io);

        break :blk try .fromFile(io, gpa, file, try file.length(io));
    } else try .init(gpa, 1024);
    defer gap_buffer.deinit(gpa);

    var editor = try Editor.init(gpa, reader, writer, &gap_buffer, filename);
    defer editor.deinit(io, gpa);

    try editor.status_msg.set(io, "help: Ctrl+S to save | Ctrl+Q to quit", .{});
    try editor.render(io, gpa, window_size);

    var quit = false;
    while (!quit) {
        const key = kbd.readKey(reader) catch |err| switch (err) {
            error.EndOfStream => continue,
            else => return err,
        };

        try editor.handleKeyPress(io, gpa, key, &quit, window_size);
        try editor.render(io, gpa, window_size);
    }
}

fn getFilepath(allocator: mem.Allocator, args: std.process.Args) !?[]const u8 {
    var iterator = args.iterate();
    defer iterator.deinit();

    const path = if (iterator.skip()) iterator.next() else null;
    if (path == null) return null;
    return try allocator.dupe(u8, path.?);
}
