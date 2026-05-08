const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

/// Pinned zig version. Verbatim from TB `build.zig:44-61` — a system zig that
/// drifts from `zig/download.sh`'s vendored 0.14.1 produces non-deterministic
/// builds. Hard-fail at compile so the divergence is loud.
const zig_version = std.SemanticVersion{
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

/// Link SQLite from the vendored amalgamation. Zero system dependencies.
fn link_sqlite(step: *std.Build.Step.Compile) void {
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

/// Platforms for cross-compiling the SHM native addon.
/// Matches TigerBeetle's Platform enum pattern (build.zig line 1328).
/// No Windows — we target Linux and macOS only.
const NativePlatform = enum {
    @"aarch64-linux",
    @"x86_64-linux",
    @"aarch64-macos",
    @"x86_64-macos",

    const all: []const NativePlatform = std.enums.values(NativePlatform);

    fn target_resolved(platform: NativePlatform, b: *std.Build) std.Build.ResolvedTarget {
        const query = std.Target.Query.parse(.{
            .arch_os_abi = @tagName(platform),
        }) catch unreachable;
        return b.resolveTargetQuery(query);
    }
};

/// Cross-compile the SHM native addon (shm.c) for all platforms.
/// Matches TigerBeetle's build_node_client pattern:
/// - addLibrary(.dynamic) per platform
/// - vendored node-api-headers
/// - linker_allow_shlib_undefined = true
/// - output to packages/ts/native/dist/{platform}/shm.node
fn build_native_addon(b: *std.Build) *std.Build.Step {
    const step = b.step("native-addon", "Cross-compile shm.node for all platforms");

    for (NativePlatform.all) |platform| {
        const resolved_target = platform.target_resolved(b);

        const lib = b.addLibrary(.{
            .name = "shm",
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .target = resolved_target,
                .optimize = .ReleaseFast,
            }),
        });

        lib.root_module.addCSourceFile(.{
            .file = b.path("packages/ts/native/shm.c"),
            .flags = &.{"-fPIC"},
        });

        lib.root_module.addSystemIncludePath(b.path("src/vendor/node-api-headers"));
        lib.linkLibC();
        lib.linker_allow_shlib_undefined = true;

        // Install to packages/ts/native/dist/{platform}/shm.node in the source tree.
        const usf = b.addUpdateSourceFiles();
        usf.addCopyFileToSource(
            lib.getEmittedBin(),
            b.fmt("packages/ts/native/dist/{s}/shm.node", .{@tagName(platform)}),
        );
        step.dependOn(&usf.step);

        // Linux-only post-build fix: Zig's linkLibC() emits
        // `NEEDED: libc.so` in the dynamic section. On Arch Linux (and
        // any modern glibc distro) `/usr/lib/libc.so` is an ASCII linker
        // script, not a shared object — `dlopen` rejects it with
        // "invalid ELF header". The actual library is `libc.so.6`. We
        // rewrite the NEEDED entry with `patchelf` so the addon loads
        // on these systems. macOS doesn't use NEEDED entries; the
        // platform-specific subdirs for darwin are skipped.
        if (platform == .@"x86_64-linux" or platform == .@"aarch64-linux") {
            const patch = b.addSystemCommand(&.{
                "patchelf",
                "--replace-needed",
                "libc.so",
                "libc.so.6",
                b.fmt("packages/ts/native/dist/{s}/shm.node", .{@tagName(platform)}),
            });
            patch.step.dependOn(&usf.step);
            step.dependOn(&patch.step);
        }
    }

    return step;
}

