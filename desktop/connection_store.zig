//! Saved SQL Server connection profiles (non-secret metadata only).
//!
//! Profiles live in `%LOCALAPPDATA%\QueryGate\connections.json` (see
//! `credential_vault.zig` for the path and for the Windows Credential Manager
//! entries holding each profile's password). This module is pure std data and
//! file I/O: it never sees, stores, or logs a password.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const connection = @import("connection_preview.zig");

pub const max_name_len = 100;
pub const max_file_bytes = 1 << 20;
pub const id_len = 32;

pub const Profile = struct {
    id: []u8,
    name: []u8,
    host: []u8,
    port: u16,
    database: []u8,
    username: []u8,

    pub fn deinit(self: *Profile, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.name);
        alloc.free(self.host);
        alloc.free(self.database);
        alloc.free(self.username);
        self.* = undefined;
    }

    pub fn settings(self: *const Profile) !connection.Settings {
        var port_buf: [8]u8 = undefined;
        const port = std.fmt.bufPrint(&port_buf, "{d}", .{self.port}) catch return error.InvalidPort;
        return (connection.Input{
            .host = self.host,
            .port = port,
            .database = self.database,
            .username = self.username,
        }).settings();
    }
};

pub const Draft = struct {
    name: []const u8,
    host: []const u8,
    port: []const u8,
    database: []const u8,
    username: []const u8,
};

pub const DraftError = error{ OutOfMemory, InvalidName, InvalidId } || connection.ValidationError;

/// Trims outer whitespace and validates a non-empty, control-free name
/// (at most `max_name_len` bytes). The caller owns the result.
pub fn normalizeName(alloc: Allocator, raw: []const u8) error{ InvalidName, OutOfMemory }![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > max_name_len) return error.InvalidName;
    for (trimmed) |byte| {
        if (std.ascii.isControl(byte)) return error.InvalidName;
    }
    return try alloc.dupe(u8, trimmed);
}

