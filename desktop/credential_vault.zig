//! Windows-only platform storage for QueryGate:
//! - the non-secret data paths (`%LOCALAPPDATA%\QueryGate\connections.json`,
//!   `settings.json`)
//! - per-profile passwords in Windows Credential Manager
//!   (`QueryGate/connection/<id>`)
//! - the persistent MCP API key (`QueryGate/mcp/api-key`)
//!
//! Only the desktop process touches the vault; the password is handed to the
//! backend solely inside framed-JSON `connection.test`/`connection.set` params
//! and the MCP API key solely inside `mcp.start` params.

const std = @import("std");
const Allocator = std.mem.Allocator;

const BOOL = i32;
const DWORD = u32;
const HRESULT = i32;
const ERROR_NOT_FOUND: DWORD = 1168;

const CRED_TYPE_GENERIC: DWORD = 1;
const CRED_PERSIST_LOCAL_MACHINE: DWORD = 2;
/// Windows' `CRED_MAX_CREDENTIAL_BLOB_SIZE` (5 * 512).
pub const max_password_bytes = 2560;

const CSIDL_LOCAL_APPDATA: u32 = 0x001c;
const CSIDL_FLAG_CREATE: u32 = 0x8000;
const SHGFP_TYPE_CURRENT: u32 = 0;

const FILETIME = extern struct {
    low: u32,
    high: u32,
};

const CREDENTIALW = extern struct {
    flags: u32,
    type: u32,
    target_name: [*:0]const u16,
    comment: ?[*:0]const u16,
    last_written: FILETIME,
    credential_blob_size: u32,
    credential_blob: ?[*]u8,
    persist: u32,
    attribute_count: u32,
    attributes: ?*anyopaque,
    target_alias: ?[*:0]const u16,
    user_name: ?[*:0]const u16,
};

extern "advapi32" fn CredWriteW(credential: *const CREDENTIALW, flags: u32) callconv(.winapi) BOOL;
extern "advapi32" fn CredReadW(target_name: [*:0]const u16, cred_type: u32, flags: u32, credential: *?*CREDENTIALW) callconv(.winapi) BOOL;
extern "advapi32" fn CredDeleteW(target_name: [*:0]const u16, cred_type: u32, flags: u32) callconv(.winapi) BOOL;
extern "advapi32" fn CredFree(buffer: *anyopaque) callconv(.winapi) void;
extern "shell32" fn SHGetFolderPathW(hwnd: ?*anyopaque, csidl: u32, token: ?*anyopaque, flags: u32, path: [*]u16) callconv(.winapi) HRESULT;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;

fn lastError() DWORD {
    return GetLastError();
}

fn utf16Z(alloc: Allocator, value: []const u8) ![:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(alloc, value);
}

fn queryGateDataPath(alloc: Allocator, filename: []const u8) ![]u8 {
    var buf: [260]u16 = undefined;
    const hr = SHGetFolderPathW(null, CSIDL_LOCAL_APPDATA | CSIDL_FLAG_CREATE, null, SHGFP_TYPE_CURRENT, &buf);
    if (hr < 0) return error.KnownFolderUnavailable;
    const end = std.mem.indexOfSentinel(u16, 0, @ptrCast(&buf));
    const local = try std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..end]);
    defer alloc.free(local);
    return std.fs.path.join(alloc, &.{ local, "QueryGate", filename });
}

/// `%LOCALAPPDATA%\QueryGate\connections.json` (caller frees).
pub fn connectionStorePath(alloc: Allocator) ![]u8 {
    return queryGateDataPath(alloc, "connections.json");
}

/// `%LOCALAPPDATA%\QueryGate\settings.json` (caller frees).
pub fn settingsStorePath(alloc: Allocator) ![]u8 {
    return queryGateDataPath(alloc, "settings.json");
}

/// Credential Manager target name (`QueryGate/connection/<id>`), caller frees.
pub fn vaultTarget(alloc: Allocator, id: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "QueryGate/connection/{s}", .{id});
}

/// Credential Manager target for the persistent MCP API key.
pub const mcp_api_key_target = "QueryGate/mcp/api-key";
const mcp_api_key_username = "querygate";

