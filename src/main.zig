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

    while (true) {
        const byte = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => continue,
            else => return err,
        };

        if (ascii.isControl(byte)) {
            std.debug.print("control: {d}\r\n", .{byte});
        } else {
            std.debug.print("{d} '{c}'\r\n", .{ byte, byte });
        }

        if (byte == ctrlKey('q')) break;
    }
}

fn ctrlKey(byte: u8) u8 {
    return byte & ascii.control_code.us;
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
