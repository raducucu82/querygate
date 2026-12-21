const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const nanoui = b.dependency("nanoui", .{
        .target = target,
        .optimize = optimize,
        .webview2 = @as([]const u8, "none"),
    });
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
    b.installArtifact(preview);
    b.getInstallStep().dependOn(&b.addInstallFile(nanoui.path("LICENSE"), "bin/NanoUI-LICENSE.txt").step);
    b.getInstallStep().dependOn(&b.addInstallFile(nanoui.path("THIRD_PARTY_NOTICES.md"), "bin/NanoUI-THIRD_PARTY_NOTICES.md").step);
}