/// Shared dependencies threaded through artifact builder functions.
///
/// Matches TB's pattern at `tigerbeetle/build.zig:690-711, 1094-1135` —
/// shared modules + options created once in `build()`, passed to each
/// artifact builder as struct fields. No global state; no scattered
/// reconstruction.
const SharedDeps = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    stdx_module: *std.Build.Module,
    build_options: *std.Build.Step.Options,
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Match TigerBeetle's `build.zig:100`: prefer ReleaseSafe when no
    // -Doptimize is given. Empty `.{}` here defaults to Debug, which
    // produces benchmark measurements 60-270% slower than production —
    // a footgun that surfaced as a phantom 5x sidecar regression on
    // 2026-05-04. Production runs ReleaseSafe (asserts engaged); benches
    // should measure that posture by default. Pass -Doptimize=Debug for
    // development with stack traces; -Doptimize=ReleaseFast for
    // max-throughput "theoretical ceiling" measurements.
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const print_exe = b.option(
        bool,
        "print-exe",
        "Build tasks print the path of the executable",
    ) orelse false;

    // stdx module — all compilation units use @import("stdx"), matching TB's pattern.
    // Each compilation unit has its own std_options (root owns log config), but stdx
    // is shared via module wiring so @src().file paths resolve correctly for Snap tests.
    const stdx_module = b.addModule("stdx", .{
        .root_source_file = b.path("src/framework/stdx/stdx.zig"),
    });

    // --- Build options ---
    const sidecar_enabled = b.option(bool, "sidecar", "Enable sidecar handler mode") orelse false;
    const sidecar_count: u8 = b.option(
        u8,
        "sidecar-count",
        "Number of sidecar connections (default 1)",
    ) orelse 1;
    const pipeline_slots: u8 = b.option(
        u8,
        "pipeline-slots",
        "Number of concurrent pipeline slots (default = sidecar-count)",
    ) orelse sidecar_count;
    // Match TigerBeetle's `build.zig` config_verify pattern. Default OFF in
    // ReleaseSafe and ReleaseFast, ON in Debug; opt in via -Dconfig_verify=true
    // for fuzz/sim runs that want the paranoia checks active. This is the
    // discipline that lets TB ship ReleaseSafe in production at high
    // throughput — cheap scalar asserts always run; expensive O(N) paranoia
    // (defer self.invariants(), full-pipeline verify) is gated.
    //
    // Spelling note: TB's `-Dconfig_verify` flag is snake_case while
    // `-Dconfig-release` / `-Dconfig-release-client-min` / `-Dgit-commit`
    // are kebab. We match TB exactly per default-toward-TB-shape.
    const config_verify = b.option(
        bool,
        "config_verify",
        "Enable extra paranoia assertions (gated via constants.verify)",
    ) orelse (optimize == .Debug);

    // cp-discipline: from tigerbeetle@5d934474:build.zig:118-123,126-130,
    // 153-160,165-168,402-405. Both options nullable at b.option time;
    // pair-asserted via the must-set-both panic below (matches TB's design —
    // distinguishes "user did not set release" from "user explicitly set
    // 65535.0.0"). The defaults ("65535.0.0" and "0.0.0") apply at the
    // addOption consumer point. TB's default for client-min is "0.16.4"
    // (their oldest-supported-client); ours is "0.0.0" until adapter
    // packages stabilize. Consumer-side names are TB's short form
    // (`build_options.release`, not `config_release`) per TB's
    // build_vsr_module:402-405 — CLI flag stays kebab end-to-end for
    // grep-ability, internal var stays snake, addOption name is short.
    const config_release = b.option([]const u8, "config-release", "Release triple.");
    const config_release_client_min = b.option(
        []const u8,
        "config-release-client-min",
        "Minimum compatible adapter version.",
    );
    if (config_release == null and config_release_client_min != null) {
        @panic("must set config-release if setting config-release-client-min");
    }
    if (config_release_client_min == null and config_release != null) {
        @panic("must set config-release-client-min if setting config-release");
    }
    assert((config_release == null) == (config_release_client_min == null));

    // cp-discipline: from tigerbeetle@5d934474:build.zig:126-130. Build-time
    // commit SHA stamped into binary for `tiger-web version --verbose` +
    // startup log. Falls back to `git rev-parse HEAD` for local dev (matches
    // TB exactly). The release script overrides via -Dgit-commit=<sha>.
    const git_commit = b.option(
        []const u8,
        "git-commit",
        "The git commit revision of the source code.",
    ) orelse std.mem.trimRight(u8, b.run(&.{ "git", "rev-parse", "--verify", "HEAD" }), "\n");
    assert(git_commit.len == 40);

    const build_options = b.addOptions();
    build_options.addOption(bool, "sidecar_enabled", sidecar_enabled);
    build_options.addOption(bool, "skip_native_routes", false);
    build_options.addOption(u8, "sidecar_count", sidecar_count);
    build_options.addOption(u8, "pipeline_slots", pipeline_slots);
    build_options.addOption(bool, "config_verify", config_verify);
    build_options.addOption(?[40]u8, "git_commit", git_commit[0..40].*);
    build_options.addOption([]const u8, "release", config_release orelse "65535.0.0");
    build_options.addOption(
        []const u8,
        "release_client_min",
        config_release_client_min orelse "0.0.0",
    );

    const deps: SharedDeps = .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = build_options,
    };

    // --- Sidecar simulation options (always sidecar_enabled, always config_verify) ---
    const sidecar_sim_options = b.addOptions();
    sidecar_sim_options.addOption(bool, "sidecar_enabled", true);
    sidecar_sim_options.addOption(bool, "skip_native_routes", false);
    sidecar_sim_options.addOption(u8, "sidecar_count", 2);
    sidecar_sim_options.addOption(u8, "pipeline_slots", 2);
    // sim tests always opt in to paranoia checks regardless of -Dconfig_verify.
    sidecar_sim_options.addOption(bool, "config_verify", true);
    sidecar_sim_options.addOption(?[40]u8, "git_commit", git_commit[0..40].*);
    sidecar_sim_options.addOption([]const u8, "release", "65535.0.0");
    sidecar_sim_options.addOption([]const u8, "release_client_min", "0.0.0");

    // --- Focus CLI options (sidecar always on, native routes skipped, 4 slots) ---
    // Focus CLI always runs with sidecar (it embeds the server + spawns sidecar).
    // 4 pipeline slots for concurrent request handling — one sidecar connection,
    // 4 concurrent in-flight requests.
    const focus_build_options = b.addOptions();
    focus_build_options.addOption(bool, "sidecar_enabled", true);
    focus_build_options.addOption(bool, "skip_native_routes", true);
    focus_build_options.addOption(u8, "sidecar_count", 1);
    focus_build_options.addOption(u8, "pipeline_slots", 4);
    focus_build_options.addOption(bool, "config_verify", config_verify);
    focus_build_options.addOption(?[40]u8, "git_commit", git_commit[0..40].*);
    focus_build_options.addOption([]const u8, "release", config_release orelse "65535.0.0");
    focus_build_options.addOption(
        []const u8,
        "release_client_min",
        config_release_client_min orelse "0.0.0",
    );

    // Cross-compile native addon for all platforms before building focus,
    // so @embedFile can find the platform-specific shm.node binary.
    const native_addon_step = build_native_addon(b);

    // --- Artifacts ---
    const exe = build_tiger_web(b, deps);
    build_check(b, deps);
    build_replay(b, deps);
    build_sim(b, deps);
    build_sidecar_sim(b, deps, sidecar_sim_options);
    const fuzz_exe = build_fuzz(b, deps, print_exe);
    _ = fuzz_exe;
    build_focus(b, deps, focus_build_options, native_addon_step);
    build_zig_sidecar(b, deps);
    const scripts_exe = build_scripts(b, deps);
    build_scanner(b, deps);

    // --- Test pipeline ---
    const unit_test_step = b.step("unit-test", "Run unit tests");
    build_unit_tests(b, deps, unit_test_step);
    build_unit_test_binary(b, deps, unit_test_step);
    build_tidy(b, deps);
    build_integration_tests(b, deps, exe);
    build_adapter_tests(b);

    // --- CI orchestration (must run after scripts_exe is built) ---
    build_ci(b, scripts_exe, .{
        .zig_exe = b.graph.zig_exe,
    });

    // --- Benchmarks ---
    build_bench(b, deps, unit_test_step);
}

