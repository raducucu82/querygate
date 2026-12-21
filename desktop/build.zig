const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const nanoui = b.dependency("nanoui", .{
        .target = target,
        .optimize = optimize,
        .webview2 = @as([]const u8, "none"),
    });

    // Single version source shared with packaging/scripts/build-windows.ps1 and
    // embedded in the UI by app_version.zig. The .rc resource compiles this
    // generated header so the PE VERSIONINFO cannot drift from desktop/VERSION.
    const version = std.mem.trim(u8, @embedFile("VERSION"), " \t\r\n");
    var parts = std.mem.splitScalar(u8, version, '.');
    const major = parts.next() orelse @panic("VERSION must be major.minor.patch");
    const minor = parts.next() orelse @panic("VERSION must be major.minor.patch");
    const patch = parts.next() orelse @panic("VERSION must be major.minor.patch");
    if (parts.next() != null) @panic("VERSION must be major.minor.patch");

    const win_files = b.addWriteFiles();
    _ = win_files.add("version.h", b.fmt(
        \\#define QG_VERSION_MAJOR {s}
        \\#define QG_VERSION_MINOR {s}
        \\#define QG_VERSION_PATCH {s}
        \\#define QG_VERSION_STR "{s}"
        \\#define QG_VERSION_STR4 "{s}.0"
        \\
    , .{ major, minor, patch, version, version }));

    const preview = b.addExecutable(.{
        .name = "QueryGatePreview",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "nanoui", .module = nanoui.module("nanoui") }},
        }),
    });
    preview.subsystem = .windows;
    preview.root_module.linkSystemLibrary("advapi32", .{});
    preview.root_module.linkSystemLibrary("shell32", .{});
    preview.root_module.linkSystemLibrary("user32", .{});
    preview.root_module.addWin32ResourceFile(.{
        .file = b.path("win/querygate.rc"),
        .include_paths = &.{win_files.getDirectory()},
    });
    b.installArtifact(preview);
    b.getInstallStep().dependOn(&b.addInstallFile(nanoui.path("LICENSE"), "bin/NanoUI-LICENSE.txt").step);
    b.getInstallStep().dependOn(&b.addInstallFile(nanoui.path("THIRD_PARTY_NOTICES.md"), "bin/NanoUI-THIRD_PARTY_NOTICES.md").step);
}