/// Generated profile ids are 32 lowercase hex characters (128 random bits).
pub fn isValidId(id: []const u8) bool {
    if (id.len != id_len) return false;
    for (id) |ch| {
        if (!((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'))) return false;
    }
    return true;
}

pub fn newId(io: Io, alloc: Allocator) ![]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return try alloc.dupe(u8, &hex);
}

/// Builds an owned profile from user input; `id` must be a valid profile id
/// (use `newId`). Validates the name and connection fields.
pub fn makeProfile(alloc: Allocator, id: []const u8, draft: Draft) DraftError!Profile {
    if (!isValidId(id)) return error.InvalidId;
    const name = try normalizeName(alloc, draft.name);
    errdefer alloc.free(name);
    const settings = (connection.Input{
        .host = draft.host,
        .port = draft.port,
        .database = draft.database,
        .username = draft.username,
    }).settings() catch |err| return err;

    const id_copy = try alloc.dupe(u8, id);
    errdefer alloc.free(id_copy);
    const host = try alloc.dupe(u8, settings.host.text());
    errdefer alloc.free(host);
    const database = try alloc.dupe(u8, settings.database.text());
    errdefer alloc.free(database);
    const username = try alloc.dupe(u8, settings.username.text());
    errdefer alloc.free(username);
    return .{
        .id = id_copy,
        .name = name,
        .host = host,
        .port = settings.port,
        .database = database,
        .username = username,
    };
}

pub const Model = struct {
    alloc: Allocator,
    items: std.ArrayList(Profile) = .empty,
    selected_id: ?[]u8 = null,

    pub fn init(alloc: Allocator) Model {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Model) void {
        for (self.items.items) |*profile| profile.deinit(self.alloc);
        self.items.deinit(self.alloc);
        if (self.selected_id) |id| self.alloc.free(id);
        self.selected_id = null;
        self.* = undefined;
    }

    pub fn count(self: *const Model) usize {
        return self.items.items.len;
    }

    pub fn itemsSlice(self: *const Model) []const Profile {
        return self.items.items;
    }

    pub fn indexOf(self: *const Model, id: []const u8) ?usize {
        for (self.items.items, 0..) |profile, i| {
            if (std.mem.eql(u8, profile.id, id)) return i;
        }
        return null;
    }

    pub fn byId(self: *const Model, id: []const u8) ?*const Profile {
        const idx = self.indexOf(id) orelse return null;
        return &self.items.items[idx];
    }

    pub fn selected(self: *const Model) ?*const Profile {
        const id = self.selected_id orelse return null;
        return self.byId(id);
    }

    /// True when another profile (not `except_id`) already uses `name`,
    /// compared case-insensitively after trimming.
    pub fn nameTaken(self: *const Model, name: []const u8, except_id: ?[]const u8) bool {
        const trimmed = std.mem.trim(u8, name, " \t\r\n");
        for (self.items.items) |profile| {
            if (except_id) |skip| {
                if (std.mem.eql(u8, profile.id, skip)) continue;
            }
            if (std.ascii.eqlIgnoreCase(profile.name, trimmed)) return true;
        }
        return false;
    }

    /// Selects a profile that must already exist in the list.
    pub fn setSelected(self: *Model, id: []const u8) !void {
        if (self.indexOf(id) == null) return error.UnknownConnection;
        const copy = try self.alloc.dupe(u8, id);
        if (self.selected_id) |old| self.alloc.free(old);
        self.selected_id = copy;
    }

    /// Drops a stale selected id and falls back to the first profile.
    pub fn ensureSelection(self: *Model) !void {
        if (self.selected_id) |id| {
            if (self.indexOf(id) != null) return;
            self.alloc.free(id);
            self.selected_id = null;
        }
        if (self.items.items.len > 0) {
            self.selected_id = try self.alloc.dupe(u8, self.items.items[0].id);
        }
    }

    pub fn add(self: *Model, profile: Profile) !void {
        try self.items.append(self.alloc, profile);
    }

    /// Replaces the profile with `id` in place (freeing the old strings).
    pub fn replace(self: *Model, id: []const u8, replacement: Profile) !void {
        const idx = self.indexOf(id) orelse return error.UnknownConnection;
        var old = replacement;
        std.mem.swap(Profile, &self.items.items[idx], &old);
        old.deinit(self.alloc);
    }

    /// Removes and returns the profile (caller deinits it). The selected id is
    /// cleared if it pointed at the removed profile.
    pub fn remove(self: *Model, id: []const u8) ?Profile {
        const idx = self.indexOf(id) orelse return null;
        const removed = self.items.orderedRemove(idx);
        if (self.selected_id) |selected_removed| {
            if (std.mem.eql(u8, selected_removed, id)) {
                self.alloc.free(selected_removed);
                self.selected_id = null;
            }
        }
        return removed;
    }

    pub fn toJson(self: *const Model) ![]u8 {
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        var j = std.json.Stringify{ .writer = &out.writer, .options = .{} };
        try j.beginObject();
        try j.objectField("v");
        try j.write(@as(u32, 1));
        try j.objectField("selected_id");
        if (self.selected_id) |id| {
            try j.write(id);
        } else {
            try j.write(null);
        }
        try j.objectField("connections");
        try j.beginArray();
        for (self.items.items) |profile| {
            try j.beginObject();
            try j.objectField("id");
            try j.write(profile.id);
            try j.objectField("name");
            try j.write(profile.name);
            try j.objectField("host");
            try j.write(profile.host);
            try j.objectField("port");
            try j.write(profile.port);
            try j.objectField("database");
            try j.write(profile.database);
            try j.objectField("username");
            try j.write(profile.username);
            try j.endObject();
        }
        try j.endArray();
        try j.endObject();
        return try self.alloc.dupe(u8, out.written());
    }

    pub fn parseJson(alloc: Allocator, bytes: []const u8) !Model {
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return error.InvalidConnectionsFile;
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |obj| obj,
            else => return error.InvalidConnectionsFile,
        };
        const version = switch (root.get("v") orelse return error.InvalidConnectionsFile) {
            .integer => |i| i,
            else => return error.InvalidConnectionsFile,
        };
        if (version != 1) return error.InvalidConnectionsFile;

        var model = Model.init(alloc);
        errdefer model.deinit();

        if (root.get("selected_id")) |selected_json| {
            switch (selected_json) {
                .string => |s| model.selected_id = try alloc.dupe(u8, s),
                .null => {},
                else => return error.InvalidConnectionsFile,
            }
        }

        const connections = switch (root.get("connections") orelse return error.InvalidConnectionsFile) {
            .array => |arr| arr,
            else => return error.InvalidConnectionsFile,
        };
        for (connections.items) |item| {
            const obj = switch (item) {
                .object => |o| o,
                else => return error.InvalidConnectionsFile,
            };
            const id = jsonString(obj, "id") orelse return error.InvalidConnectionsFile;
            if (!isValidId(id)) return error.InvalidConnectionsFile;
            const name = jsonString(obj, "name") orelse return error.InvalidConnectionsFile;
            const host = jsonString(obj, "host") orelse return error.InvalidConnectionsFile;
            const database = jsonString(obj, "database") orelse return error.InvalidConnectionsFile;
            const username = jsonString(obj, "username") orelse return error.InvalidConnectionsFile;
            const port_value = switch (obj.get("port") orelse return error.InvalidConnectionsFile) {
                .integer => |i| i,
                else => return error.InvalidConnectionsFile,
            };
            if (port_value < 1 or port_value > std.math.maxInt(u16)) return error.InvalidConnectionsFile;
            var port_buf: [8]u8 = undefined;
            const port = std.fmt.bufPrint(&port_buf, "{d}", .{port_value}) catch return error.InvalidConnectionsFile;
            const settings = (connection.Input{
                .host = host,
                .port = port,
                .database = database,
                .username = username,
            }).settings() catch return error.InvalidConnectionsFile;

            var profile = Profile{
                .id = try alloc.dupe(u8, id),
                .name = try alloc.dupe(u8, name),
                .host = try alloc.dupe(u8, settings.host.text()),
                .port = settings.port,
                .database = try alloc.dupe(u8, settings.database.text()),
                .username = try alloc.dupe(u8, settings.username.text()),
            };
            // Validate the persisted name without letting `normalizeName`
            // allocate: it must already be trimmed and well-formed.
            const trimmed_name = std.mem.trim(u8, profile.name, " \t\r\n");
            if (trimmed_name.len == 0 or trimmed_name.len > max_name_len or
                !std.mem.eql(u8, trimmed_name, profile.name))
            {
                profile.deinit(alloc);
                return error.InvalidConnectionsFile;
            }
            for (profile.name) |ch| {
                if (std.ascii.isControl(ch)) {
                    profile.deinit(alloc);
                    return error.InvalidConnectionsFile;
                }
            }
            try model.items.append(alloc, profile);
        }
        try model.ensureSelection();
        return model;
    }

    /// Loads the profile file; a missing file is an empty model.
    pub fn load(alloc: Allocator, io: Io, path: []const u8) !Model {
        const dir_path = std.fs.path.dirname(path) orelse return error.InvalidPath;
        const base = std.fs.path.basename(path);
        var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return Model.init(alloc),
            else => return err,
        };
        defer dir.close(io);
        const bytes = dir.readFileAlloc(io, base, alloc, .limited(max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => return Model.init(alloc),
            else => return err,
        };
        defer alloc.free(bytes);
        return parseJson(alloc, bytes);
    }

    /// Writes the profile file atomically (temp file + rename). Creates the
    /// parent directory if needed. The file never contains a password.
    pub fn save(self: *const Model, io: Io, path: []const u8) !void {
        const dir_path = std.fs.path.dirname(path) orelse return error.InvalidPath;
        const base = std.fs.path.basename(path);
        std.Io.Dir.cwd().createDirPath(io, dir_path) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        var dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{});
        defer dir.close(io);

        const json = try self.toJson();
        defer self.alloc.free(json);

        var suffix: [16]u8 = undefined;
        var random: [8]u8 = undefined;
        io.random(&random);
        _ = std.fmt.bufPrint(&suffix, "{x}", .{&random}) catch unreachable;
        const temp_name = try std.fmt.allocPrint(self.alloc, "{s}.tmp-{s}", .{ base, suffix });
        defer self.alloc.free(temp_name);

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
};

fn jsonString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}
