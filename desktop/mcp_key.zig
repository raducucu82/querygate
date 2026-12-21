//! Persistent MCP API key generation and validation.
//!
//! 32 random bytes from the OS CSPRNG, encoded as 43 URL-safe base64
//! characters (`secrets.token_urlsafe(32)` in the Python backend). The key is
//! stored only in Windows Credential Manager and handed to the backend inside
//! `mcp.start` params over the private IPC pipe.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const raw_len = 32;
pub const encoded_len = 43;
pub const min_backend_len = 32;
pub const max_backend_len = 128;

pub fn isValid(key: []const u8) bool {
    if (key.len != encoded_len) return false;
    for (key) |ch| {
        if (!((ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '-' or ch == '_')) {
            return false;
        }
    }
    return true;
}

pub fn encode(alloc: Allocator, raw: []const u8) ![]u8 {
    if (raw.len != raw_len) return error.InvalidKeyLength;
    const size = std.base64.url_safe_no_pad.Encoder.calcSize(raw.len);
    const out = try alloc.alloc(u8, size);
    errdefer alloc.free(out);
    const written = std.base64.url_safe_no_pad.Encoder.encode(out, raw);
    if (written.len != size) return error.InvalidKeyLength;
    return out;
}

/// Generates a fresh 43-character URL-safe MCP API key (caller frees).
pub fn generate(io: Io, alloc: Allocator) ![]u8 {
    var raw: [raw_len]u8 = undefined;
    io.random(&raw);
    return encode(alloc, &raw);
}
