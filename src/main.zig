const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    _ = init;
    std.debug.print("hello\n", .{});
}
