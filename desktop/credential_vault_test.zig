const std = @import("std");
const vault = @import("credential_vault.zig");
const store = @import("connection_store.zig");

test "connectionStorePath resolves under the user's local app data" {
    const alloc = std.testing.allocator;
    const path = try vault.connectionStorePath(alloc);
    defer alloc.free(path);
    try std.testing.expect(std.mem.endsWith(u8, path, "\\QueryGate\\connections.json") or
        std.mem.endsWith(u8, path, "/QueryGate/connections.json"));
}

test "settingsStorePath resolves under the user's local app data" {
    const alloc = std.testing.allocator;
    const path = try vault.settingsStorePath(alloc);
    defer alloc.free(path);
    try std.testing.expect(std.mem.endsWith(u8, path, "\\QueryGate\\settings.json") or
        std.mem.endsWith(u8, path, "/QueryGate/settings.json"));
    try std.testing.expectEqualStrings("QueryGate/mcp/api-key", vault.mcp_api_key_target);
}

test "generic target helpers round-trip a throwaway credential" {
    const alloc = std.testing.allocator;
    const id = try store.newId(std.testing.io, alloc);
    defer alloc.free(id);
    const target = try std.fmt.allocPrint(alloc, "QueryGate/test/{s}", .{id});
    defer alloc.free(target);
    try vault.deleteTarget(alloc, target);
    defer vault.deleteTarget(alloc, target) catch {};

    try std.testing.expectEqual(@as(?[]u8, null), try vault.readTarget(alloc, target));
    try vault.writeTarget(alloc, target, "querygate", "throwaway-api-key-material");
    const stored = (try vault.readTarget(alloc, target)).?;
    defer alloc.free(stored);
    try std.testing.expectEqualStrings("throwaway-api-key-material", stored);
    try vault.deleteTarget(alloc, target);
    try std.testing.expectEqual(@as(?[]u8, null), try vault.readTarget(alloc, target));
}

test "credential manager round-trips a synthetic password under a throwaway target" {
    const alloc = std.testing.allocator;
    const id = try store.newId(std.testing.io, alloc);
    defer alloc.free(id);
    // Make sure a stale entry cannot affect the test.
    try vault.delete(alloc, id);
    defer vault.delete(alloc, id) catch {};

    try std.testing.expectEqual(@as(?[]u8, null), try vault.read(alloc, id));

    try vault.write(alloc, id, "qg_test", "synthetic-Passw0rd-Ω");
    const first = (try vault.read(alloc, id)).?;
    defer alloc.free(first);
    try std.testing.expectEqualStrings("synthetic-Passw0rd-Ω", first);

    try vault.write(alloc, id, "qg_test", "replacement-secret");
    const second = (try vault.read(alloc, id)).?;
    defer alloc.free(second);
    try std.testing.expectEqualStrings("replacement-secret", second);

    try vault.delete(alloc, id);
    try std.testing.expectEqual(@as(?[]u8, null), try vault.read(alloc, id));
    // Deleting a missing entry is idempotent.
    try vault.delete(alloc, id);

    try std.testing.expectError(error.InvalidPasswordLength, vault.write(alloc, id, "u", ""));
}

test "vaultTarget uses the per-profile credential target name" {
    const alloc = std.testing.allocator;
    const target = try vault.vaultTarget(alloc, "0123456789abcdef0123456789abcdef");
    defer alloc.free(target);
    try std.testing.expectEqualStrings("QueryGate/connection/0123456789abcdef0123456789abcdef", target);
}
