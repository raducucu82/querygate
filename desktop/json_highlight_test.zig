const std = @import("std");
const highlight = @import("json_highlight.zig");

test "scan classifies keys, string values and literals in order" {
    const alloc = std.testing.allocator;
    const json =
        "{\n" ++
        "  \"$schema\": \"https://opencode.ai/config.json\",\n" ++
        "  \"oauth\": false,\n" ++
        "  \"note\": \"say \\\"hi\\\"\",\n" ++
        "  \"none\": null\n" ++
        "}";
    const spans = try highlight.scan(alloc, json);
    defer alloc.free(spans);
    const expected = [_]struct { text: []const u8, kind: highlight.Kind }{
        .{ .text = "\"$schema\"", .kind = .key },
        .{ .text = "\"https://opencode.ai/config.json\"", .kind = .string },
        .{ .text = "\"oauth\"", .kind = .key },
        .{ .text = "false", .kind = .literal },
        .{ .text = "\"note\"", .kind = .key },
        .{ .text = "\"say \\\"hi\\\"\"", .kind = .string },
        .{ .text = "\"none\"", .kind = .key },
        .{ .text = "null", .kind = .literal },
    };
    try std.testing.expectEqual(expected.len, spans.len);
    for (expected, spans) |want, got| {
        try std.testing.expectEqual(want.kind, got.kind);
        try std.testing.expectEqualStrings(want.text, json[got.start..got.end]);
    }
}

test "scan leaves non-string words and punctuation unspanned" {
    const alloc = std.testing.allocator;
    const json = "{\"port\": 8765, \"truthy\": trueish}";
    const spans = try highlight.scan(alloc, json);
    defer alloc.free(spans);
    try std.testing.expectEqual(@as(usize, 2), spans.len);
    try std.testing.expectEqual(highlight.Kind.key, spans[0].kind);
    try std.testing.expectEqualStrings("\"port\"", json[spans[0].start..spans[0].end]);
    try std.testing.expectEqual(highlight.Kind.key, spans[1].kind);
    try std.testing.expectEqualStrings("\"truthy\"", json[spans[1].start..spans[1].end]);
}