// =====================================================================
// Per-artifact builder functions
//
// TB-shape: each artifact has its own builder. Main build() is a thin
// orchestrator that creates shared modules + options, then delegates to
// these builders. Mirrors `tigerbeetle/build.zig`'s pattern of
// `build_tigerbeetle_executable()`, `build_vopr()`, `build_vortex()`,
// etc., each taking a struct of shared dependencies.
//
// Inline `link_sqlite()` and `linkLibC()` per builder — TB doesn't
// centralize C linking either; per-artifact opt-in is the correct
// primitive.
// =====================================================================

/// Main tiger-web binary + `run` step.
fn build_tiger_web(b: *std.Build, deps: SharedDeps) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "tiger-web",
        .root_source_file = b.path("src/main.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    exe.root_module.addImport("stdx", deps.stdx_module);
    exe.root_module.addOptions("build_options", deps.build_options);
    link_sqlite(exe);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run the server");
    run_step.dependOn(&run_cmd.step);

    return exe;
}

/// `check` — compile-only, no link/install. Mirrors TB's build_check
/// (`tigerbeetle/build.zig:597-618`). Wired into `ci -- smoke` for
/// fast-fail compile-break detection.
fn build_check(b: *std.Build, deps: SharedDeps) void {
    const check_exe = b.addExecutable(.{
        .name = "tiger-web-check",
        .root_source_file = b.path("src/main.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    check_exe.root_module.addImport("stdx", deps.stdx_module);
    check_exe.root_module.addOptions("build_options", deps.build_options);
    link_sqlite(check_exe);
    const check_step = b.step("check", "Check if the main exe compiles");
    check_step.dependOn(&check_exe.step);
}

/// `tiger-replay` binary + `replay` step.
fn build_replay(b: *std.Build, deps: SharedDeps) void {
    const replay_exe = b.addExecutable(.{
        .name = "tiger-replay",
        .root_source_file = b.path("src/replay.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    replay_exe.root_module.addImport("stdx", deps.stdx_module);
    replay_exe.root_module.addOptions("build_options", deps.build_options);
    link_sqlite(replay_exe);
    b.installArtifact(replay_exe);

    const replay_cmd = b.addRunArtifact(replay_exe);
    replay_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| replay_cmd.addArgs(args);
    const replay_step = b.step("replay", "Run the replay tool");
    replay_step.dependOn(&replay_cmd.step);
}

/// Simulation tests + `test` step.
fn build_sim(b: *std.Build, deps: SharedDeps) void {
    const sim_tests = b.addTest(.{
        .root_source_file = b.path("src/sim.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    sim_tests.root_module.addImport("stdx", deps.stdx_module);
    sim_tests.root_module.addOptions("build_options", deps.build_options);
    link_sqlite(sim_tests);
    const run_sim_tests = b.addRunArtifact(sim_tests);
    run_sim_tests.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    const test_step = b.step("test", "Run simulation tests");
    test_step.dependOn(&run_sim_tests.step);
}

/// Sidecar simulation tests + `test-sidecar` step. Separate binary with
/// sidecar_enabled=true and config_verify always on (sim runs always
/// opt-in to paranoia checks).
fn build_sidecar_sim(
    b: *std.Build,
    deps: SharedDeps,
    sidecar_sim_options: *std.Build.Step.Options,
) void {
    const sidecar_sim = b.addTest(.{
        .root_source_file = b.path("src/sim_sidecar.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    sidecar_sim.root_module.addImport("stdx", deps.stdx_module);
    sidecar_sim.root_module.addOptions("build_options", sidecar_sim_options);
    link_sqlite(sidecar_sim);
    const run_sidecar_sim = b.addRunArtifact(sidecar_sim);
    run_sidecar_sim.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    const sidecar_test_step = b.step("test-sidecar", "Run sidecar simulation tests");
    sidecar_test_step.dependOn(&run_sidecar_sim.step);
}

/// `tiger-fuzz` binary + `fuzz` step + `fuzz:build` step. The latter
/// (used by CFO) prints the executable path so CFO can spawn the
/// binary directly, separating build time from fuzzer runtime.
fn build_fuzz(b: *std.Build, deps: SharedDeps, print_exe: bool) *std.Build.Step.Compile {
    const fuzz_exe = b.addExecutable(.{
        .name = "tiger-fuzz",
        .root_source_file = b.path("src/fuzz_tests.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    fuzz_exe.root_module.addImport("stdx", deps.stdx_module);
    fuzz_exe.root_module.addOptions("build_options", deps.build_options);
    link_sqlite(fuzz_exe);
    b.installArtifact(fuzz_exe);

    const fuzz_cmd = b.addRunArtifact(fuzz_exe);
    fuzz_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| fuzz_cmd.addArgs(args);
    const fuzz_step = b.step("fuzz", "Run fuzz tests");
    fuzz_step.dependOn(&fuzz_cmd.step);

    const fuzz_build_step = b.step("fuzz:build", "Build fuzz test binary");
    fuzz_build_step.dependOn(print_or_install(b, fuzz_exe, print_exe));

    return fuzz_exe;
}

/// `focus` CLI binary + `focus` step. Always sidecar-mode, native
/// routes skipped, 4 pipeline slots. Embeds the `tiger_web` module
/// (re-export hub) because it lives at repo root for @embedFile of
/// packages/* + templates/*. Phase 3 of runtime-topology.md will fold
/// this into tiger-web's subcommands; for now we extract as-is.
fn build_focus(
    b: *std.Build,
    deps: SharedDeps,
    focus_options: *std.Build.Step.Options,
    native_addon_step: *std.Build.Step,
) void {
    const focus_exe = b.addExecutable(.{
        .name = "focus",
        .root_source_file = b.path("focus.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    focus_exe.root_module.addImport("stdx", deps.stdx_module);
    focus_exe.root_module.addOptions("build_options", focus_options);

    // tiger_web module — public API root for binaries that live
    // outside src/ (focus.zig at repo root, because @embedFile of
    // packages/* + templates/* requires it inside Zig's package
    // boundary). Same pattern as TigerBeetle's `vsr` module rooted
    // at `src/vsr.zig`: a single re-export hub that holds the
    // public surface; cross-tree binaries reach in via
    // `@import("tiger_web").X` rather than relative paths.
    const tiger_web_module = b.createModule(.{
        .root_source_file = b.path("src/tiger_web.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    tiger_web_module.addImport("stdx", deps.stdx_module);
    tiger_web_module.addOptions("build_options", focus_options);
    // tiger_web re-exports storage.zig which @cImports sqlite3_zig.h;
    // the module compiles separately from focus_exe so it needs its
    // own include path + libc link.
    tiger_web_module.addIncludePath(b.path("src/vendor/sqlite3"));
    tiger_web_module.link_libc = true;
    focus_exe.root_module.addImport("tiger_web", tiger_web_module);

    focus_exe.step.dependOn(native_addon_step);
    link_sqlite(focus_exe);
    b.installArtifact(focus_exe);

    const focus_cmd = b.addRunArtifact(focus_exe);
    focus_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| focus_cmd.addArgs(args);
    const focus_step = b.step("focus", "Run the focus CLI");
    focus_step.dependOn(&focus_cmd.step);
}

/// `zig-sidecar` benchmark tool — pure-Zig sidecar speaking SHM
/// CALL/RESULT protocol. Used to measure pure IPC overhead in
/// isolation from JS runtime cost.
fn build_zig_sidecar(b: *std.Build, deps: SharedDeps) void {
    const exe = b.addExecutable(.{
        .name = "zig-sidecar",
        .root_source_file = b.path("src/zig_sidecar.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    // Allow imports from the root (protocol.zig, message.zig).
    exe.root_module.addImport("stdx", deps.stdx_module);
    link_sqlite(exe);
    b.installArtifact(exe);
}

/// `tiger-scripts` binary + `scripts` step. Always Debug — CI
/// orchestration; perf irrelevant. Returned for use by build_ci().
fn build_scripts(b: *std.Build, deps: SharedDeps) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "tiger-scripts",
        .root_source_file = b.path("src/scripts.zig"),
        .target = deps.target,
        .optimize = .Debug,
    });
    exe.root_module.addImport("stdx", deps.stdx_module);
    exe.root_module.addOptions("build_options", deps.build_options);
    b.installArtifact(exe);

    const cmd = b.addRunArtifact(exe);
    cmd.step.dependOn(b.getInstallStep());
    cmd.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    if (b.args) |args| cmd.addArgs(args);
    const step = b.step("scripts", "Run automation scripts");
    step.dependOn(&cmd.step);

    return exe;
}

/// `annotation-scanner` binary + `scan` step.
fn build_scanner(b: *std.Build, deps: SharedDeps) void {
    const exe = b.addExecutable(.{
        .name = "annotation-scanner",
        .root_source_file = b.path("src/annotation_scanner.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    exe.root_module.addImport("stdx", deps.stdx_module);
    b.installArtifact(exe);

    const cmd = b.addRunArtifact(exe);
    if (b.args) |args| {
        cmd.addArgs(args);
    } else {
        cmd.addArg("src/handlers/");
    }
    const step = b.step("scan", "Scan handlers for annotation and status exhaustiveness");
    step.dependOn(&cmd.step);
}

/// Aggregate per-module unit tests, wired into the `unit-test` step.
/// Three categories: pure (no system deps), libc-only (sockets etc.,
/// Linux-only), libc+sqlite (storage/state-machine).
fn build_unit_tests(b: *std.Build, deps: SharedDeps, unit_test_step: *std.Build.Step) void {
    // Pure modules — no libc, no sqlite.
    for ([_][]const u8{
        "src/message.zig",
        "src/framework/message_pool.zig",
        "src/framework/multiversion.zig",
        "src/wal_test.zig",
        "src/annotation_scanner.zig",
        "src/supervisor.zig",
    }) |mod| {
        const unit_test = b.addTest(.{
            .root_source_file = b.path(mod),
            .target = deps.target,
            .optimize = deps.optimize,
        });
        unit_test.root_module.addImport("stdx", deps.stdx_module);
        unit_test.root_module.addOptions("build_options", deps.build_options);
        const run_unit_test = b.addRunArtifact(unit_test);
        run_unit_test.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
        unit_test_step.dependOn(&run_unit_test.step);
    }

    // libc-only modules (Linux-only: io/linux.zig, message_bus.zig,
    // worker_dispatch.zig, worker_integration_test.zig).
    if (deps.target.result.os.tag == .linux) {
        for ([_][]const u8{
            "src/framework/message_bus.zig",
            "src/framework/io/linux.zig",
            "src/framework/worker_dispatch.zig",
            "src/worker_integration_test.zig",
        }) |mod| {
            const unit_test = b.addTest(.{
                .root_source_file = b.path(mod),
                .target = deps.target,
                .optimize = deps.optimize,
            });
            unit_test.root_module.addImport("stdx", deps.stdx_module);
            unit_test.root_module.addOptions("build_options", deps.build_options);
            unit_test.linkLibC();
            const run_ut = b.addRunArtifact(unit_test);
            run_ut.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
            unit_test_step.dependOn(&run_ut.step);
        }
    }

    // libc + sqlite modules.
    for ([_][]const u8{
        "src/storage.zig",
        "src/replay.zig",
        "src/state_machine_test.zig",
    }) |mod| {
        const unit_test = b.addTest(.{
            .root_source_file = b.path(mod),
            .target = deps.target,
            .optimize = deps.optimize,
        });
        unit_test.root_module.addImport("stdx", deps.stdx_module);
        unit_test.root_module.addOptions("build_options", deps.build_options);
        link_sqlite(unit_test);
        const run_ut = b.addRunArtifact(unit_test);
        run_ut.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
        unit_test_step.dependOn(&run_ut.step);
    }

    // Framework unit tests (no sqlite, no libc).
    for ([_][]const u8{
        "src/framework/http.zig",
        "src/framework/marks.zig",
        "src/framework/time.zig",
        "src/framework/auth.zig",
        "src/framework/checksum.zig",
        "src/framework/parse.zig",
    }) |mod| {
        const unit_test = b.addTest(.{
            .root_source_file = b.path(mod),
            .target = deps.target,
            .optimize = deps.optimize,
        });
        unit_test.root_module.addImport("stdx", deps.stdx_module);
        unit_test.root_module.addOptions("build_options", deps.build_options);
        const run_fw_test = b.addRunArtifact(unit_test);
        run_fw_test.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
        unit_test_step.dependOn(&run_fw_test.step);
    }

    // Trace engine + event tests (libc-only).
    for ([_][]const u8{ "src/trace_event.zig", "src/trace.zig" }) |trace_file| {
        const trace_test = b.addTest(.{
            .root_source_file = b.path(trace_file),
            .target = deps.target,
            .optimize = deps.optimize,
        });
        trace_test.root_module.addImport("stdx", deps.stdx_module);
        trace_test.root_module.addOptions("build_options", deps.build_options);
        trace_test.linkLibC();
        const run_trace_test = b.addRunArtifact(trace_test);
        unit_test_step.dependOn(&run_trace_test.step);
    }

    // Shell + scripts tests.
    const shell_test = b.addTest(.{
        .root_source_file = b.path("src/shell.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    shell_test.root_module.addImport("stdx", deps.stdx_module);
    shell_test.root_module.addOptions("build_options", deps.build_options);
    const run_shell_test = b.addRunArtifact(shell_test);
    run_shell_test.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    unit_test_step.dependOn(&run_shell_test.step);

    const scripts_test = b.addTest(.{
        .root_source_file = b.path("src/scripts.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    scripts_test.root_module.addImport("stdx", deps.stdx_module);
    scripts_test.root_module.addOptions("build_options", deps.build_options);
    const run_scripts_test = b.addRunArtifact(scripts_test);
    run_scripts_test.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    unit_test_step.dependOn(&run_scripts_test.step);
}

/// `unit-test-build` step — produces `zig-out/bin/tiger-unit-test`,
/// the kcov-attachable aggregated test binary. Mirrors TigerBeetle's
/// `test:unit:build` pattern at `tigerbeetle/build.zig:895-918`.
/// Also produces `tiger-stdx-test` as a separate artifact (TB
/// pattern: stdx tests can't run from main aggregator due to module
/// path collision; separate binary keeps them runnable).
fn build_unit_test_binary(b: *std.Build, deps: SharedDeps, unit_test_step: *std.Build.Step) void {
    const unit_test_binary = b.addTest(.{
        .name = "tiger-unit-test",
        .root_source_file = b.path("src/tiger_unit_tests.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    unit_test_binary.root_module.addImport("stdx", deps.stdx_module);
    unit_test_binary.root_module.addOptions("build_options", deps.build_options);
    // `test_options` matches TB's `tigerbeetle/build.zig:885-893,915`
    // pattern: a build-time module that exposes a `benchmark: bool`
    // toggle. `framework/bench.zig` reads it at line 77 to switch
    // between smoke (small inputs, silent) and benchmark (real
    // inputs, prints) modes. The aggregator carries
    // `framework/bench.zig` so it has to provide the option module.
    //
    // **Intent: aggregator runs in smoke mode.** TB's `b.args`
    // populates from `zig build test -- "benchmark: name"`-style
    // invocations; ours doesn't because `unit_test_binary` is an
    // install-only step (`addInstallArtifact`, not `addRunArtifact`),
    // so `b.args` is empty here regardless of how `zig build` was
    // invoked. Result: `test_options.benchmark` is always false,
    // bench files always run their smoke variant inside
    // `tiger-unit-test` — the desired behavior. The TB-style
    // `b.args` parser is preserved verbatim in case our invocation
    // shape ever grows to match TB's, so this expression doesn't
    // need to be rewritten when that happens.
    const test_options = b.addOptions();
    test_options.addOption(bool, "benchmark", for (b.args orelse &.{}) |arg| {
        if (std.mem.indexOf(u8, arg, "benchmark") != null) break true;
    } else false);
    unit_test_binary.root_module.addOptions("test_options", test_options);
    link_sqlite(unit_test_binary);
    unit_test_binary.linkLibC();
    const unit_test_build_step = b.step(
        "unit-test-build",
        "Build unit tests as ./zig-out/bin/tiger-unit-test",
    );
    unit_test_build_step.dependOn(&b.addInstallArtifact(unit_test_binary, .{}).step);

    // stdx tests as a separate target. Mirrors TigerBeetle's
    // `test-stdx` at `tigerbeetle/build.zig:895-903`: separate
    // `b.addTest`, separate install artifact, separate run artifact,
    // both wired into the unit-test pipeline.
    const stdx_test_binary = b.addTest(.{
        .name = "tiger-stdx-test",
        .root_source_file = b.path("src/framework/stdx/stdx.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    unit_test_build_step.dependOn(&b.addInstallArtifact(stdx_test_binary, .{}).step);
    const run_stdx_tests = b.addRunArtifact(stdx_test_binary);
    run_stdx_tests.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    unit_test_step.dependOn(&run_stdx_tests.step);
}

/// `tidy` — discipline-as-tests. Sole mechanical-discipline checker
/// (TB src/tidy.zig port). Subsumes the prior trio of ad-hoc
/// scanners (style_check / bench_check / metrics / coverage). Wired
/// into `ci -- smoke` so every push runs the full tidy gate.
fn build_tidy(b: *std.Build, deps: SharedDeps) void {
    const tidy_tests = b.addTest(.{
        .name = "tiger-tidy-test",
        .root_source_file = b.path("src/tidy.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    tidy_tests.root_module.addImport("stdx", deps.stdx_module);
    const run_tidy_tests = b.addRunArtifact(tidy_tests);
    const tidy_step = b.step("tidy", "Run tidy.zig discipline checks");
    tidy_step.dependOn(&run_tidy_tests.step);
}

/// `test-integration` step — TB-shape integration tests that spawn the
/// pre-built tiger-web binary and assert CLI/binary-shape properties
/// (boots, listens, serves, exits clean). Mirrors
/// `tigerbeetle/src/integration_tests.zig` + `tigerbeetle/build.zig:991-1018`.
///
/// The test binary itself contains no tiger-web code; it spawns
/// `./tiger-web`. Handler-pipeline coverage does NOT live here —
/// that belongs in `src/sim.zig` and (forthcoming) `src/state_machine_tests.zig`.
fn build_integration_tests(b: *std.Build, deps: SharedDeps, exe: *std.Build.Step.Compile) void {
    const integration_tests_options = b.addOptions();
    integration_tests_options.addOptionPath("tiger_web_exe", exe.getEmittedBin());

    const integration_tests = b.addTest(.{
        .name = "test-integration",
        .root_source_file = b.path("src/integration_tests.zig"),
        .target = deps.target,
        .optimize = deps.optimize,
    });
    integration_tests.root_module.addImport("stdx", deps.stdx_module);
    integration_tests.root_module.addOptions("test_options", integration_tests_options);

    const run_integration_tests = b.addRunArtifact(integration_tests);
    run_integration_tests.has_side_effects = true;
    run_integration_tests.step.dependOn(b.getInstallStep());

    const test_integration_step = b.step(
        "test-integration",
        "Run binary-spawn integration tests",
    );
    test_integration_step.dependOn(&run_integration_tests.step);
}

/// `test-adapter` step — cross-language adapter tests (requires `npx tsx`).
/// Protocol vectors + round-trip tests validate TS serde against
/// committed binary vectors.
fn build_adapter_tests(b: *std.Build) void {
    const adapter_test_step = b.step("test-adapter", "Run TypeScript cross-language tests");
    for ([_][]const u8{
        "src/generated/routing_test.ts",
        "packages/ts/test/protocol_test.ts",
        "packages/ts/test/round_trip_test.ts",
        "packages/ts/test/fuzz_test.ts",
    }) |test_file| {
        const cmd = b.addSystemCommand(&.{ "npx", "-y", "tsx", test_file });
        adapter_test_step.dependOn(&cmd.step);
    }
}

/// Microbenchmark sources, compiled twice each:
///   - smoke: small inputs, silent, assert_budget fires. Part of unit-test.
///   - real:  large inputs, prints. Part of `zig build bench`.
///
/// SQLite is linked into every bench artifact uniformly, matching all
/// other artifacts in this build. Primitive benches (aegis_checksum,
/// crc_frame, etc.) don't import storage today, but the framework will
/// use SQLite for persistent internal state (replay state, audit logs,
/// rate limiting, idempotency keys) — bundling it everywhere keeps build
/// configuration uniform and avoids "I forgot to flip the flag" gotchas.
/// TB-shape: one binary, same dependencies everywhere; no "lite" variants.
fn build_bench(b: *std.Build, deps: SharedDeps, unit_test_step: *std.Build.Step) void {
    const bench_sources = [_][]const u8{
        "src/state_machine_benchmark.zig",
        "src/aegis_checksum_benchmark.zig",
        "src/crc_frame_benchmark.zig",
        "src/hmac_session_benchmark.zig",
        "src/wal_parse_benchmark.zig",
        "src/route_match_benchmark.zig",
        "src/dispatch_indirection_benchmark.zig",
    };

    const bench_smoke_options = b.addOptions();
    bench_smoke_options.addOption(bool, "benchmark", false);

    const bench_real_options = b.addOptions();
    bench_real_options.addOption(bool, "benchmark", true);

    const bench_step = b.step("bench", "Run micro-benchmarks (real mode)");

    for (bench_sources) |src| {
        const bench_smoke = b.addTest(.{
            .root_source_file = b.path(src),
            .target = deps.target,
            .optimize = deps.optimize,
        });
        bench_smoke.root_module.addImport("stdx", deps.stdx_module);
        bench_smoke.root_module.addOptions("build_options", deps.build_options);
        bench_smoke.root_module.addOptions("test_options", bench_smoke_options);
        link_sqlite(bench_smoke);
        const run_bench_smoke = b.addRunArtifact(bench_smoke);
        run_bench_smoke.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
        unit_test_step.dependOn(&run_bench_smoke.step);

        const bench_real = b.addTest(.{
            .root_source_file = b.path(src),
            .target = deps.target,
            .optimize = deps.optimize,
        });
        bench_real.root_module.addImport("stdx", deps.stdx_module);
        bench_real.root_module.addOptions("build_options", deps.build_options);
        bench_real.root_module.addOptions("test_options", bench_real_options);
        link_sqlite(bench_real);
        const bench_run = b.addRunArtifact(bench_real);
        bench_run.has_side_effects = true;
        bench_step.dependOn(&bench_run.step);
    }
}

// =====================================================================
// CI orchestration helpers (ported from TB's `build_ci`).
// =====================================================================

/// CI pipeline — ported from TigerBeetle's build.zig build_ci pattern.
/// Invokes build steps as subprocesses so each has its own exit code.
fn build_ci(
    b: *std.Build,
    scripts: *std.Build.Step.Compile,
    options: struct { zig_exe: []const u8 },
) void {
    const step_ci = b.step("ci", "Run the full CI pipeline");

    const CIMode = enum {
        smoke, // Fast-fail: fmt + compile-check + scripts --help. Mirrors TB.
        @"test", // Main test suite: scan, unit tests, sim tests, fuzz smoke.
        fuzz, // Fuzz smoke + commit-SHA seeded fuzz run.
        clients, // Example project tests (adapter + integration).
        default, // smoke + test + clients.
        all,
    };

    const mode: CIMode = if (b.args) |args| mode: {
        if (args.len != 1) {
            step_ci.dependOn(&b.addFail("ci: expected 1 argument (smoke|test|fuzz|clients)").step);
            return;
        }
        if (std.meta.stringToEnum(CIMode, args[0])) |m| {
            break :mode m;
        } else {
            step_ci.dependOn(&b.addFail("ci: unknown mode").step);
            return;
        }
    } else .default;

    const all = mode == .all;
    const default = all or mode == .default;

    if (default or mode == .smoke) {
        // Fast-fail layer. Mirrors TigerBeetle's `ci -- smoke` (build.zig:471–478):
        // formatter check + main-exe compile-check + scripts compile-check
        // + full tidy mechanical-discipline gate. Catches the common-case
        // breakage in seconds rather than waiting for the full test suite.
        const fmt_check = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt", "--check", "." });
        fmt_check.setName("zig fmt --check");
        step_ci.dependOn(&fmt_check.step);
        build_ci_step(b, step_ci, &.{"check"});
        build_ci_step(b, step_ci, &.{"tidy"});
        build_ci_script(b, step_ci, scripts, &.{"--help"}, options.zig_exe);
    }

    if (default or mode == .@"test") {
        // Scan annotations — regenerate routes + manifest.
        build_ci_step(b, step_ci, &.{
            "scan",
            "--",
            "src/handlers/",
            "--routes-zig=src/generated/routes.generated.zig",
            "--manifest=src/generated/manifest.json",
        });
        // Freshness check — committed codegen outputs must match the scanner.
        // The manifest no longer embeds source line numbers (they polluted
        // the diff on every unrelated handler edit), so it is stable under
        // handler-body edits and can be freshness-checked like the routes.
        // A manual scan that clobbers `generated/manifest.json` with a
        // non-canonical source dir will now fail CI loudly.
        const freshness = b.addSystemCommand(&.{
            "git",
            "diff",
            "--exit-code",
            "src/generated/routes.generated.zig",
            "src/generated/manifest.json",
        });
        freshness.setName("freshness check: generated/");
        step_ci.dependOn(&freshness.step);
        // Unit tests.
        build_ci_step(b, step_ci, &.{"unit-test"});
        // Benchmark pipeline probe — runs every primitive + pipeline
        // bench end-to-end on the CI runner. NOT a regression gate
        // (assert_budget fires only in smoke mode, inside unit-test);
        // this confirms the bench pipeline builds and executes on
        // ubuntu-22.04. Phase F recalibrates budgets against output
        // from this exact runner class.
        build_ci_step(b, step_ci, &.{"bench"});
        // Simulation tests.
        build_ci_step(b, step_ci, &.{"test"});
        // Cross-language adapter tests (Level 1: binary protocol boundary).
        // Must run after unit-test which generates the binary vectors.
        build_ci_step(b, step_ci, &.{"test-adapter"});
        // Fuzz smoke — Linux-only for now (replay fuzzer has macOS file IO issues).
        // Fuzz smoke — all fuzzers use SimIO/FuzzIO, no platform-specific syscalls.
        build_ci_step(b, step_ci, &.{ "fuzz", "--", "smoke" });
        // Scripts help (verifies scripts compile).
        build_ci_script(b, step_ci, scripts, &.{"--help"}, options.zig_exe);
    }

    if (all or mode == .fuzz) {
        build_ci_step(b, step_ci, &.{ "fuzz", "--", "smoke" });
        // Per-commit deterministic fuzz: state_machine with commit SHA as seed.
        // Same idea as TB's VOPR — every commit gets a unique fuzz pass.
        // Convert first 8 hex chars of SHA to decimal u32 via printf.
        const cmd = std.mem.join(b.allocator, " ", &.{
            options.zig_exe,
            "build",
            "fuzz",
            "--",
            "state_machine",
            "$(printf '%d' 0x$(git rev-parse HEAD | cut -c1-8))",
        }) catch @panic("OOM");
        const fuzz_seeded = b.addSystemCommand(&.{ "sh", "-c", cmd });
        fuzz_seeded.has_side_effects = true;
        fuzz_seeded.setName("fuzz state_machine <commit-sha>");
        step_ci.dependOn(&fuzz_seeded.step);
    }

    if (default or all or mode == .clients) {
        // Example project integration test (Level 2: full handler logic).
        // ci.zig builds the focus binary + symlinks it before running examples.
        build_ci_script(b, step_ci, scripts, &.{"ci"}, options.zig_exe);
    }
}

/// Run a build step as a subprocess. Ported from TB's build_ci_step.
fn build_ci_step(
    b: *std.Build,
    step_ci: *std.Build.Step,
    command: []const []const u8,
) void {
    const system_command = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
    for (command) |arg| system_command.addArg(arg);
    const name = std.mem.join(b.allocator, " ", command) catch @panic("OOM");
    system_command.setName(name);
    system_command.has_side_effects = true;
    step_ci.dependOn(&system_command.step);
}

/// Run the scripts executable with args. Ported from TB's build_ci_script.
fn build_ci_script(
    b: *std.Build,
    step_ci: *std.Build.Step,
    scripts: *std.Build.Step.Compile,
    argv: []const []const u8,
    zig_exe: []const u8,
) void {
    const run_artifact = b.addRunArtifact(scripts);
    run_artifact.addArgs(argv);
    run_artifact.setEnvironmentVariable("ZIG_EXE", zig_exe);
    run_artifact.has_side_effects = true;
    step_ci.dependOn(&run_artifact.step);
}

/// Ported from TigerBeetle's build.zig. When print=true, compiles the artifact
/// and prints its path to stdout (used by CFO to spawn the binary directly,
/// separating build time from fuzzer runtime). When print=false, installs normally.
fn print_or_install(b: *std.Build, compile: *std.Build.Step.Compile, print: bool) *std.Build.Step {
    const PrintStep = struct {
        step: std.Build.Step,
        compile: *std.Build.Step.Compile,

        fn make(step: *std.Build.Step, _: std.Build.Step.MakeOptions) !void {
            const print_step: *@This() = @fieldParentPtr("step", step);
            const path = print_step.compile.getEmittedBin().getPath2(step.owner, step);
            try std.io.getStdOut().writer().print("{s}\n", .{path});
        }
    };

    if (print) {
        const print_step = b.allocator.create(PrintStep) catch @panic("OOM");
        print_step.* = .{
            .step = std.Build.Step.init(.{
                .id = .custom,
                .name = "print exe",
                .owner = b,
                .makeFn = PrintStep.make,
            }),
            .compile = compile,
        };
        print_step.step.dependOn(&print_step.compile.step);
        return &print_step.step;
    } else {
        return &b.addInstallArtifact(compile, .{}).step;
    }
}
