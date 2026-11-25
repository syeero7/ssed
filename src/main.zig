const std = @import("std");
const posix = std.posix;
const ascii = std.ascii;
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    const stdin = Io.File.stdin();
    defer stdin.close(io);

    const raw_mode = try RawMode.init();
    defer raw_mode.deinit();

    var buffer: [1024]u8 = undefined;
    var stdin_reader = stdin.reader(io, &buffer);
    const reader = &stdin_reader.interface;

    while (reader.takeByte()) |char| {
        if (char == 'q') break;
        if (ascii.isControl(char)) {
            std.debug.print("{d}\r\n", .{char});
            continue;
        }

        std.debug.print("{d} '{c}'\r\n", .{ char, char });
    } else |err| switch (err) {
        error.EndOfStream => return,
        else => return err,
    }
}

const RawMode = struct {
    termios: posix.termios,

    pub fn init() !@This() {
        const termios = try posix.tcgetattr(posix.STDIN_FILENO);
        var raw = termios;

        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;

        raw.iflag.IXON = false;
        raw.iflag.ICRNL = false;
        raw.iflag.BRKINT = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;

        raw.oflag.OPOST = false;

        raw.cflag.CSIZE = .CS8;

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
