// SPDX-License-Identifier: MPL-2.0
// build.zig - Build script for DOM mounter FFI
//
// Needs Zig 0.15: `addLibrary` replaced `addStaticLibrary` in 0.15.

const std = @import("std");

/// The three modules exported over the C ABI (build.sh builds the same set).
const libraries = [_][]const u8{
    "dom_mounter",
    "dom_mounter_enhanced",
    "dom_mounter_security",
};

/// Modules with tests but no library of their own.
const test_only = [_][]const u8{"file_io"};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const test_step = b.step("test", "Run every DOM mounter FFI test");

    for (libraries) |name| {
        const lib = b.addLibrary(.{
            .linkage = .static,
            .name = name,
            .root_module = module(b, name, target, optimize),
        });
        b.installArtifact(lib);
    }

    for (libraries ++ test_only) |name| {
        const tests = b.addTest(.{
            .name = name,
            .root_module = module(b, name, target, optimize),
        });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}

fn module(
    b: *std.Build,
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
}
