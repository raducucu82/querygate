const std = @import("std");
const mcp_key = @import("mcp_key.zig");

test "generate produces distinct 43-character URL-safe keys" {
    const alloc = std.testing.allocator;
    const a = try mcp_key.generate(std.testing.io, alloc);
    defer alloc.free(a);
    const b = try mcp_key.generate(std.testing.io, alloc);
    defer alloc.free(b);
    try std.testing.expectEqual(@as(usize, 43), a.len);
    try std.testing.expect(mcp_key.isValid(a));
    try std.testing.expect(mcp_key.isValid(b));
    try std.testing.expect(!std.mem.eql(u8, a, b));
}

test "isValid rejects wrong lengths and characters" {
    try std.testing.expect(mcp_key.isValid("0123456789abcdefghijklmnopqrstuvwxyzABCDEFG"));
    try std.testing.expect(!mcp_key.isValid("too-short"));
    try std.testing.expect(!mcp_key.isValid("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGH"));
    try std.testing.expect(!mcp_key.isValid("0123456789abcdefghijklmnopqrstuvwxyzABCDEF="));
    try std.testing.expect(!mcp_key.isValid("0123456789abcdefghijklmnopqrstuvwxyzABCDEF+"));
    try std.testing.expect(!mcp_key.isValid("0123456789abcdefghijklmnopqrstuvwxyzABCDEF\n"));
}

test "encode rejects non-32-byte inputs" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidKeyLength, mcp_key.encode(alloc, "short"));
}
