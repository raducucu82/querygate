//! Non-secret desktop settings (`%LOCALAPPDATA%\QueryGate\settings.json`).
//!
//! The MCP port is not a credential; it is stored here so the MCP endpoint is
//! stable across launches. The persistent MCP API key lives in Windows
//! Credential Manager (`credential_vault.zig`) and never in this file.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const default_mcp_port: u16 = 8765;
pub const max_file_bytes = 64 * 1024;

pub const Settings = struct {
    mcp_port: u16 = default_mcp_port,
};

/// Parses a decimal TCP port in `1..65535` (outer whitespace allowed).
pub fn parsePort(raw: []const u8) error{InvalidPort}!u16 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 5) return error.InvalidPort;
    for (trimmed) |ch| {
        if (ch < '0' or ch > '9') return error.InvalidPort;
    }
    const value = std.fmt.parseInt(u16, trimmed, 10) catch return error.InvalidPort;
    if (value == 0) return error.InvalidPort;
    return value;
}

pub fn toJson(self: Settings, alloc: Allocator) ![]u8 {
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    var j = std.json.Stringify{ .writer = &out.writer, .options = .{} };
    try j.beginObject();
    try j.objectField("v");
    try j.write(@as(u32, 1));
    try j.objectField("mcp_port");
    try j.write(self.mcp_port);
    try j.endObject();
    return try alloc.dupe(u8, out.written());
}

pub fn parseJson(alloc: Allocator, bytes: []const u8) !Settings {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return error.InvalidSettingsFile;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |obj| obj,
        else => return error.InvalidSettingsFile,
    };
    const version = switch (root.get("v") orelse return error.InvalidSettingsFile) {
        .integer => |i| i,
        else => return error.InvalidSettingsFile,
    };
    if (version != 1) return error.InvalidSettingsFile;
    const port_value = switch (root.get("mcp_port") orelse return error.InvalidSettingsFile) {
        .integer => |i| i,
        else => return error.InvalidSettingsFile,
    };
    if (port_value < 1 or port_value > std.math.maxInt(u16)) return error.InvalidSettingsFile;
    return .{ .mcp_port = @intCast(port_value) };
}

/// Loads the settings file; a missing file yields defaults.
pub fn load(alloc: Allocator, io: Io, path: []const u8) !Settings {
    const dir_path = std.fs.path.dirname(path) orelse return error.InvalidPath;
    const base = std.fs.path.basename(path);
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return Settings{},
        else => return err,
    };
    defer dir.close(io);
    const bytes = dir.readFileAlloc(io, base, alloc, .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => return Settings{},
        else => return err,
    };
    defer alloc.free(bytes);
    return parseJson(alloc, bytes);
}

/// Writes the settings file atomically (temp file + rename), creating the
/// parent directory if needed.
pub fn save(self: Settings, alloc: Allocator, io: Io, path: []const u8) !void {
    const dir_path = std.fs.path.dirname(path) orelse return error.InvalidPath;
    const base = std.fs.path.basename(path);
    std.Io.Dir.cwd().createDirPath(io, dir_path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{});
    defer dir.close(io);

    const json = try toJson(self, alloc);
    defer alloc.free(json);

    var suffix: [16]u8 = undefined;
    var random: [8]u8 = undefined;
    io.random(&random);
    _ = std.fmt.bufPrint(&suffix, "{x}", .{&random}) catch unreachable;
    const temp_name = try std.fmt.allocPrint(alloc, "{s}.tmp-{s}", .{ base, suffix });
    defer alloc.free(temp_name);

    {
        var file = try dir.createFile(io, temp_name, .{ .exclusive = true });
        defer file.close(io);
        try file.writeStreamingAll(io, json);
    }
    dir.rename(temp_name, dir, base, io) catch |err| {
        dir.deleteFile(io, temp_name) catch {};
        return err;
    };
}
