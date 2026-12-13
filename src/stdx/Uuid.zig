const std = @import("std");

pub const Uuid = struct {
    bytes: [16]u8,

    pub fn v4(io: std.Io) Uuid {
        var bytes: [16]u8 = undefined;
        std.Io.random(io, &bytes);

        bytes[6] = (bytes[6] & 0x0f) | 0x40;
        bytes[8] = (bytes[8] & 0x3f) | 0x80;

        return .{ .bytes = bytes };
    }

    pub fn format(self: Uuid, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const hex = std.fmt.bytesToHex(self.bytes, .lower);

        try writer.print("{s}-{s}-{s}-{s}-{s}", .{
            hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32],
        });
    }
};

test "v4 sets version and variant bits" {
    const id = Uuid.v4(std.testing.io);

    try std.testing.expectEqual(@as(u8, 4), id.bytes[6] >> 4);
    try std.testing.expectEqual(@as(u8, 0b10), id.bytes[8] >> 6);
}

test "format renders lowercase hex with dashes" {
    const id: Uuid = .{ .bytes = .{
        0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x46, 0x77,
        0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff,
    } };

    var buffer: [36]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{f}", .{id});

    try std.testing.expectEqualStrings("00112233-4455-4677-8899-aabbccddeeff", text);
}

test "format has canonical shape" {
    var buffer: [36]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{f}", .{Uuid.v4(std.testing.io)});

    try std.testing.expectEqual(@as(usize, 36), text.len);
    try std.testing.expectEqual(@as(u8, '-'), text[8]);
    try std.testing.expectEqual(@as(u8, '-'), text[13]);
    try std.testing.expectEqual(@as(u8, '-'), text[18]);
    try std.testing.expectEqual(@as(u8, '-'), text[23]);
}
