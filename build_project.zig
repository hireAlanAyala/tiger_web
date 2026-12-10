//! Builds one project's server, and nothing else.
//!
//! Two users, one definition:
//!
//! - The repository's `build.zig` imports this file for the pieces every
//!   server build shares (`server_add`, `project_add`, `options_add`,
//!   `sqlite_link`), so the server a user's machine builds is put
//!   together by the same code as the one CI tests.
//! - The CLI carries this file with the framework source and runs it as
//!   the build file (`zig build --build-file`) when a user builds their
//!   project (docs/internal/decision-project-compile.md). On that path
//!   `build` below is the entry point; in the repository it is not
//!   called.
//!
//! Paths are relative to the directory this file is in: the repository
//! root, or the root of the source the CLI unpacked.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

/// Pinned zig version. Verbatim from TB `build.zig:44-61` — a system zig that
/// drifts from `zig/download.sh`'s vendored 0.14.1 produces non-deterministic
/// builds. Hard-fail at compile so the divergence is loud.
pub const zig_version = std.SemanticVersion{
    .major = 0,
    .minor = 14,
    .patch = 1,
};

comptime {
    const zig_version_eq = zig_version.major == builtin.zig_version.major and
        zig_version.minor == builtin.zig_version.minor and
        (zig_version.patch == builtin.zig_version.patch);
    if (!zig_version_eq) {
        @compileError(std.fmt.comptimePrint(
            "unsupported zig version: expected {}, found {}",
            .{ zig_version, builtin.zig_version },
        ));
    }
}

/// What a user's build leaves undecided takes these. The same numbers
/// as the repository build's defaults for `-Dsidecar-count`,
/// `-Dpipeline-slots` and `-Dresponse-large-buffers`.
pub const sidecar_count_default: u8 = 1;
pub const pipeline_slots_default: u8 = 4;
/// Provisional: see `response_large_buffers_max` in
/// `src/framework/constants.zig`, which says what is to be measured.
pub const response_large_buffers_default: u8 = 8;
pub const release_default = "65535.0.0";
pub const release_client_min_default = "0.0.0";

/// Link SQLite from the vendored amalgamation. Zero system dependencies.
pub fn sqlite_link(step: *std.Build.Step.Compile) void {
    const sqlite_flags: []const []const u8 = &.{
        "-DSQLITE_THREADSAFE=1",
        "-DSQLITE_DQS=0",
        "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
    };
    step.addCSourceFile(.{
        .file = step.step.owner.path("src/vendor/sqlite3/sqlite3.c"),
        .flags = sqlite_flags,
    });
    // Zig shim: compiled wrappers for SQLITE_TRANSIENT (see sqlite3_zig.h).
    step.addCSourceFile(.{
        .file = step.step.owner.path("src/vendor/sqlite3/sqlite3_zig.c"),
        .flags = sqlite_flags,
    });
    step.addIncludePath(step.step.owner.path("src/vendor/sqlite3"));
    step.linkLibC();
}

pub fn stdx_module_add(b: *std.Build) *std.Build.Module {
    return b.addModule("stdx", .{
        .root_source_file = b.path("src/framework/stdx/stdx.zig"),
    });
}

pub const Options = struct {
    sidecar_count: u8,
    pipeline_slots: u8,
    response_large_buffers: u8,
    config_verify: bool,
    git_commit: [40]u8,
    release: []const u8,
    release_client_min: []const u8,
};

/// Construct a build_options bundle: one constructor, so every binary's
/// options have the same names. Matches TB's `build_vsr_module()`
/// pattern (`tigerbeetle/build.zig:388-414`).
pub fn options_add(b: *std.Build, options: Options) *std.Build.Step.Options {
    assert(options.sidecar_count > 0);
    assert(options.pipeline_slots > 0);
    assert(options.response_large_buffers > 0);
    const o = b.addOptions();
    o.addOption(u8, "sidecar_count", options.sidecar_count);
    o.addOption(u8, "pipeline_slots", options.pipeline_slots);
    o.addOption(u8, "response_large_buffers", options.response_large_buffers);
    o.addOption(bool, "config_verify", options.config_verify);
    o.addOption(?[40]u8, "git_commit", options.git_commit);
    o.addOption([]const u8, "release", options.release);
    o.addOption([]const u8, "release_client_min", options.release_client_min);
    return o;
}

/// Give a binary its project: the module the framework's files import
/// as `project`. The project's Zig files find the framework through
/// `host`, the root file of the binary they are compiled into
/// (docs/internal/decision-project-compile.md).
pub fn project_add(
    b: *std.Build,
    compile: *std.Build.Step.Compile,
    stdx_module: *std.Build.Module,
    project_root: std.Build.LazyPath,
) void {
    const project = b.createModule(.{ .root_source_file = project_root });
    project.addImport("stdx", stdx_module);
    project.addImport("host", compile.root_module);
    compile.root_module.addImport("project", project);
}

/// The server executable for one project. Not installed: the caller
/// decides what becomes of it.
pub fn server_add(b: *std.Build, options: struct {
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    stdx_module: *std.Build.Module,
    build_options: *std.Build.Step.Options,
    project_root: std.Build.LazyPath,
}) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = options.name,
        .root_source_file = b.path("src/main.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    exe.root_module.addImport("stdx", options.stdx_module);
    project_add(b, exe, options.stdx_module, options.project_root);
    exe.root_module.addOptions("build_options", options.build_options);
    sqlite_link(exe);
    return exe;
}

