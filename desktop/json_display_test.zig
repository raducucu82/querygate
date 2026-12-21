const std = @import("std");
const display = @import("json_display.zig");

test "indentNonBreaking replaces only leading spaces and keeps newlines" {
    const alloc = std.testing.allocator;
    const json = "{\n  \"a\": \"b c\",\n    \"d\": [\n\n  1\n}\n";
    const shown = try display.indentNonBreaking(alloc, json);
    defer alloc.free(shown);
    const nbsp = display.nbsp;
    const expected =
        "{\n" ++
        nbsp ++ nbsp ++ "\"a\": \"b c\",\n" ++
        nbsp ++ nbsp ++ nbsp ++ nbsp ++ "\"d\": [\n" ++
        "\n" ++
        nbsp ++ nbsp ++ "1\n" ++
        "}\n";
    try std.testing.expectEqualStrings(expected, shown);
}

test "indentNonBreaking leaves JSON without indentation unchanged" {
    const alloc = std.testing.allocator;
    const json = "{\"a\":1}";
    const shown = try display.indentNonBreaking(alloc, json);
    defer alloc.free(shown);
    try std.testing.expectEqualStrings(json, shown);
}
