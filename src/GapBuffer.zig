const std = @import("std");
const testing = std.testing;
const mem = std.mem;
const Io = std.Io;
const Allocator = mem.Allocator;

const GapBuffer = @This();
const min_gap_size = 256;

buffer: []u8,
gap_start: usize = 0,
gap_end: usize,

pub fn init(allocator: Allocator, size: usize) !GapBuffer {
    const capacity: usize = @max(size, min_gap_size);
    return .{
        .buffer = try allocator.alloc(u8, capacity),
        .gap_end = capacity,
    };
}

pub fn fromFile(io: Io, allocator: Allocator, file: Io.File, file_len: usize) !GapBuffer {
    const capacity: usize = file_len + @max(file_len / 4, min_gap_size);
    const buffer = try allocator.alloc(u8, capacity);
    errdefer allocator.free(buffer);

    _ = try file.readPositionalAll(io, buffer, 0);
    return .{ .buffer = buffer, .gap_start = file_len, .gap_end = capacity };
}

pub fn grow(self: *GapBuffer, allocator: Allocator) !void {
    const new_capacity: usize = self.buffer.len + @max(self.buffer.len / 4, min_gap_size);
    var new_buffer = try allocator.alloc(u8, new_capacity);
    @memcpy(new_buffer[0..self.gap_start], self.buffer[0..self.gap_start]);

    const suffix_length = self.buffer.len - self.gap_end;
    const new_gap_end = new_capacity - suffix_length;
    if (suffix_length > 0) @memcpy(new_buffer[new_gap_end..], self.buffer[self.gap_end..]);

    allocator.free(self.buffer);
    self.buffer = new_buffer;
    self.gap_end = new_gap_end;
}

pub fn moveGap(self: *GapBuffer, position: usize) void {
    const cursor_position = @min(position, self.length());

    if (cursor_position < self.gap_start) {
        const diff = self.gap_start - cursor_position;
        const src = self.buffer[cursor_position..self.gap_start];
        const dest = self.buffer[self.gap_end - diff .. self.gap_end];

        @memmove(dest, src);
        self.gap_start = cursor_position;
        self.gap_end -= diff;
        return;
    }

    if (cursor_position > self.gap_start) {
        const diff = cursor_position - self.gap_start;
        const src = self.buffer[self.gap_end .. self.gap_end + diff];
        const dest = self.buffer[self.gap_start .. self.gap_start + diff];

        @memmove(dest, src);
        self.gap_start += diff;
        self.gap_end += diff;
    }
}

pub fn toSlice(self: GapBuffer, buffer: []u8) usize {
    const prefix = self.getPrefix();
    const suffix = self.getSuffix();
    const len = prefix.len + suffix.len;

    @memcpy(buffer[0..prefix.len], prefix);
    @memcpy(buffer[prefix.len..len], suffix);
    return len;
}

pub fn toSliceAlloc(self: GapBuffer, allocator: Allocator) ![]u8 {
    const buffer = try allocator.alloc(u8, self.length());
    _ = self.toSlice(buffer);
    return buffer;
}

pub fn insert(self: *GapBuffer, allocator: Allocator, bytes: []const u8, position: usize) !void {
    if (position != self.gap_start) self.moveGap(position);
    for (bytes) |byte| try self.insertByte(allocator, byte);
}

/// insert byte at gap_start
fn insertByte(self: *GapBuffer, allocator: Allocator, byte: u8) !void {
    if (self.gap_start == self.gap_end) try self.grow(allocator);
    self.buffer[self.gap_start] = byte;
    self.gap_start += 1;
}

pub fn delete(self: *GapBuffer, position: usize, count: usize) ?[]const u8 {
    if (position != self.gap_start) self.moveGap(position);
    if (count > self.gap_start) return null;
    const deleted = self.buffer[self.gap_start - count .. self.gap_start];
    self.gap_start -= count;
    return deleted;
}

