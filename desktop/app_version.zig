//! Single source of truth for the app version (`desktop/VERSION`).
//! The same file is read by `packaging/scripts/build-windows.ps1` for the
//! release archive name.

const std = @import("std");

pub const value = std.mem.trim(u8, @embedFile("VERSION"), " \t\r\n");

test "embedded version is numeric major.minor.patch" {
    var parts = std.mem.splitScalar(u8, value, '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        try std.testing.expect(part.len > 0);
        for (part) |char| try std.testing.expect(std.ascii.isDigit(char));
    }
    try std.testing.expectEqual(@as(usize, 3), count);
}

test "Zig package manifest version matches VERSION" {
    try std.testing.expect(std.mem.indexOf(u8, @embedFile("build.zig.zon"), ".version = \"" ++ value ++ "\"") != null);
}