/// Stores/replaces a generic credential at `target_utf8` in the current
/// user's Windows Credential Manager.
pub fn writeTarget(alloc: Allocator, target_utf8: []const u8, username: []const u8, secret: []const u8) !void {
    if (secret.len == 0 or secret.len > max_password_bytes) return error.InvalidPasswordLength;
    const target = try utf16Z(alloc, target_utf8);
    defer alloc.free(target);
    const user = try utf16Z(alloc, username);
    defer alloc.free(user);

    const cred = CREDENTIALW{
        .flags = 0,
        .type = CRED_TYPE_GENERIC,
        .target_name = target.ptr,
        .comment = null,
        .last_written = .{ .low = 0, .high = 0 },
        .credential_blob_size = @intCast(secret.len),
        .credential_blob = @constCast(secret.ptr),
        .persist = CRED_PERSIST_LOCAL_MACHINE,
        .attribute_count = 0,
        .attributes = null,
        .target_alias = null,
        .user_name = user.ptr,
    };
    if (CredWriteW(&cred, 0) == 0) return error.VaultFailed;
}

/// Reads the generic credential at `target_utf8`. Returns null when no entry
/// exists; other failures return `error.VaultFailed`.
pub fn readTarget(alloc: Allocator, target_utf8: []const u8) !?[]u8 {
    const target = try utf16Z(alloc, target_utf8);
    defer alloc.free(target);

    var raw: ?*CREDENTIALW = null;
    if (CredReadW(target.ptr, CRED_TYPE_GENERIC, 0, &raw) == 0) {
        if (lastError() == ERROR_NOT_FOUND) return null;
        return error.VaultFailed;
    }
    const cred = raw orelse {
        if (raw) |ptr| CredFree(@ptrCast(ptr));
        return error.VaultFailed;
    };
    defer CredFree(@ptrCast(cred));

    const size: usize = @intCast(cred.credential_blob_size);
    if (size == 0) return try alloc.alloc(u8, 0);
    if (size > max_password_bytes) return error.VaultFailed;
    const blob = cred.credential_blob orelse return error.VaultFailed;
    return try alloc.dupe(u8, blob[0..size]);
}

/// Deletes the generic credential at `target_utf8`. A missing entry is ignored.
pub fn deleteTarget(alloc: Allocator, target_utf8: []const u8) !void {
    const target = try utf16Z(alloc, target_utf8);
    defer alloc.free(target);
    if (CredDeleteW(target.ptr, CRED_TYPE_GENERIC, 0) == 0) {
        if (lastError() == ERROR_NOT_FOUND) return;
        return error.VaultFailed;
    }
}

/// Stores/replaces the password for profile `id` in the current user's
/// Windows Credential Manager.
pub fn write(alloc: Allocator, id: []const u8, username: []const u8, password: []const u8) !void {
    const target_utf8 = try vaultTarget(alloc, id);
    defer alloc.free(target_utf8);
    return writeTarget(alloc, target_utf8, username, password);
}

/// Reads the stored password for profile `id`. Returns null when no vault
/// entry exists; other failures return `error.VaultFailed`.
pub fn read(alloc: Allocator, id: []const u8) !?[]u8 {
    const target_utf8 = try vaultTarget(alloc, id);
    defer alloc.free(target_utf8);
    return readTarget(alloc, target_utf8);
}

/// Deletes the password entry for profile `id`. A missing entry is ignored.
pub fn delete(alloc: Allocator, id: []const u8) !void {
    const target_utf8 = try vaultTarget(alloc, id);
    defer alloc.free(target_utf8);
    return deleteTarget(alloc, target_utf8);
}

/// Stores/replaces the persistent MCP API key in Windows Credential Manager.
pub fn writeApiKey(alloc: Allocator, key: []const u8) !void {
    return writeTarget(alloc, mcp_api_key_target, mcp_api_key_username, key);
}

/// Reads the persistent MCP API key, or null when none has been stored yet.
pub fn readApiKey(alloc: Allocator) !?[]u8 {
    return readTarget(alloc, mcp_api_key_target);
}

/// Deletes the persistent MCP API key. A missing entry is ignored.
pub fn deleteApiKey(alloc: Allocator) !void {
    return deleteTarget(alloc, mcp_api_key_target);
}
