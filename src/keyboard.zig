const std = @import("std");
const control_code = std.ascii.control_code;

pub const Key = union(enum) {
    page_down,
    page_up,
    home,
    end,
    enter,
    delete,
    backspace,
    escape,
    arrow_up,
    arrow_down,
    arrow_left,
    arrow_right,
    other: u8,
};

pub fn isCtrl(key: u8, byte: u8) bool {
    return byte == (key & control_code.us);
}

pub fn readKey(reader: *std.Io.Reader) !Key {
    const @"1st_byte" = try reader.takeByte();
    switch (@"1st_byte") {
        control_code.cr => return .enter,
        control_code.del, control_code.bs => return .backspace,
        control_code.esc => {},
        else => return .{ .other = @"1st_byte" },
    }

    const @"2nd_byte" = try reader.takeByte();
    const @"3rd_byte" = try reader.takeByte();

    switch (@"2nd_byte") {
        '?' => return .backspace,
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
