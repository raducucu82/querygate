//! Copies text to the Windows clipboard for operator-driven config copying.
//!
//! Used only for the MCP API key / OpenCode config (never for database
//! credentials).

const std = @import("std");
const Allocator = std.mem.Allocator;

const CF_UNICODETEXT: u32 = 13;
const GMEM_MOVEABLE: u32 = 0x0002;

extern "user32" fn OpenClipboard(hwnd: ?*anyopaque) callconv(.winapi) i32;
extern "user32" fn EmptyClipboard() callconv(.winapi) i32;
extern "user32" fn SetClipboardData(format: u32, mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "user32" fn CloseClipboard() callconv(.winapi) i32;
extern "kernel32" fn GlobalAlloc(flags: u32, bytes: usize) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalLock(mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalUnlock(mem: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn GlobalFree(mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

pub fn writeText(alloc: Allocator, text: []const u8) !void {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(alloc, text);
    defer alloc.free(wide);
    const bytes = (wide.len + 1) * @sizeOf(u16);

    var attempts: usize = 0;
    while (OpenClipboard(null) == 0) {
        attempts += 1;
        if (attempts >= 20) return error.ClipboardBusy;
        Sleep(10);
    }
    defer _ = CloseClipboard();
    if (EmptyClipboard() == 0) return error.ClipboardFailed;

    const handle = GlobalAlloc(GMEM_MOVEABLE, bytes) orelse return error.OutOfMemory;
    const locked = GlobalLock(handle) orelse {
        _ = GlobalFree(handle);
        return error.ClipboardFailed;
    };
    const dest: [*]u8 = @ptrCast(locked);
    const src: [*]const u8 = @ptrCast(wide.ptr);
    @memcpy(dest[0..bytes], src[0..bytes]);
    _ = GlobalUnlock(handle);
    if (SetClipboardData(CF_UNICODETEXT, handle) == null) {
        _ = GlobalFree(handle);
        return error.ClipboardFailed;
    }
}
