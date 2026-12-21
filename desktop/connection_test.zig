const std = @import("std");
const connection = @import("connection_preview.zig");

const demo_input: connection.Input = .{
    .host = "example.invalid",
    .port = "1433",
    .database = "preview_db",
    .username = "preview_user",
};

test "connection settings require a host, database, username and numeric TCP port" {
    try std.testing.expectEqual(@as(u16, 1433), (try demo_input.settings()).port);
    var input = demo_input;
    for ([_][]const u8{ "", "0", "65536", "1.5", "+1433" }) |bad_port| {
        input.port = bad_port;
        try std.testing.expectError(error.InvalidPort, input.settings());
    }
    input = demo_input;
    input.host = "https://example.invalid";
    try std.testing.expectError(error.InvalidHost, input.settings());
    input = demo_input;
    input.host = "::1";
    _ = try input.settings();
    input.database = " ";
    try std.testing.expectError(error.InvalidDatabase, input.settings());
    input = demo_input;
    input.username = "";
    try std.testing.expectError(error.InvalidUsername, input.settings());
}
