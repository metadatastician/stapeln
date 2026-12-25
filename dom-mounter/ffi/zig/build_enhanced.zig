// SPDX-License-Identifier: MPL-2.0
// build_enhanced.zig - Build script for enhanced DOM mounter
//
// Needs Zig 0.15: `addLibrary` replaced `addStaticLibrary` in 0.15.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Build enhanced DOM mounter library
    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "dom_mounter_enhanced",
        .root_module = enhanced(b, target, optimize),
    });

    b.installArtifact(lib);

    // Tests for enhanced features
    const tests = b.addTest(.{
        .root_module = enhanced(b, target, optimize),
    });

    const run_tests = b.addRunArtifact(tests);

    const test_step = b.step("test", "Run Phase 1 enhancement tests");
    test_step.dependOn(&run_tests.step);
}

fn enhanced(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/dom_mounter_enhanced.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
}