/// Which CPU a server is compiled for.
pub const Cpu = enum {
    /// The baseline every supported machine has (TigerBeetle's): a
    /// server built on one machine runs on another of its
    /// architecture.
    baseline,
    /// The CPU of the machine that builds it, with everything it has.
    /// Faster where the baseline leaves an instruction set out (SHA
    /// for the session cookie's HMAC), and it may stop with an illegal
    /// instruction on any other machine. For a server built where it
    /// runs.
    native,
};

// Copied from TigerBeetle's build.zig (`resolve_target`), with its
// comment:
//
// TigerBeetle binary requires certain CPU feature and supports a closed set of CPUs. Here, we
// specify exactly which features the binary needs.
//
// Changed from the original:
// - No Windows (principled: the IO layer has no Windows port).
// - `cpu` (ours): `.native` asks for the building machine's CPU in
//   place of the baseline. TigerBeetle ships binaries and has no use
//   for it; here every project compiles its own server, often on the
//   machine that runs it (owner, 2026-12-05).
// - `pub`: the repository's build.zig resolves its target here too.
pub fn resolve_target(
    b: *std.Build,
    target_requested: ?[]const u8,
    cpu_requested: Cpu,
) !std.Build.ResolvedTarget {
    const target_host = @tagName(builtin.target.cpu.arch) ++ "-" ++ @tagName(builtin.target.os.tag);
    const target = target_requested orelse target_host;
    const triples = .{
        "aarch64-linux",
        "aarch64-macos",
        "x86_64-linux",
        "x86_64-macos",
    };
    const cpus = .{
        "baseline+aes+neon",
        "baseline+aes+neon",
        "x86_64_v3+aes",
        "x86_64_v3+aes",
    };

    // Ours: the C library. The server links one (SQLite), which
    // TigerBeetle's does not. Left unsaid, Linux gets a static musl,
    // whose allocator makes a write most of the way to twice as slow
    // (update_product: 3.3 µs to 5.8 µs, `zig build bench
    // --release=safe`). glibc at the version of 2018 keeps the speed
    // and runs on that glibc and every newer one.
    const abis = .{
        "aarch64-linux-gnu.2.28",
        "aarch64-macos",
        "x86_64-linux-gnu.2.28",
        "x86_64-macos",
    };

    const arch_os, const cpu = inline for (triples, abis, cpus) |triple, abi, cpu| {
        if (std.mem.eql(u8, target, triple)) break .{ abi, cpu };
    } else {
        std.log.err("unsupported target: '{s}'", .{target});
        return error.UnsupportedTarget;
    };
    if (cpu_requested == .native and !std.mem.eql(u8, target, target_host)) {
        std.log.err("-Dcpu=native builds for this machine, not for '{s}'", .{target});
        return error.UnsupportedTarget;
    }
    const query = try std.Target.Query.parse(.{
        .arch_os_abi = arch_os,
        .cpu_features = switch (cpu_requested) {
            .baseline => cpu,
            .native => "native",
        },
    });
    return b.resolveTargetQuery(query);
}

/// The two options that say what a server is compiled for, the same in
/// the repository's build and a project's.
pub fn target_option(b: *std.Build) std.Build.ResolvedTarget {
    const target_requested = b.option([]const u8, "target", "The CPU architecture and OS " ++
        "to build for (aarch64-linux, aarch64-macos, x86_64-linux, x86_64-macos)");
    const cpu_requested = b.option(Cpu, "cpu", "baseline (default): runs on every " ++
        "supported machine of the architecture. native: for the CPU of this machine only") orelse
        .baseline;
    return resolve_target(b, target_requested, cpu_requested) catch
        @panic("unsupported target: see the error above");
}

/// The build a user's machine runs. `-Dproject` is the absolute path of
/// the project's root file: the file the scanner wrote, or the
/// project's own root if it has Zig code. Installs `bin/tiger-web`
/// under the prefix.
pub fn build(b: *std.Build) void {
    const target = target_option(b);
    // No preferred mode: the CLI always says which (`-Doptimize=`), and
    // a hand-run build with nothing said gets Debug, the one with every
    // check on.
    const optimize = b.standardOptimizeOption(.{});

    const project_path = b.option(
        []const u8,
        "project",
        "Absolute path of the root file of the project to compile in",
    ) orelse @panic("-Dproject=<absolute path of the project's root file> is required");
    if (!std.fs.path.isAbsolute(project_path)) {
        @panic("-Dproject must be an absolute path");
    }

    const git_commit_str = b.option(
        []const u8,
        "git-commit",
        "The git commit revision of the framework source.",
    ) orelse @panic("-Dgit-commit=<40 hex digits> is required");
    if (git_commit_str.len != 40) @panic("-Dgit-commit must be 40 hex digits");

    const exe = server_add(b, .{
        .name = "tiger-web",
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module_add(b),
        .build_options = options_add(b, .{
            .sidecar_count = sidecar_count_default,
            .pipeline_slots = pipeline_slots_default,
            .response_large_buffers = response_large_buffers_default,
            .config_verify = optimize == .Debug,
            .git_commit = git_commit_str[0..40].*,
            .release = release_default,
            .release_client_min = release_client_min_default,
        }),
        .project_root = .{ .cwd_relative = project_path },
    });
    b.getInstallStep().dependOn(&b.addInstallArtifact(exe, .{}).step);
}
