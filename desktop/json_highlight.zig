//! Minimal JSON token scanner for syntax-highlighting the OpenCode config
//! card. Only classifies quoted strings (keys when followed by `:`) and
//! `true`/`false`/`null`; everything else stays in the base text color.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum { key, string, literal };
pub const Span = struct {
    start: usize,
    end: usize,
    kind: Kind,
};

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

pub fn scan(alloc: Allocator, json: []const u8) ![]Span {
    var spans: std.ArrayList(Span) = .empty;
    errdefer spans.deinit(alloc);
    var i: usize = 0;
    while (i < json.len) {
        if (json[i] == '"') {
            const start = i;
            i += 1;
            while (i < json.len) {
                if (json[i] == '\\' and i + 1 < json.len) {
                    i += 2;
                    continue;
                }
                if (json[i] == '"') {
                    i += 1;
                    break;
                }
                i += 1;
            }
            const end = i;
            var k = end;
            while (k < json.len and std.ascii.isWhitespace(json[k])) k += 1;
            const kind: Kind = if (k < json.len and json[k] == ':') .key else .string;
            try spans.append(alloc, .{ .start = start, .end = end, .kind = kind });
            continue;
        }
        if (std.ascii.isAlphabetic(json[i])) {
            const start = i;
            while (i < json.len and isWordChar(json[i])) i += 1;
            const word = json[start..i];
            if (std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false") or std.mem.eql(u8, word, "null")) {
                try spans.append(alloc, .{ .start = start, .end = i, .kind = .literal });
            }
            continue;
        }
        i += 1;
    }
    return spans.toOwnedSlice(alloc);
}
