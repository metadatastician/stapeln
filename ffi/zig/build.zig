// SPDX-License-Identifier: MPL-2.0
// Build script for Stapeln Zig FFI library.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const shared_root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "stapeln_ffi",
        .root_module = shared_root_module,
    });
    lib.linkLibC();
    b.installArtifact(lib);

    const static_root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const static_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "stapeln_ffi",
        .root_module = static_root_module,
    });
    static_lib.linkLibC();
    b.installArtifact(static_lib);

    // --- Crypto library (real SHA-256 + Ed25519) ---

    const crypto_shared_module = b.createModule(.{
        .root_source_file = b.path("src/crypto.zig"),
        .target = target,
        .optimize = optimize,
    });

    const crypto_lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "stapeln_crypto",
        .root_module = crypto_shared_module,
    });
    b.installArtifact(crypto_lib);

    const crypto_static_module = b.createModule(.{
        .root_source_file = b.path("src/crypto.zig"),
        .target = target,
        .optimize = optimize,
    });

    const crypto_static_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "stapeln_crypto",
        .root_module = crypto_static_module,
    });
    b.installArtifact(crypto_static_lib);

    // --- Bridge executable (spawned by Stapeln.NativeBridge) ---

    const bridge = b.addExecutable(.{
        .name = "stapeln_bridge",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bridge_cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(bridge);

    // --- Tests ---

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    tests.linkLibC();

    const crypto_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/crypto.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const bridge_tests = b.addTest(.{
        .name = "bridge_cli",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bridge_cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_tests = b.addRunArtifact(tests);
    const run_crypto_tests = b.addRunArtifact(crypto_tests);
    const test_step = b.step("test", "Run all Zig unit tests");
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&run_crypto_tests.step);
    test_step.dependOn(&b.addRunArtifact(bridge_tests).step);

    // Integration tests: call the C ABI the way a consumer links it.
    //
    // NOT part of `test`, because it cannot link yet: it calls the JSON stack
    // ABI that ABI-FFI-README.adoc documents (stapeln_create_stack_json and
    // friends) and src/main.zig exports none of those symbols. The step exists
    // so the gap is visible and fails loudly. See DEBT.adoc C-6.
    const integration_tests = b.addTest(.{
        .name = "integration",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/integration_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    integration_tests.linkLibrary(static_lib);
    integration_tests.linkLibC();
    const integration_step = b.step("test-integration", "Run C ABI integration tests (fails: exports missing)");
    integration_step.dependOn(&b.addRunArtifact(integration_tests).step);
}