pub fn length(self: GapBuffer) usize {
    return self.gap_start + (self.buffer.len - self.gap_end);
}

pub fn getPrefix(self: GapBuffer) []const u8 {
    return self.buffer[0..self.gap_start];
}

pub fn getSuffix(self: GapBuffer) []const u8 {
    return self.buffer[self.gap_end..];
}

pub fn charAt(self: GapBuffer, index: usize) u8 {
    const i = if (index < self.gap_start) index else index + (self.gap_end - self.gap_start);
    return self.buffer[i];
}

pub fn deinit(self: *GapBuffer, allocator: Allocator) void {
    allocator.free(self.buffer);
    self.* = undefined;
}

test GapBuffer {
    const allocator = testing.allocator;
    const text =
        \\That paradise maybe unreachable for me. But I wanna go there
        \\Waiting drains ones vigor
        \\lite of the burning son
        \\gather up all of the crew it's time to sleep
        \\sea wind blows to where who knows the waves will be our enemy
        \\The bluetooth device is connécted unsuccessfully
    ;

    var cursor: usize = 0;
    var gap_buffer = try GapBuffer.init(allocator, min_gap_size);
    defer gap_buffer.deinit(allocator);

    {
        const bytes = text[0..39];
        try gap_buffer.insert(allocator, bytes, cursor);
        cursor += bytes.len;

        var buffer: [64]u8 = undefined;
        const len = gap_buffer.toSlice(&buffer);

        try testing.expectEqual(gap_buffer.charAt(3), 't');
        try testing.expectEqualStrings(bytes, buffer[0..len]);
        try testing.expectEqual(cursor, gap_buffer.gap_start);
    }

    {
        const bytes = text[cursor + 5 .. cursor + 21];
        try gap_buffer.insert(allocator, bytes, cursor);
        cursor += bytes.len;

        var buffer: [64]u8 = undefined;
        _ = gap_buffer.toSlice(&buffer);

        try testing.expectEqualStrings(bytes, buffer[cursor - bytes.len .. cursor]);
        try testing.expectEqual(cursor, gap_buffer.gap_start);
    }

    const previous_insert_length = 21 - 5;

    {
        cursor -= previous_insert_length;
        const bytes = text[39..44];
        try gap_buffer.insert(allocator, bytes, cursor);
        cursor += bytes.len;

        var buffer: [64]u8 = undefined;
        const len = gap_buffer.toSlice(&buffer);

        try testing.expectEqualStrings(text[0..60], buffer[0..len]);
        try testing.expectEqual(cursor, gap_buffer.gap_start);
        try testing.expectEqual(gap_buffer.charAt(44), 'I');
    }

    {
        cursor += previous_insert_length;
        const bytes = "\n404";
        try gap_buffer.insert(allocator, bytes, cursor);
        cursor += bytes.len;

        var buffer: [64]u8 = undefined;
        _ = gap_buffer.toSlice(&buffer);

        try testing.expectEqual(gap_buffer.charAt(44), 'I');
        try testing.expectEqualStrings(text[0..60] ++ bytes, buffer[0..]);
        try testing.expectEqual(cursor, gap_buffer.gap_start);

        const deleted = gap_buffer.delete(cursor, bytes.len);
        cursor -= bytes.len;
        @memset(&buffer, 0);
        const len = gap_buffer.toSlice(&buffer);

        try testing.expectEqualStrings(deleted.?, bytes);
        try testing.expectEqualStrings(text[0..60], buffer[0..len]);
        try testing.expectEqual(cursor, gap_buffer.gap_start);
    }

    {
        const bytes = text[60..];
        try gap_buffer.insert(allocator, bytes, cursor);
        cursor += bytes.len;

        var buffer: [280]u8 = undefined;
        const len = gap_buffer.toSlice(&buffer);

        try testing.expectEqualStrings(text, buffer[0..len]);
        try testing.expectEqual(cursor, gap_buffer.gap_start);
    }
}
