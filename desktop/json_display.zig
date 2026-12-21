//! Display preparation for the OpenCode config card. NanoUI's wrapped text
//! drops ordinary leading spaces after a newline, so display indentation uses
//! non-breaking spaces (same cell width in the mono font, not trimmed, and not
//! a wrap point). The clipboard JSON keeps ordinary spaces.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const nbsp = "\u{00a0}";

/// Returns `json` with each line's leading spaces replaced by non-breaking
/// spaces. The rest of every line (including the space after `:`) is unchanged
/// so long lines still wrap at ordinary spaces.
pub fn indentNonBreaking(alloc: Allocator, json: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var it = std.mem.splitScalar(u8, json, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.append(alloc, '\n');
        first = false;
        var i: usize = 0;
        while (i < line.len and line[i] == ' ') : (i += 1) {
            try out.appendSlice(alloc, nbsp);
        }
        try out.appendSlice(alloc, line[i..]);
    }
    return out.toOwnedSlice(alloc);
}
