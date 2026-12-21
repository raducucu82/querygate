const std = @import("std");
const settings = @import("settings_store.zig");

test "defaults and parsePort validation" {
    try std.testing.expectEqual(@as(u16, 8765), (settings.Settings{}).mcp_port);
    try std.testing.expectEqual(@as(u16, 8765), try settings.parsePort(" 8765 "));
    try std.testing.expectEqual(@as(u16, 1), try settings.parsePort("1"));
    try std.testing.expectEqual(@as(u16, 65535), try settings.parsePort("65535"));
    for ([_][]const u8{ "", "  ", "0", "65536", "abc", "80a", "-1", "+80", "123456" }) |bad| {
        try std.testing.expectError(error.InvalidPort, settings.parsePort(bad));
    }
}

test "JSON round-trips the MCP port and rejects malformed files" {
    const alloc = std.testing.allocator;
    const json = try settings.toJson(settings.Settings{ .mcp_port = 9123 }, alloc);
    defer alloc.free(json);
    try std.testing.expectEqualStrings("{\"v\":1,\"mcp_port\":9123}", json);
    const parsed = try settings.parseJson(alloc, json);
    try std.testing.expectEqual(@as(u16, 9123), parsed.mcp_port);

    for ([_][]const u8{
        "not json",
        "[]",
        "{\"v\":2,\"mcp_port\":8765}",
        "{\"v\":1}",
        "{\"mcp_port\":8765}",
        "{\"v\":1,\"mcp_port\":0}",
        "{\"v\":1,\"mcp_port\":65536}",
        "{\"v\":1,\"mcp_port\":\"8765\"}",
    }) |bad| {
        try std.testing.expectError(error.InvalidSettingsFile, settings.parseJson(alloc, bad));
    }
}

test "load and save round-trip through an atomic file in a new directory" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const path = try std.fs.path.join(alloc, &.{ buf[0..n], "nested", "settings.json" });
    defer alloc.free(path);

    const missing = try settings.load(alloc, io, path);
    try std.testing.expectEqual(@as(u16, 8765), missing.mcp_port);

    try settings.save(settings.Settings{ .mcp_port = 9001 }, alloc, io, path);
    const loaded = try settings.load(alloc, io, path);
    try std.testing.expectEqual(@as(u16, 9001), loaded.mcp_port);

    try settings.save(settings.Settings{ .mcp_port = 9002 }, alloc, io, path);
    const reloaded = try settings.load(alloc, io, path);
    try std.testing.expectEqual(@as(u16, 9002), reloaded.mcp_port);
}
