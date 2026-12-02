//! Integrity gate for exact combined terminal property data.
const std = @import("std");
const properties = @embedFile("unicode_17.bin");
const properties_digest = [32]u8{ 0x02, 0xfa, 0xc6, 0xa6, 0x22, 0x37, 0x2b, 0x7b, 0xc1, 0x4d, 0xb1, 0x25, 0x35, 0xf5, 0x22, 0xe4, 0x2b, 0x47, 0x83, 0xf2, 0x33, 0xb5, 0x11, 0x66, 0x92, 0x2f, 0xea, 0x88, 0x45, 0x3a, 0xc7, 0x8a };

/// Reject generated terminal width or shared property mapping drift.
pub fn main() error{GeneratedUnicodeDrift}!void {
    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(properties, &actual, .{});
    if (!std.mem.eql(u8, &actual, &properties_digest))
        return error.GeneratedUnicodeDrift;
}
