const std = @import("std");
const posix = std.posix;
const ascii = std.ascii;
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    const stdin = Io.File.stdin();
    defer stdin.close(io);

    var buffer: [1024]u8 = undefined;
    var stdin_reader = stdin.reader(io, &buffer);
    const reader = &stdin_reader.interface;

    while (reader.takeByte()) |char| {
        if (char == 'q') break;
        if (ascii.isControl(char)) {
            std.debug.print("{d}\n", .{char});
            continue;
        }

        std.debug.print("{d} '{c}'\n", .{ char, char });
    } else |err| switch (err) {
        error.EndOfStream => return,
        else => return err,
    }
}
