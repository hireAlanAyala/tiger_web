const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

/// What every server build shares, and the build file a user's machine
/// runs for their own project. The pinned-compiler check is in there,
/// so it holds for both.
const build_project = @import("build_project.zig");
const link_sqlite = build_project.sqlite_link;

/// Platforms for cross-compiling the SHM native addon.
/// Matches TigerBeetle's Platform enum pattern (build.zig line 1328).
/// No Windows — we target Linux and macOS only.
const NativePlatform = enum {
    @"aarch64-linux",
    @"x86_64-linux",
    @"aarch64-macos",
    @"x86_64-macos",

    const all: []const NativePlatform = std.enums.values(NativePlatform);

    /// The target the addon is compiled for. The tag names the directory
    /// the addon is installed to and looked up by (`${arch}-${platform}`
    /// in sidecar.ts, `native_platform` in cli.zig); the Linux targets
    /// name the ABI, as TigerBeetle's `Platform` does for its Node client
    /// (`x86_64-linux-gnu.2.27`). A bare `x86_64-linux` resolves to musl,
    /// whose dynamic libc is `libc.so`: the addon then needed `libc.so`,
    /// which glibc systems do not have as a shared object (on Arch it is
    /// a linker script, and `dlopen` refuses it). It was renamed after
    /// the link with `patchelf` (f33a8ed), a Linux tool the build then
    /// needed on every host, macOS too. Linked against glibc 2.27, the
    /// addon needs `libc.so.6` and nothing renames it.
    fn target(platform: NativePlatform) []const u8 {
        return switch (platform) {
            .@"aarch64-linux" => "aarch64-linux-gnu.2.27",
            .@"x86_64-linux" => "x86_64-linux-gnu.2.27",
            .@"aarch64-macos", .@"x86_64-macos" => @tagName(platform),
        };
    }

    fn target_resolved(platform: NativePlatform, b: *std.Build) std.Build.ResolvedTarget {
        const query = std.Target.Query.parse(.{
            .arch_os_abi = platform.target(),
        }) catch unreachable;
        const resolved = b.resolveTargetQuery(query);
        if (resolved.result.os.tag == .linux) assert(resolved.result.abi == .gnu);
        if (resolved.result.os.tag != .linux) assert(resolved.result.os.tag == .macos);
        return resolved;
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
    }

    return step;
}

const build_options_for = build_project.options_add;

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

pub fn build(b: *std.Build) void {
    // TigerBeetle's: a closed set of targets, each with the CPU features
    // the binary needs and no others (`build_project.resolve_target`).
    const target = build_project.target_option(b);
    // Debug unless `--release` is given, which means ReleaseSafe, the
    // mode a shipped server is built in (`--release=fast` for a
    // ceiling). With a preferred mode there is no `-Doptimize`. Debug
    // is 3 to 15 times slower: a number measured without `--release`
    // is not a number about production (a phantom 5x sidecar
    // regression, 2026-05-04; the CPU baseline's cost overstated
    // fifteenfold, 2026-12-05).
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const print_exe = b.option(
        bool,
        "print-exe",
        "Build tasks print the path of the executable",
    ) orelse false;

    // stdx module — all compilation units use @import("stdx"), matching TB's pattern.
    // Each compilation unit has its own std_options (root owns log config), but stdx
    // is shared via module wiring so @src().file paths resolve correctly for Snap tests.
    const stdx_module = build_project.stdx_module_add(b);

    // --- Build options ---
    // The SHM transport plumbing is compiled into every binary today
    // (workers are sidecar-runtime in every binary). Whether a sidecar
    // is actually paired at runtime is determined by `main.zig`'s
    // `wire_sidecar` gate on the user-passed `--sidecar` CLI arg,
    // observed via `Server.sidecar_bus_wired`.
    const sidecar_count: u8 = b.option(
        u8,
        "sidecar-count",
        "Number of sidecar connections (default 1)",
    ) orelse 1;
    // 4 concurrent in-flight requests is the default for both native
    // and sidecar modes. Back-of-envelope: at 5k–50k req/s with
    // 10–50 µs per request, ~4 requests are in-flight at peak under
    // the framework's typical web workload (one slot busy on prefetch
    // IO, one on handle, one on render, one accept-side). Sidecar
    // deployments override via -Dpipeline-slots= when their handler
    // latency profile differs.
    const pipeline_slots: u8 = b.option(
        u8,
        "pipeline-slots",
        "Number of concurrent pipeline slots (default 4)",
    ) orelse 4;
    // How many large response buffers the server allocates at startup
    // (`response_large_buffers_max` in src/framework/constants.zig).
    // Provisional until measured; an option of this repository's build
    // only, as `-Dpipeline-slots` is, so that the measurement can vary
    // it. A user's project build takes the default and has no say.
    const response_large_buffers: u8 = b.option(
        u8,
        "response-large-buffers",
        "Number of 128 KiB response buffers for large pages (default 8, provisional)",
    ) orelse build_project.response_large_buffers_default;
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
    const git_commit_str = b.option(
        []const u8,
        "git-commit",
        "The git commit revision of the source code.",
    ) orelse std.mem.trimRight(u8, b.run(&.{ "git", "rev-parse", "--verify", "HEAD" }), "\n");
    assert(git_commit_str.len == 40);
    const git_commit: [40]u8 = git_commit_str[0..40].*;

    // Two options bundles — main build, sidecar-sim test. (The CLI has its own.)
    // Constructed via the shared `build_options_for` helper (matches TB's
    // factored `build_vsr_module()` pattern at tigerbeetle/build.zig:388-414).
    const main_options = build_options_for(b, .{
        .sidecar_count = sidecar_count,
        .pipeline_slots = pipeline_slots,
        .response_large_buffers = response_large_buffers,
        .config_verify = config_verify,
        .git_commit = git_commit,
        .release = config_release orelse "65535.0.0",
        .release_client_min = config_release_client_min orelse "0.0.0",
    });

    // Sidecar-sim always opts into config_verify regardless of the build flag.
    const sidecar_sim_options = build_options_for(b, .{
        .sidecar_count = 2,
        .pipeline_slots = 2,
        // Two, so that a test holds every one with two clients that do
        // not read (SimIO has eight clients, two of them sidecars).
        .response_large_buffers = 2,
        .config_verify = true,
        .git_commit = git_commit,
        .release = "65535.0.0",
        .release_client_min = "0.0.0",
    });

    // The options of the server a project gets (`build_project.zig`), for
    // what is said of that server whatever this build was asked for: the
    // write ledger. No commit, so that a new one does not build it again.
    const project_options = build_options_for(b, .{
        .sidecar_count = build_project.sidecar_count_default,
        .pipeline_slots = build_project.pipeline_slots_default,
        .response_large_buffers = build_project.response_large_buffers_default,
        .config_verify = false,
        .git_commit = @splat('0'),
        .release = build_project.release_default,
        .release_client_min = build_project.release_client_min_default,
    });
    const ledger_update = b.option(
        bool,
        "ledger-update",
        "`ledger` writes src/write_ledger.txt in place of checking it",
    ) orelse false;

    // TigerBeetle's option (`build.zig:124`): the server's LLVM IR beside
    // it, for `src/copyhound.zig` and for a person.
    const emit_llvm_ir = b.option(
        bool,
        "emit-llvm-ir",
        "Install the server's LLVM IR as zig-out/bin/tiger-web.ll",
    ) orelse false;

    // --- Top-level steps declared up-front ---
    //
    // Mirrors TB's `tigerbeetle/build.zig:67-98` `build_steps` pattern: every
    // user-facing `zig build X` step is registered here in `build()`, then the
    // step pointer is threaded into the artifact builder that populates it.
    // Keeps the public step surface visible at-a-glance, instead of scattered
    // across builder functions.
    const steps = .{
        // `install` is the default-install step (`b.getInstallStep()`).
        // Threaded explicitly through builders that install artifacts so
        // the dependency is visible at each call site, matching TB's
        // pattern at `tigerbeetle/build.zig:209-212`.
        .install = b.getInstallStep(),
        .run = b.step("run", "Run the server"),
        .check = b.step("check", "Check if the main exe compiles"),
        .replay = b.step("replay", "Run the replay tool"),
        .test_sim = b.step("test", "Run simulation tests"),
        .test_sidecar = b.step("test-sidecar", "Run sidecar simulation tests"),
        .seeds_build = b.step(
            "seeds-build",
            "Build the seeded test binaries that `scripts -- seeds` runs",
        ),
        .fuzz = b.step("fuzz", "Run fuzz tests"),
        .fuzz_build = b.step("fuzz:build", "Build fuzz test binary"),
        .fuzz_sidecar_build = b.step(
            "fuzz-sidecar:build",
            "Build the fuzz binary of the sidecar's project (tiger-fuzz-sidecar)",
        ),
        // Building the CLI and running it are two steps: `cli` with no
        // arguments is a build that succeeds, never a run that asks for
        // a subcommand.
        .cli = b.step("cli", "Build the tiger-web CLI into zig-out/dist/tiger-web"),
        .cli_run = b.step("cli-run", "Run the tiger-web CLI (new, build, dev): cli-run -- <args>"),
        .scripts = b.step("scripts", "Run automation scripts"),
        .scan = b.step("scan", "Scan handlers for annotation and status exhaustiveness"),
        .build_errors = b.step(
            "build-errors",
            "Write docs/guide/build-errors.md and the build errors' golden file",
        ),
        .reference = b.step(
            "reference",
            "Write docs/guide/reference-cli.md and reference-limits.md from the code",
        ),
        .docs_check = b.step(
            "docs-check",
            "Check the flags, build errors and limits the guide and the website name",
        ),
        .unit_test = b.step("unit-test", "Run unit tests"),
        .vectors = b.step(
            "vectors",
            "Write packages/vectors/ again from the tests that generate it",
        ),
        .unit_test_build = b.step(
            "unit-test-build",
            "Build unit tests as ./zig-out/bin/tiger-unit-test",
        ),
        .tidy = b.step("tidy", "Run tidy.zig discipline checks"),
        .test_integration = b.step(
            "test-integration",
            "Run binary-spawn integration tests",
        ),
        .test_project = b.step(
            "test-project",
            "Scaffold a project with the CLI and run it end to end",
        ),
        .test_production = b.step(
            "test-production",
            "Compare the simulated server with the production server on the same requests",
        ),
        .test_adapter = b.step("test-adapter", "Run TypeScript cross-language tests"),
        .test_rust = b.step(
            "test-rust",
            "Run the Rust SDK's rustfmt, clippy and tests on the pinned toolchain",
        ),
        .test_client = b.step(
            "test-client",
            "Run the browser engine's arrival model and its tests in headless Chromium and Firefox",
        ),
        .bench = b.step("bench", "Run micro-benchmarks (real mode)"),
        .ledger = b.step(
            "ledger",
            "Check the production server's large fixed-size writes against src/write_ledger.txt",
        ),
        .ci = b.step("ci", "Run the full CI pipeline"),
    };

    // Cross-compile native addon for all platforms before building the CLI,
    // so @embedFile can find the platform-specific shm.node binary.
    const native_addon_step = build_native_addon(b);

    // --- Artifacts ---
    //
    // Each builder takes two anonymous structs: `steps` (subset of declared
    // steps it populates) and `options` (shared deps). Matches TB's pattern
    // at tigerbeetle/build.zig:690-711, 1094-1135. No named SharedDeps type;
    // each builder's signature documents what it needs.
    const exe = build_tiger_web(b, .{ .install = steps.install, .run = steps.run }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = main_options,
        .emit_llvm_ir = emit_llvm_ir,
    });
    build_check(b, .{ .check = steps.check }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = main_options,
    });
    build_replay(b, .{ .install = steps.install, .replay = steps.replay }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = main_options,
    });
    build_sim(b, .{ .test_sim = steps.test_sim, .seeds_build = steps.seeds_build }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = main_options,
    });
    build_sidecar_sim(b, .{
        .test_sidecar = steps.test_sidecar,
        .seeds_build = steps.seeds_build,
    }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = sidecar_sim_options,
    });
    build_memory_snapshot(b, .{ .test_sidecar = steps.test_sidecar }, .{
        .target = target,
        .stdx_module = stdx_module,
        .build_options = project_options,
    });
    build_fuzz(
        b,
        .{
            .install = steps.install,
            .fuzz = steps.fuzz,
            .fuzz_build = steps.fuzz_build,
            .fuzz_sidecar_build = steps.fuzz_sidecar_build,
        },
        .{
            .target = target,
            .optimize = optimize,
            .stdx_module = stdx_module,
            .build_options = main_options,
            .sidecar_build_options = sidecar_sim_options,
            .print_exe = print_exe,
        },
    );
    build_cli(b, .{ .install = steps.install, .cli = steps.cli, .cli_run = steps.cli_run }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .git_commit = git_commit,
        .native_addon_step = native_addon_step,
    });
    build_zig_sidecar(b, .{ .install = steps.install }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
    });
    const scripts_exe = build_scripts(b, .{
        .install = steps.install,
        .scripts = steps.scripts,
    }, .{
        .target = target,
        .stdx_module = stdx_module,
        .build_options = main_options,
    });
    build_scanner(b, .{ .install = steps.install, .scan = steps.scan }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
    });
    build_build_errors(b, .{ .build_errors = steps.build_errors }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
    });

    build_reference(
        b,
        .{ .reference = steps.reference, .docs_check = steps.docs_check, .tidy = steps.tidy },
        .{
            .target = target,
            .optimize = optimize,
            .stdx_module = stdx_module,
            .build_options = main_options,
        },
    );

    // --- Test pipeline ---
    build_unit_tests(b, .{ .unit_test = steps.unit_test }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = main_options,
    });
    build_shop_tests(b, .{ .unit_test = steps.unit_test }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = main_options,
    });
    steps.seeds_build.dependOn(steps.unit_test_build);
    build_unit_test_binary(
        b,
        .{
            .unit_test = steps.unit_test,
            .unit_test_build = steps.unit_test_build,
            .vectors = steps.vectors,
        },
        .{
            .target = target,
            .optimize = optimize,
            .stdx_module = stdx_module,
            .build_options = main_options,
        },
    );
    build_tidy(b, .{ .tidy = steps.tidy }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
    });
    build_integration_tests(b, .{
        .install = steps.install,
        .test_integration = steps.test_integration,
    }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .exe = exe,
    });
    build_project_tests(b, .{
        .install = steps.install,
        .test_project = steps.test_project,
        .test_production = steps.test_production,
    }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = project_options,
    });
    build_adapter_tests(b, .{
        .test_adapter = steps.test_adapter,
        .native_addon = native_addon_step,
    });
    build_rust_tests(b, .{ .test_rust = steps.test_rust });
    build_client_tests(b, .{ .install = steps.install, .test_client = steps.test_client });
    build_ledger(b, .{ .ledger = steps.ledger }, .{
        .stdx_module = stdx_module,
        .build_options = project_options,
        .update = ledger_update,
    });

    // --- CI orchestration (must run after scripts_exe is built) ---
    build_ci(b, .{ .ci = steps.ci }, .{
        .scripts = scripts_exe,
        .zig_exe = b.graph.zig_exe,
    });

    // --- Benchmarks ---
    build_bench(
        b,
        .{ .unit_test = steps.unit_test, .bench = steps.bench },
        .{
            .target = target,
            .optimize = optimize,
            .stdx_module = stdx_module,
            .build_options = main_options,
        },
    );
}

// =====================================================================
// Per-artifact builder functions
//
// TB-shape: each builder takes (b, steps: anonymous struct, options:
// anonymous struct). Mirrors `tigerbeetle/build.zig:690-711, 1094-1135`.
// No named SharedDeps type; each signature documents exactly what it
// needs. `b.step()` calls live in `build()` only, not scattered here.
// Inline `link_sqlite()` / `linkLibC()` per builder — TB doesn't
// centralize C linking either.
// =====================================================================

/// Give a binary its project (`build_project.project_add`), the one
/// `-Dproject` names.
fn project_add(
    b: *std.Build,
    compile: *std.Build.Step.Compile,
    stdx_module: *std.Build.Module,
) void {
    build_project.project_add(b, compile, stdx_module, b.path(project_root(b)));
}

/// The simulations, fuzzers, benchmarks, unit tests and the replay tool
/// are written against the shop's types. With another project compiled
/// in, they are not built: what is built is that project's server.
fn project_is_reference(b: *std.Build) bool {
    return std.mem.eql(u8, project_root(b), project_reference);
}

const project_reference = "examples/ecommerce-zig/project.zig";

/// The TypeScript example's project file, as `tiger-web build` wrote it.
const project_example = "examples/ecommerce-ts/tigerweb/project.generated.zig";

/// The root file of the project to compile in: `-Dproject=`, or the
/// shop. For a project with no Zig code it is the file the scanner
/// wrote; for one with Zig code, its hand-written root.
fn project_root(b: *std.Build) []const u8 {
    const State = struct {
        var path: ?[]const u8 = null;
    };
    if (State.path == null) {
        State.path = b.option(
            []const u8,
            "project",
            "Root file of the project to compile in (default: the shop, " ++
                project_reference ++ ")",
        ) orelse project_reference;
    }
    return State.path.?;
}

/// Main tiger-web binary + populates `install` and `run` steps.
fn build_tiger_web(
    b: *std.Build,
    steps: struct { install: *std.Build.Step, run: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
        emit_llvm_ir: bool,
    },
) *std.Build.Step.Compile {
    const exe = build_project.server_add(b, .{
        .name = "tiger-web",
        .target = options.target,
        .optimize = options.optimize,
        .stdx_module = options.stdx_module,
        .build_options = options.build_options,
        .project_root = b.path(project_root(b)),
    });
    steps.install.dependOn(&b.addInstallArtifact(exe, .{}).step);
    if (options.emit_llvm_ir) {
        steps.install.dependOn(&b.addInstallBinFile(
            exe.getEmittedLlvmIr(),
            "tiger-web.ll",
        ).step);
    }

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(steps.install);
    if (b.args) |args| run_cmd.addArgs(args);
    steps.run.dependOn(&run_cmd.step);

    return exe;
}

/// `check` — compile-only, no link/install. Mirrors TB's build_check
/// (`tigerbeetle/build.zig:597-618`). Wired into `ci -- smoke` for
/// fast-fail compile-break detection.
fn build_check(
    b: *std.Build,
    steps: struct { check: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    const check_exe = build_project.server_add(b, .{
        .name = "tiger-web-check",
        .target = options.target,
        .optimize = options.optimize,
        .stdx_module = options.stdx_module,
        .build_options = options.build_options,
        .project_root = b.path(project_root(b)),
    });
    steps.check.dependOn(&check_exe.step);
}

/// `tiger-replay` binary + populates `install` and `replay` steps.
fn build_replay(
    b: *std.Build,
    steps: struct { install: *std.Build.Step, replay: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    if (!project_is_reference(b)) return;

    const replay_exe = b.addExecutable(.{
        .name = "tiger-replay",
        .root_source_file = b.path("src/replay.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    replay_exe.root_module.addImport("stdx", options.stdx_module);
    project_add(b, replay_exe, options.stdx_module);
    replay_exe.root_module.addOptions("build_options", options.build_options);
    link_sqlite(replay_exe);
    steps.install.dependOn(&b.addInstallArtifact(replay_exe, .{}).step);

    const replay_cmd = b.addRunArtifact(replay_exe);
    replay_cmd.step.dependOn(steps.install);
    if (b.args) |args| replay_cmd.addArgs(args);
    steps.replay.dependOn(&replay_cmd.step);
}

/// Simulation tests + populates `test` step.
fn build_sim(
    b: *std.Build,
    steps: struct { test_sim: *std.Build.Step, seeds_build: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    if (!project_is_reference(b)) return;

    const sim_tests = b.addTest(.{
        .name = "tiger-sim-test",
        .root_source_file = b.path("src/sim.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    sim_tests.root_module.addImport("stdx", options.stdx_module);
    project_add(b, sim_tests, options.stdx_module);
    sim_tests.root_module.addOptions("build_options", options.build_options);
    link_sqlite(sim_tests);
    steps.seeds_build.dependOn(&b.addInstallArtifact(sim_tests, .{}).step);
    const run_sim_tests = b.addRunArtifact(sim_tests);
    run_sim_tests.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    steps.test_sim.dependOn(&run_sim_tests.step);
}

/// Sidecar simulation tests + populates `test-sidecar` step. Uses
/// caller-provided `build_options` because sidecar-sim has its own
/// shape (config_verify always on, two sidecars, two slots).
///
/// Its project is the TypeScript example's: the file `tiger-web build`
/// wrote for it, as a user's server gets it, with one operation given
/// a native handler (`src/sim_sidecar_project.zig`, which says why).
/// Every other operation has none, so the server's ordinary
/// per-operation fork sends its requests to the simulated sidecar. Its schema comes from
/// outside the server, as for any such project: the simulation embeds
/// the example's `schema.sql` and applies it to each database.
fn build_sidecar_sim(
    b: *std.Build,
    steps: struct { test_sidecar: *std.Build.Step, seeds_build: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    if (!project_is_reference(b)) return;

    const sidecar_sim = b.addTest(.{
        .name = "tiger-sim-sidecar-test",
        .root_source_file = b.path("src/sim_sidecar.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    sidecar_sim_project_add(b, sidecar_sim, options.stdx_module);
    sidecar_sim.root_module.addOptions("build_options", options.build_options);
    link_sqlite(sidecar_sim);
    steps.seeds_build.dependOn(&b.addInstallArtifact(sidecar_sim, .{}).step);
    const run_sidecar_sim = b.addRunArtifact(sidecar_sim);
    run_sidecar_sim.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    steps.test_sidecar.dependOn(&run_sidecar_sim.step);
}

/// The memory snapshot (`src/memory_snapshot_test.zig`), under
/// `test-sidecar`. A binary of its own, because its numbers are of the
/// server a project gets: the example's project and production's options,
/// where the simulation has a project, options and IO of its own. The
/// filter leaves out the tests of the files it reaches, which are run by
/// `unit-test`.
fn build_memory_snapshot(
    b: *std.Build,
    steps: struct { test_sidecar: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    const snapshot = b.addTest(.{
        .name = "memory-snapshot",
        .root_source_file = b.path("src/memory_snapshot_test.zig"),
        .target = options.target,
        // Production's: a safety check may be part of a type's size.
        .optimize = .ReleaseSafe,
        .filters = &.{"memory snapshot"},
    });
    snapshot.root_module.addImport("stdx", options.stdx_module);
    snapshot.root_module.addOptions("build_options", options.build_options);
    build_project.project_add(b, snapshot, options.stdx_module, b.path(project_example));
    link_sqlite(snapshot);
    const snapshot_run = b.addRunArtifact(snapshot);
    // `SNAP_UPDATE=1` writes the source file (stdx's Snap).
    snapshot_run.setCwd(b.path("."));
    steps.test_sidecar.dependOn(&snapshot_run.step);
}

/// Give a binary the sidecar simulation's project
/// (`src/sim_sidecar_project.zig`, the TypeScript example's). For the
/// sidecar simulation and for the fuzz binary whose fuzzers drive a
/// server that sends its requests to a sidecar.
fn sidecar_sim_project_add(
    b: *std.Build,
    compile: *std.Build.Step.Compile,
    stdx_module: *std.Build.Module,
) void {
    compile.root_module.addImport("stdx", stdx_module);
    // The example's generated file is a named import of the project's
    // root, which is in `src/` and cannot reach it by path.
    const project = b.createModule(.{
        .root_source_file = b.path("src/sim_sidecar_project.zig"),
    });
    project.addImport("stdx", stdx_module);
    project.addImport("host", compile.root_module);
    project.addAnonymousImport("project_generated", .{
        .root_source_file = b.path("examples/ecommerce-ts/tigerweb/project.generated.zig"),
    });
    compile.root_module.addImport("project", project);
}

/// The fuzz binaries + populates `fuzz`, `fuzz:build` and
/// `fuzz-sidecar:build`. Two binaries from one dispatcher
/// (`src/fuzz_tests.zig`), because a binary has one project:
///   - `tiger-fuzz`: the shop's (`fuzzers.names`);
///   - `tiger-fuzz-sidecar`: the sidecar simulation's, the TypeScript
///     example's (`fuzzers.names_sidecar`). Its requests go to a
///     sidecar, which the shop's never do: a fuzzer of what the server
///     does with a sidecar's answers needs this server. As TigerBeetle
///     builds its VOPR against another state machine
///     (`-Dvopr-state-machine`).
/// `zig build fuzz -- <fuzzer> [seed]` runs the binary that holds the
/// fuzzer; `zig build fuzz -- smoke` runs both, one after the other.
/// `fuzz:build` and `fuzz-sidecar:build` (used by CFO) print the
/// executable's path so CFO can spawn it directly, separating build
/// time from fuzzer runtime.
fn build_fuzz(
    b: *std.Build,
    steps: struct {
        install: *std.Build.Step,
        fuzz: *std.Build.Step,
        fuzz_build: *std.Build.Step,
        fuzz_sidecar_build: *std.Build.Step,
    },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
        sidecar_build_options: *std.Build.Step.Options,
        print_exe: bool,
    },
) void {
    if (!project_is_reference(b)) return;

    const fuzz_exe = b.addExecutable(.{
        .name = "tiger-fuzz",
        .root_source_file = b.path("src/fuzz_tests.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    fuzz_exe.root_module.addImport("stdx", options.stdx_module);
    project_add(b, fuzz_exe, options.stdx_module);
    fuzz_exe.root_module.addOptions("build_options", options.build_options);
    fuzz_exe.root_module.addOptions("fuzz_options", fuzz_options_for(b, false));
    link_sqlite(fuzz_exe);
    // The client's build (`client_markup` fuzzer) reads JavaScript with
    // tree-sitter.
    tree_sitter_link(b, fuzz_exe);
    client_engine_add(b, fuzz_exe);
    steps.install.dependOn(&b.addInstallArtifact(fuzz_exe, .{}).step);

    const fuzz_sidecar_exe = b.addExecutable(.{
        .name = "tiger-fuzz-sidecar",
        .root_source_file = b.path("src/fuzz_tests.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    sidecar_sim_project_add(b, fuzz_sidecar_exe, options.stdx_module);
    fuzz_sidecar_exe.root_module.addOptions("build_options", options.sidecar_build_options);
    fuzz_sidecar_exe.root_module.addOptions("fuzz_options", fuzz_options_for(b, true));
    link_sqlite(fuzz_sidecar_exe);
    steps.install.dependOn(&b.addInstallArtifact(fuzz_sidecar_exe, .{}).step);

    const binaries = fuzz_binaries_for(b.args);
    var fuzz_cmd_previous: ?*std.Build.Step = null;
    for ([_]struct { bool, *std.Build.Step.Compile }{
        .{ binaries.shop, fuzz_exe },
        .{ binaries.sidecar, fuzz_sidecar_exe },
    }) |binary| {
        const runs, const exe = binary;
        if (!runs) continue;
        const fuzz_cmd = b.addRunArtifact(exe);
        fuzz_cmd.step.dependOn(steps.install);
        // One at a time: smoke times each fuzzer.
        if (fuzz_cmd_previous) |previous| fuzz_cmd.step.dependOn(previous);
        if (b.args) |args| fuzz_cmd.addArgs(args);
        steps.fuzz.dependOn(&fuzz_cmd.step);
        fuzz_cmd_previous = &fuzz_cmd.step;
    }

    steps.fuzz_build.dependOn(print_or_install(b, fuzz_exe, options.print_exe));
    steps.fuzz_sidecar_build.dependOn(
        print_or_install(b, fuzz_sidecar_exe, options.print_exe),
    );
}

/// Which fuzz binary `zig build fuzz -- <args>` runs: the one whose
/// registry (`src/fuzzers.zig`) names the fuzzer in the arguments, the
/// shop's when none does (`canary`, or no arguments: its usage error),
/// and both for `smoke`.
fn fuzz_binaries_for(args: ?[]const []const u8) struct { shop: bool, sidecar: bool } {
    const fuzzers = @import("src/fuzzers.zig");
    for (args orelse &.{}) |arg| {
        if (std.mem.eql(u8, arg, "smoke")) return .{ .shop = true, .sidecar = true };
        for (fuzzers.names_sidecar) |name| {
            if (std.mem.eql(u8, arg, name)) return .{ .shop = false, .sidecar = true };
        }
    }
    return .{ .shop = true, .sidecar = false };
}

/// Which of the fuzz binaries `src/fuzz_tests.zig` is compiled as.
fn fuzz_options_for(b: *std.Build, sidecar: bool) *std.Build.Step.Options {
    const fuzz_options = b.addOptions();
    fuzz_options.addOption(bool, "sidecar", sidecar);
    return fuzz_options;
}

/// Project tests scaffold a project with the installed `tiger-web` CLI and
/// run it with the real sidecar. Same shape as
/// `build_integration_tests`, but the binary under test is the CLI a
/// user runs, so the step depends on `install` and uses the installed
/// path rather than one executable's emitted bin.
fn build_project_tests(
    b: *std.Build,
    steps: struct {
        install: *std.Build.Step,
        test_project: *std.Build.Step,
        test_production: *std.Build.Step,
    },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    const project_tests_options = b.addOptions();
    project_tests_options.addOption(
        []const u8,
        "cli_exe",
        b.getInstallPath(cli_install_dir, "tiger-web"),
    );
    // The compiler this build runs with: the CLI under test builds the
    // project's server with it and downloads nothing.
    project_tests_options.addOption([]const u8, "zig_exe", b.graph.zig_exe);

    const project_tests = b.addTest(.{
        .name = "test-project",
        .root_source_file = b.path("src/project_tests.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    project_tests.root_module.addImport("stdx", options.stdx_module);
    project_tests.root_module.addOptions("test_options", project_tests_options);

    const run_project_tests = b.addRunArtifact(project_tests);
    run_project_tests.has_side_effects = true;
    run_project_tests.step.dependOn(steps.install);

    steps.test_project.dependOn(&run_project_tests.step);

    // Whether the simulated server does what the production server does
    // (`src/sim_production.zig`): a binary of its own, because a server
    // is compiled into it, with the example's project and the options
    // the CLI builds its server with. Before the others, not beside
    // them: it takes seconds, and needs a machine that answers.
    const production = b.addTest(.{
        .name = "test-production",
        .root_source_file = b.path("src/sim_production.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .filters = &.{"production and simulation"},
    });
    production.root_module.addImport("stdx", options.stdx_module);
    production.root_module.addOptions("test_options", project_tests_options);
    production.root_module.addOptions("build_options", options.build_options);
    build_project.project_add(b, production, options.stdx_module, b.path(project_example));
    link_sqlite(production);
    const run_production = b.addRunArtifact(production);
    run_production.has_side_effects = true;
    run_production.setCwd(b.path("."));
    run_production.step.dependOn(steps.install);
    run_project_tests.step.dependOn(&run_production.step);
    steps.test_production.dependOn(&run_production.step);
}

/// Where the CLI is installed: `zig-out/dist/tiger-web`. It is the
/// program that is handed out, and it has the same name as the server
/// a project builds, because it passes the server's commands on to it
/// (`cli.zig`, `server_forward`). `zig-out/bin/tiger-web` stays the
/// reference app's server, which the tests, benchmarks and scripts of
/// this repository run.
const cli_install_dir: std.Build.InstallDir = .{ .custom = "dist" };

/// The `tiger-web` CLI + populates the `cli` step. It holds no server:
/// it carries the source a project's server is built from, packed by
/// `src/source_archive.zig`, and drives the compiler
/// (docs/internal/decision-project-compile.md). That is why it is a
/// program of its own and not three more subcommands of `src/main.zig`.
/// It lives at the repository root because it embeds files from
/// packages/ and templates/, and a file can only embed what is at or
/// below its module's root.
fn build_cli(
    b: *std.Build,
    steps: struct {
        install: *std.Build.Step,
        cli: *std.Build.Step,
        cli_run: *std.Build.Step,
    },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        git_commit: [40]u8,
        native_addon_step: *std.Build.Step,
    },
) void {
    // The archive tool runs on the machine that builds, whatever the
    // CLI's target. Optimized: it compresses 10 MB of SQLite.
    const source_archive = b.addExecutable(.{
        .name = "source_archive",
        .root_source_file = b.path("src/source_archive.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const source_archive_run = b.addRunArtifact(source_archive);
    source_archive_run.setCwd(b.path("."));
    const archive = source_archive_run.addOutputFileArg("framework_source.tar.gz");
    const archive_id = source_archive_run.addOutputFileArg("framework_source.id");
    // The tool lists the files it read, so the archive is made again
    // when one of them changes and not otherwise.
    _ = source_archive_run.addDepFileOutputArg("framework_source.d");

    const cli_options = b.addOptions();
    cli_options.addOption([40]u8, "git_commit", options.git_commit);

    const cli_exe = b.addExecutable(.{
        .name = "tiger-web",
        .root_source_file = b.path("cli.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    cli_exe.root_module.addImport("stdx", options.stdx_module);
    cli_exe.root_module.addOptions("build_options", cli_options);
    cli_exe.root_module.addAnonymousImport("framework_source", .{
        .root_source_file = archive,
    });
    cli_exe.root_module.addAnonymousImport("framework_source_id", .{
        .root_source_file = archive_id,
    });

    // For shm_unlink: the CLI removes the shared memory of a server
    // it stopped.
    cli_exe.linkLibC();
    // `tiger-web build` runs the project's schema.sql and migrations in
    // memory (`annotation_migrations.zig`).
    link_sqlite(cli_exe);
    // `tiger-web build` reads the page's JavaScript (`client_js.zig`).
    tree_sitter_link(b, cli_exe);
    client_engine_add(b, cli_exe);

    cli_exe.step.dependOn(options.native_addon_step);
    const cli_install = b.addInstallArtifact(cli_exe, .{
        .dest_dir = .{ .override = cli_install_dir },
    });
    steps.install.dependOn(&cli_install.step);
    // `cli` is the CLI built and installed, and nothing run.
    steps.cli.dependOn(&cli_install.step);

    // `cli-run` runs it with the arguments after `--`; with none, the
    // CLI says which subcommands it has, as it does on a user's machine.
    const cli_cmd = b.addRunArtifact(cli_exe);
    cli_cmd.step.dependOn(steps.install);
    if (b.args) |args| cli_cmd.addArgs(args);
    steps.cli_run.dependOn(&cli_cmd.step);
}

/// `zig-sidecar` benchmark tool — pure-Zig sidecar speaking SHM
/// CALL/RESULT protocol. Used to measure pure IPC overhead in
/// isolation from JS runtime cost. No `build_options` needed (uses
/// only stdx + protocol primitives).
fn build_zig_sidecar(
    b: *std.Build,
    steps: struct { install: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
    },
) void {
    if (!project_is_reference(b)) return;

    const exe = b.addExecutable(.{
        .name = "zig-sidecar",
        .root_source_file = b.path("src/zig_sidecar.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    // Allow imports from the root (protocol.zig, message.zig).
    exe.root_module.addImport("stdx", options.stdx_module);
    project_add(b, exe, options.stdx_module);
    link_sqlite(exe);
    steps.install.dependOn(&b.addInstallArtifact(exe, .{}).step);
}

/// `tiger-scripts` binary + populates `scripts` step. Always Debug —
/// CI orchestration; perf irrelevant. Returned for use by build_ci().
fn build_scripts(
    b: *std.Build,
    steps: struct { install: *std.Build.Step, scripts: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "tiger-scripts",
        .root_source_file = b.path("src/scripts.zig"),
        .target = options.target,
        .optimize = .Debug,
    });
    exe.root_module.addImport("stdx", options.stdx_module);
    exe.root_module.addOptions("build_options", options.build_options);
    steps.install.dependOn(&b.addInstallArtifact(exe, .{}).step);

    const cmd = b.addRunArtifact(exe);
    cmd.step.dependOn(steps.install);
    cmd.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    if (b.args) |args| cmd.addArgs(args);
    steps.scripts.dependOn(&cmd.step);

    return exe;
}

/// `annotation-scanner` binary + populates `scan` step.
fn build_scanner(
    b: *std.Build,
    steps: struct { install: *std.Build.Step, scan: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
    },
) void {
    const exe = b.addExecutable(.{
        .name = "annotation-scanner",
        .root_source_file = b.path("src/annotation_scanner.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    exe.root_module.addImport("stdx", options.stdx_module);
    link_sqlite(exe);
    tree_sitter_link(b, exe);
    client_engine_add(b, exe);
    steps.install.dependOn(&b.addInstallArtifact(exe, .{}).step);

    const cmd = b.addRunArtifact(exe);
    if (b.args) |args| {
        cmd.addArgs(args);
    } else {
        cmd.addArg("examples/ecommerce-zig/handlers/");
    }
    steps.scan.dependOn(&cmd.step);
}

/// The page of the build's errors and their golden file, written from
/// the diagnostics' table and examples (`main` of `src/build_diagnostic_examples.zig`).
/// `ci -- scan` checks both are fresh.
fn build_build_errors(
    b: *std.Build,
    steps: struct { build_errors: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
    },
) void {
    const exe = b.addExecutable(.{
        .name = "build-errors",
        .root_source_file = b.path("src/build_diagnostic_examples.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    exe.root_module.addImport("stdx", options.stdx_module);
    const cmd = b.addRunArtifact(exe);
    cmd.setCwd(b.path("."));
    cmd.has_side_effects = true;
    steps.build_errors.dependOn(&cmd.step);
}

/// tree-sitter's runtime and its JavaScript and TypeScript grammars,
/// compiled into `compile` from the packages `build.zig.zon` pins by
/// hash: the build reads the page's JavaScript with the first
/// (`src/tree_sitter.zig`, `src/client_js.zig`) and a handler file's
/// literals with the second (`src/client_literals.zig`). Zig's
/// package manager fetches each once into its global cache and checks
/// it against the hash; a build with
/// neither the packages in the cache nor a network stops there, naming
/// the URL. Only the CLI and the scan tool (and their tests) link it: a
/// project's server, built on a user's machine from the archive the CLI
/// carries, has no use for it and never fetches it.
///
/// The runtime is the C library as the tree-sitter project publishes it
/// for Rust (crates.io's `tree-sitter`, the same `lib/` as its
/// repository): its repository's archive carries a `build.zig` that Zig
/// 0.14.1 does not compile, and a package's `build.zig` is compiled
/// when it is used; the crate has none. Its one amalgamated file
/// (`src/lib.c`) is compiled with the macros the project's own build
/// gives it. The JavaScript grammar is its release archive: the
/// generated parser and the hand-written scanner. The TypeScript
/// grammar is its crate (its release archive is one Zig 0.14.1 does not
/// unpack): of its two parsers the one for `.ts` files is compiled,
/// since no `.tsx` file is a handler file. Wasm support stays off.
fn tree_sitter_link(b: *std.Build, compile: *std.Build.Step.Compile) void {
    const runtime = b.dependency("tree_sitter", .{});
    const javascript = b.dependency("tree_sitter_javascript", .{});
    compile.addCSourceFile(.{
        .file = runtime.path("src/lib.c"),
        .flags = &.{
            "-std=c11",
            "-D_POSIX_C_SOURCE=200112L",
            "-D_DEFAULT_SOURCE",
            "-D_DARWIN_C_SOURCE",
        },
    });
    compile.addIncludePath(runtime.path("include"));
    compile.addIncludePath(runtime.path("src"));
    compile.addCSourceFiles(.{
        .root = javascript.path("src"),
        .files = &.{ "parser.c", "scanner.c" },
        .flags = &.{"-std=c11"},
    });
    compile.addIncludePath(javascript.path("src"));
    const typescript = b.dependency("tree_sitter_typescript", .{});
    compile.addCSourceFiles(.{
        .root = typescript.path("typescript/src"),
        .files = &.{ "parser.c", "scanner.c" },
        .flags = &.{"-std=c11"},
    });
    compile.linkLibC();
}

/// The browser engine's modules (`packages/client/src/`), for
/// `src/client_engine.zig`, which joins them with a project's table
/// into the one file a browser loads: given to every binary that holds
/// the client's build. A module of its own because they are outside
/// `src/`, and a file embeds only what is under its module's root.
fn client_engine_add(b: *std.Build, compile: *std.Build.Step.Compile) void {
    compile.root_module.addAnonymousImport("kissly_engine_sources", .{
        .root_source_file = b.path("packages/client/kissly_engine_sources.zig"),
    });
}

/// The guide's reference pages, written from the code (`main` of
/// `src/reference.zig`: the command line from the argument structs and
/// their help, the limits from the table beside the constants), and
/// the check of the hand-written pages against the same facts (`main`
/// of `src/docs_check.zig`). `ci -- scan` checks the pages are fresh;
/// `tidy` runs the check, so a commit of documentation alone meets it.
fn build_reference(
    b: *std.Build,
    steps: struct {
        reference: *std.Build.Step,
        docs_check: *std.Build.Step,
        tidy: *std.Build.Step,
    },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    const programs = [_]struct { []const u8, []const u8, *std.Build.Step }{
        .{ "reference", "src/reference.zig", steps.reference },
        .{ "docs-check", "src/docs_check.zig", steps.docs_check },
    };
    for (programs) |program| {
        const name, const root, const step = program;
        const exe = b.addExecutable(.{
            .name = name,
            .root_source_file = b.path(root),
            .target = options.target,
            .optimize = options.optimize,
        });
        exe.root_module.addImport("stdx", options.stdx_module);
        exe.root_module.addOptions("build_options", options.build_options);
        const cmd = b.addRunArtifact(exe);
        cmd.setCwd(b.path("."));
        cmd.has_side_effects = true;
        step.dependOn(&cmd.step);
    }
    steps.tidy.dependOn(steps.docs_check);
}

/// Aggregate per-module unit tests, wired into the `unit-test` step.
/// Three categories: pure (no system deps), libc-only (sockets etc.,
/// Linux-only), libc+sqlite (storage/state-machine).
///
/// The per-file shape (one `b.addTest()` per module) is deliberate —
/// runs alongside `tiger-unit-test` (the kcov-attachable aggregator
/// binary, see build_unit_test_binary). Per-file gives faster
/// feedback for `zig build unit-test`; aggregator gives a single
/// install-only artifact that kcov can attach to. TB has only the
/// aggregator because they don't have separate kcov-vs-fast-iteration
/// requirements; we have both.
fn build_unit_tests(
    b: *std.Build,
    steps: struct { unit_test: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    // Pure modules — no libc, no sqlite.
    add_module_tests(b, steps.unit_test, options, .pure, &.{
        "src/framework/message_pool.zig",
        "src/framework/multiversion.zig",
        "src/build_diagnostic.zig",
        "src/build_diagnostic_examples.zig",
        "src/client_html.zig",
        "src/reference.zig",
        "src/docs_check.zig",
        "src/framework/limits.zig",
    });

    // The build's reading of the page's JavaScript and of a handler
    // file's literals: tree-sitter, in C.
    // The scan runs the client's checks (`annotation_client.zig`), so
    // every file that reaches the scanner links it.
    add_module_tests(b, steps.unit_test, options, .tree_sitter, &.{
        "src/annotation_scanner.zig",
        "src/annotation_scanner_test.zig",
        "src/annotation_scanner_worker_test.zig",
        "src/annotation_body_checks.zig",
        "src/annotation_handle_checks.zig",
        "src/annotation_handle_checks_test.zig",
        "src/annotation_render_checks.zig",
        "src/annotation_render_checks_test.zig",
        "src/annotation_get_writes.zig",
        "src/annotation_sql.zig",
        "src/annotation_binding.zig",
        "src/annotation_binding_test.zig",
        "src/annotation_client.zig",
        "src/tree_sitter.zig",
        "src/client_literals.zig",
        "src/client_closure.zig",
        "src/client_markup.zig",
        "src/client_js.zig",
        "src/client_build.zig",
        "src/client_build_test.zig",
        "src/client_build_audit_test.zig",
        "src/client_build_cases_test.zig",
        "src/client_build_review_test.zig",
    });

    // Framework modules — no sqlite, no libc.
    add_module_tests(b, steps.unit_test, options, .pure, &.{
        "src/framework/http.zig",
        "src/framework/marks.zig",
        "src/framework/time.zig",
        "src/framework/auth.zig",
        "src/framework/checksum.zig",
        "src/framework/parse.zig",
    });

    // libc-only modules (Linux-only: io/linux.zig, message_bus.zig,
    // worker_dispatch.zig, worker_integration_test.zig).
    if (options.target.result.os.tag == .linux) {
        add_module_tests(b, steps.unit_test, options, .libc, &.{
            "src/framework/message_bus.zig",
            "src/framework/io/linux.zig",
            "src/framework/worker_dispatch.zig",
        });
    }

    // Rule H, the hand-off of both regions, on threads under
    // ThreadSanitizer (`src/handoff_tsan_test.zig`): the real server
    // and process sides, with a report failing the step. Linux, where
    // CI runs it on x86-64 and aarch64 (an aarch64 kernel with more than
    // 28 bits of mmap randomness must be lowered first:
    // .github/workflows/ci.yml). Its filter keeps the tests of the
    // files it imports to their own roots.
    if (options.target.result.os.tag == .linux) {
        const handoff = b.addTest(.{
            .root_source_file = b.path("src/handoff_tsan_test.zig"),
            .target = options.target,
            .optimize = options.optimize,
            .filters = &.{"rule H on threads"},
        });
        handoff.root_module.addImport("stdx", options.stdx_module);
        handoff.root_module.addOptions("build_options", options.build_options);
        handoff.root_module.sanitize_thread = true;
        handoff.linkLibC();
        steps.unit_test.dependOn(&b.addRunArtifact(handoff).step);
    }

    // The IO layer and TigerBeetle's tests of the per-OS implementation
    // under it (`io/test.zig`), on every platform we run on; and the
    // supervisor, whose process calls are libc's (`waitid`).
    add_module_tests(b, steps.unit_test, options, .libc, &.{
        "src/framework/io.zig",
        "src/framework/supervisor.zig",
    });

    // Every file that reaches a project (the app binding, storage,
    // the state machine, tracing, the write-ahead log's tests, the
    // shop's own files) is tested in the aggregated binary
    // (`build_unit_test_binary`), once, not as a root of its own: a
    // project is one module and those files are compiled against it
    // (docs/internal/decision-project-compile.md).

    // Shell + scripts tests (pure — no libc, no sqlite).
    add_module_tests(b, steps.unit_test, options, .pure, &.{
        "src/shell.zig",
        "src/scripts.zig",
    });
}

/// Helper: add a batch of unit tests sharing a single linkage profile.
/// Used by `build_unit_tests` to deduplicate the per-module loop body.
/// Each test is a separate `b.addTest()` artifact with its own
/// `addRunArtifact` step, all attached to `unit_test_step`.
fn add_module_tests(
    b: *std.Build,
    unit_test_step: *std.Build.Step,
    options: anytype,
    linkage: enum { pure, libc, sqlite, tree_sitter },
    modules: []const []const u8,
) void {
    for (modules) |mod| {
        const t = b.addTest(.{
            .root_source_file = b.path(mod),
            .target = options.target,
            .optimize = options.optimize,
        });
        t.root_module.addImport("stdx", options.stdx_module);
        t.root_module.addOptions("build_options", options.build_options);
        switch (linkage) {
            .pure => {},
            .libc => t.linkLibC(),
            .sqlite => link_sqlite(t),
            .tree_sitter => {
                link_sqlite(t);
                tree_sitter_link(b, t);
                client_engine_add(b, t);
            },
        }
        const run = b.addRunArtifact(t);
        run.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
        unit_test_step.dependOn(&run.step);
    }
}

/// Produces `zig-out/bin/tiger-unit-test`, the kcov-attachable
/// aggregated test binary, plus `tiger-stdx-test` (separate target
/// because stdx is wired as a module — can't be imported via both
/// module and direct path). Mirrors TigerBeetle's `test:unit:build`
/// pattern at `tigerbeetle/build.zig:895-918`.
/// The shop's own tests (its types, its schema, the vectors it writes
/// for the TypeScript tests). Only a root module's tests run, so here
/// the shop is the root and the server (`src/main.zig`) is the module
/// it is compiled against: the server's build, the other way round.
fn build_shop_tests(
    b: *std.Build,
    steps: struct { unit_test: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    if (!project_is_reference(b)) return;

    const shop_tests = b.addTest(.{
        .name = "shop-test",
        .root_source_file = b.path(project_reference),
        .target = options.target,
        .optimize = options.optimize,
    });
    const host = b.createModule(.{ .root_source_file = b.path("src/main.zig") });
    host.addImport("stdx", options.stdx_module);
    host.addImport("project", shop_tests.root_module);
    host.addOptions("build_options", options.build_options);
    host.addIncludePath(b.path("src/vendor/sqlite3"));
    shop_tests.root_module.addImport("stdx", options.stdx_module);
    shop_tests.root_module.addImport("host", host);
    link_sqlite(shop_tests);
    steps.unit_test.dependOn(&b.addRunArtifact(shop_tests).step);
}

fn build_unit_test_binary(
    b: *std.Build,
    steps: struct {
        unit_test: *std.Build.Step,
        unit_test_build: *std.Build.Step,
        vectors: *std.Build.Step,
    },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    if (!project_is_reference(b)) return;

    const unit_test_binary = unit_test_binary_add(b, options, &.{});
    steps.unit_test_build.dependOn(&b.addInstallArtifact(unit_test_binary, .{}).step);

    const run_unit_test_binary = b.addRunArtifact(unit_test_binary);
    run_unit_test_binary.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    steps.unit_test.dependOn(&run_unit_test_binary.step);

    // The cross-language vectors (`packages/vectors/`, `framework/vectors.zig`):
    // the tests that generate them, and only those (every one has
    // "vector" in its name but the shm layout's), run so that each
    // writes its file again. `ci -- scan` then compares the files with
    // the tree, as it does the scanner's output. The shop's two
    // (`enums.json`, `registry_checksum.json`) are its own tests'.
    const vectors_binary = unit_test_binary_add(b, options, &.{
        "vector",
        "shm_layout.json is generated",
    });
    const run_vectors = b.addRunArtifact(vectors_binary);
    run_vectors.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    run_vectors.setEnvironmentVariable("TIGER_WEB_VECTORS_WRITE", "1");
    run_vectors.setCwd(b.path("."));
    run_vectors.has_side_effects = true;
    steps.vectors.dependOn(&run_vectors.step);

    // stdx tests as a separate target. Mirrors TigerBeetle's
    // `test-stdx` at `tigerbeetle/build.zig:895-903`: separate
    // `b.addTest`, separate install artifact, separate run artifact,
    // both wired into the unit-test pipeline.
    const stdx_test_binary = b.addTest(.{
        .name = "tiger-stdx-test",
        .root_source_file = b.path("src/framework/stdx/stdx.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    steps.unit_test_build.dependOn(&b.addInstallArtifact(stdx_test_binary, .{}).step);
    const run_stdx_tests = b.addRunArtifact(stdx_test_binary);
    run_stdx_tests.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    steps.unit_test.dependOn(&run_stdx_tests.step);
}

/// The aggregated unit-test binary (`src/tiger_unit_tests.zig`), with
/// the tests whose names hold one of `filters`, or every test.
fn unit_test_binary_add(
    b: *std.Build,
    options: anytype,
    filters: []const []const u8,
) *std.Build.Step.Compile {
    const unit_test_binary = b.addTest(.{
        .name = if (filters.len == 0) "tiger-unit-test" else "tiger-vectors-test",
        .root_source_file = b.path("src/tiger_unit_tests.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .filters = filters,
    });
    unit_test_binary.root_module.addImport("stdx", options.stdx_module);
    project_add(b, unit_test_binary, options.stdx_module);
    unit_test_binary.root_module.addOptions("build_options", options.build_options);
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
    tree_sitter_link(b, unit_test_binary);
    client_engine_add(b, unit_test_binary);
    return unit_test_binary;
}

/// `tidy` — discipline-as-tests. Sole mechanical-discipline checker
/// (TB src/tidy.zig port). Subsumes the prior trio of ad-hoc
/// scanners (style_check / bench_check / metrics / coverage). Wired
/// into `ci -- smoke` so every push runs the full tidy gate.
fn build_tidy(
    b: *std.Build,
    steps: struct { tidy: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
    },
) void {
    const tidy_tests = b.addTest(.{
        .name = "tiger-tidy-test",
        .root_source_file = b.path("src/tidy.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    tidy_tests.root_module.addImport("stdx", options.stdx_module);
    const run_tidy_tests = b.addRunArtifact(tidy_tests);
    steps.tidy.dependOn(&run_tidy_tests.step);
}

/// TB-shape integration tests that spawn the pre-built tiger-web
/// binary and assert CLI/binary-shape properties (boots, listens,
/// serves, exits clean). Mirrors `tigerbeetle/src/integration_tests.zig`
/// + `tigerbeetle/build.zig:991-1018`.
///
/// The test binary itself contains no tiger-web code; it spawns
/// `./tiger-web`. Handler-pipeline coverage does NOT live here —
/// that belongs in `src/sim.zig` and `src/state_machine_tests.zig`.
fn build_integration_tests(
    b: *std.Build,
    steps: struct {
        install: *std.Build.Step,
        test_integration: *std.Build.Step,
    },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        exe: *std.Build.Step.Compile,
    },
) void {
    const integration_tests_options = b.addOptions();
    integration_tests_options.addOptionPath("tiger_web_exe", options.exe.getEmittedBin());

    const integration_tests = b.addTest(.{
        .name = "test-integration",
        .root_source_file = b.path("src/integration_tests.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    integration_tests.root_module.addImport("stdx", options.stdx_module);
    integration_tests.root_module.addOptions("test_options", integration_tests_options);

    const run_integration_tests = b.addRunArtifact(integration_tests);
    run_integration_tests.has_side_effects = true;
    run_integration_tests.step.dependOn(steps.install);

    steps.test_integration.dependOn(&run_integration_tests.step);
}

/// Cross-language adapter tests. Protocol vectors + round-trip tests
/// validate TS serde against committed binary vectors.
///
/// They run on the tsx the repository's lockfile installed (`npm ci` at
/// the root; CI's test job does it first). `npx --no` never fetches a
/// package: without that install it fails, saying tsx is missing,
/// where `npx -y` would run whatever tsx the registry served that day.
fn build_adapter_tests(
    b: *std.Build,
    steps: struct { test_adapter: *std.Build.Step, native_addon: *std.Build.Step },
) void {
    for ([_][]const u8{
        "packages/ts/test/routing_test.ts",
        "packages/ts/test/query_param_vectors_test.ts",
        "packages/ts/test/protocol_test.ts",
        "packages/ts/test/route_request_test.ts",
        "packages/ts/test/random_test.ts",
        "packages/ts/test/ambient_test.ts",
        "packages/ts/test/assert_test.ts",
        "packages/ts/test/items_test.ts",
        "packages/ts/test/prefetch_capture_test.ts",
        "packages/ts/test/worker_test.ts",
        "packages/ts/test/worker_result_vectors_test.ts",
        "packages/ts/test/action_test.ts",
        "packages/ts/test/serde_params_test.ts",
        "packages/ts/test/rows_test.ts",
        "packages/ts/test/round_trip_test.ts",
        "packages/ts/test/fuzz_test.ts",
        "packages/ts/test/replay_test.ts",
        "packages/ts/test/fingerprint_test.ts",
        "packages/ts/test/load_failure_test.ts",
        "packages/ts/test/import_resolution_test.ts",
        "packages/ts/test/binding_test.ts",
    }) |test_file| {
        const cmd = b.addSystemCommand(&.{ "npx", "--no", "--", "tsx", test_file });
        steps.test_adapter.dependOn(&cmd.step);
    }

    // The native code, built from its source by this build: a prebuilt
    // one would be testing whatever was compiled last. The request
    // region's poll, and the worker region's calls with the worker host
    // over them (both regions are read through it alone, rule H).
    for ([_][]const u8{
        "packages/ts/test/shm_poll_test.ts",
        "packages/ts/test/worker_slot_test.ts",
        "packages/ts/test/worker_host_test.ts",
    }) |test_file| {
        const native = b.addSystemCommand(&.{ "npx", "--no", "--", "tsx", test_file });
        native.step.dependOn(steps.native_addon);
        steps.test_adapter.dependOn(&native.step);
    }

    // The sidecar itself, on a region this test makes: the limits a
    // handler can meet. It loads the same native poll.
    const limits = b.addSystemCommand(&.{
        "npx", "--no", "--", "tsx", "packages/ts/test/sidecar_limits_test.ts",
    });
    limits.step.dependOn(steps.native_addon);
    steps.test_adapter.dependOn(&limits.step);
}

/// The Rust SDK (`packages/rust/kissly/`): on the toolchain
/// `packages/rust/rust-toolchain.toml` pins, refusing any other,
/// `cargo fmt --check`, clippy with every warning an error, and its tests,
/// offline and locked (`src/scripts/test_rust.sh`). Its vector tests read
/// the committed `packages/vectors/`; their freshness is `ci -- scan`'s.
fn build_rust_tests(b: *std.Build, steps: struct { test_rust: *std.Build.Step }) void {
    const run = b.addSystemCommand(&.{ "bash", "src/scripts/test_rust.sh" });
    run.setName("test_rust.sh");
    run.has_side_effects = true;
    steps.test_rust.dependOn(&run.step);
}

/// The browser engine (packages/client/): the server's answers against
/// its reader and the stand-in, by the vectors the server writes; its arrival rules against a
/// model, from a random seed the test prints (`node
/// packages/client/test/model_test.js <seed>` runs it again), the same
/// rules searched exhaustively under small bounds, then the
/// engine in a real headless Chromium against the stand-in server, then
/// the same checks in a headless Firefox. One after the other: two
/// browsers at once are slower than a check's wait. A browser that is
/// not found is a failure, never a skip (docs/plans/client-travel.md,
/// step 3). Plain node: the model and the browser tests import no package.
///
/// Then the pages the client's build accepts, read by parse5
/// (packages/client/test/pages_test.js): the `client_page` fuzzer of
/// the installed `tiger-fuzz` writes them, from a seed the test prints.
/// parse5 is that test's alone, from the root's node_modules (`npm ci`).
fn build_client_tests(
    b: *std.Build,
    steps: struct { install: *std.Build.Step, test_client: *std.Build.Step },
) void {
    const model = b.addSystemCommand(&.{ "node", "packages/client/test/model_test.js" });
    model.setName("client model");
    model.has_side_effects = true;
    // The server's answers, by the vectors it writes
    // (packages/vectors/answer_vectors.json): the engine reads them, and
    // the stand-in writes the same bytes.
    const vectors = b.addSystemCommand(&.{ "node", "packages/client/test/vectors_test.js" });
    vectors.setName("client answer vectors");
    vectors.has_side_effects = true;
    model.step.dependOn(&vectors.step);
    // Every order of arrival of a small world, searched (bounds at the
    // file's end; about five seconds).
    const explore = b.addSystemCommand(&.{ "node", "packages/client/test/explore_test.js" });
    explore.setName("client explore");
    explore.has_side_effects = true;
    explore.step.dependOn(&model.step);
    // The reader of events, its input cut at every place.
    const wire = b.addSystemCommand(&.{ "node", "packages/client/test/wire_test.js" });
    wire.setName("client wire");
    wire.has_side_effects = true;
    wire.step.dependOn(&explore.step);
    const chromium = b.addSystemCommand(&.{ "node", "packages/client/test/browser_test.js" });
    chromium.setName("client browser: chromium");
    chromium.has_side_effects = true;
    chromium.step.dependOn(&wire.step);
    const firefox = b.addSystemCommand(&.{
        "node", "packages/client/test/browser_test.js", "--browser=firefox",
    });
    firefox.setName("client browser: firefox");
    firefox.has_side_effects = true;
    firefox.step.dependOn(&chromium.step);
    steps.test_client.dependOn(&firefox.step);
    // The fuzz binaries are the reference project's (`build_fuzz`).
    if (!project_is_reference(b)) return;

    const pages = b.addSystemCommand(&.{
        "node",
        "packages/client/test/pages_test.js",
        b.getInstallPath(.bin, "tiger-fuzz"),
    });
    pages.setName("client pages");
    pages.has_side_effects = true;
    pages.step.dependOn(steps.install);
    pages.step.dependOn(&firefox.step);
    steps.test_client.dependOn(&pages.step);
}

/// CI pipeline — ported from TigerBeetle's build.zig build_ci pattern.
/// Invokes build steps as subprocesses so each has its own exit code.
/// `ledger`: the TypeScript example's server compiled for production,
/// its large writes of a fixed size read out of the compiler's output
/// (`src/copyhound.zig`) and compared with the committed list
/// (`src/write_ledger.zig`, which says why). ReleaseSafe, because the
/// fill of an `undefined` local is only there. One target whatever the
/// machine, because the sizes and the inlining are the target's: there
/// is one ledger. Only the IR is asked for, so no machine code is made.
fn build_ledger(
    b: *std.Build,
    steps: struct { ledger: *std.Build.Step },
    options: struct {
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
        update: bool,
    },
) void {
    const server = build_project.server_add(b, .{
        .name = "tiger-web",
        .target = build_project.resolve_target(b, "x86_64-linux", .baseline) catch
            @panic("unsupported target: see the error above"),
        .optimize = .ReleaseSafe,
        .stdx_module = options.stdx_module,
        .build_options = options.build_options,
        .project_root = b.path(project_example),
    });
    const copyhound = b.addExecutable(.{
        .name = "copyhound",
        .root_source_file = b.path("src/copyhound.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    copyhound.root_module.addImport("stdx", options.stdx_module);
    const copyhound_run = b.addRunArtifact(copyhound);
    // Under a page is not worth a reason (`src/write_ledger.zig`).
    copyhound_run.addArgs(&.{ "writes", "--bytes=4096" });
    copyhound_run.setStdIn(.{ .lazy_path = server.getEmittedLlvmIr() });

    const ledger = b.addExecutable(.{
        .name = "write-ledger",
        .root_source_file = b.path("src/write_ledger.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    ledger.root_module.addImport("stdx", options.stdx_module);
    const ledger_run = b.addRunArtifact(ledger);
    ledger_run.setCwd(b.path("."));
    ledger_run.has_side_effects = true;
    ledger_run.addPrefixedFileArg("--writes=", copyhound_run.captureStdOut());
    ledger_run.addArg("--ledger=src/write_ledger.txt");
    if (options.update) ledger_run.addArg("--update");
    steps.ledger.dependOn(&ledger_run.step);
}

fn build_ci(
    b: *std.Build,
    steps: struct { ci: *std.Build.Step },
    options: struct {
        scripts: *std.Build.Step.Compile,
        zig_exe: []const u8,
    },
) void {
    const step_ci = steps.ci;

    const CIMode = enum {
        smoke, // Fast-fail: fmt + compile-check + scripts --help. Mirrors TB.
        @"test", // Main test suite: scan, unit tests, sim tests, fuzz smoke.
        fuzz, // Fuzz smoke + commit-SHA seeded fuzz run.
        clients, // Example project tests (adapter + integration), the browser engine.
        // The canonical scan and its freshness check, alone: part of
        // `test`, and run by `src/scripts/gates.sh`, which runs the
        // rest of `test` gate by gate.
        scan,
        default, // smoke + test + clients.
        all,
    };

    const mode: CIMode = if (b.args) |args| mode: {
        if (args.len != 1) {
            const usage = "ci: expected 1 argument (smoke|test|fuzz|clients|scan)";
            step_ci.dependOn(&b.addFail(usage).step);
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
        // The same server compiled for a project with no Zig code: the
        // TypeScript example's own project file. Proves the framework
        // knows no particular project.
        build_ci_step(b, step_ci, &.{
            "check",
            "-Dproject=examples/ecommerce-ts/tigerweb/project.generated.zig",
        });
        build_ci_step(b, step_ci, &.{"tidy"});
        build_ci_script(b, step_ci, options.scripts, &.{"--help"}, options.zig_exe);
    }

    if (default or mode == .@"test" or mode == .scan) {
        // Scan annotations — regenerate what the scanner writes for the
        // reference app: its project file and manifest. `--registry-check`:
        // a new operation must arrive as a committed registry change.
        // (The TypeScript example's files, which the sidecar simulation
        // is built from, are regenerated and compared by `ci.zig` after
        // the example's own build.)
        // A command of its own rather than `build_ci_step`, so that the
        // freshness check below can be ordered after it.
        const scan = b.addSystemCommand(&.{
            b.graph.zig_exe,
            "build",
            "scan",
            "--",
            "examples/ecommerce-zig/handlers/",
            "--project-zig=examples/ecommerce-zig/generated/project.generated.zig",
            "--manifest=examples/ecommerce-zig/generated/manifest.json",
            "--registry=examples/ecommerce-zig/generated/operations.json",
            "--schema=examples/ecommerce-zig/storage",
            "--registry-check",
        });
        scan.setName("scan examples/ecommerce-zig/handlers/");
        scan.has_side_effects = true;
        step_ci.dependOn(&scan.step);
        // Freshness check — committed codegen outputs must match the scanner.
        // The manifest no longer embeds source line numbers (they polluted
        // the diff on every unrelated handler edit), so it is stable under
        // handler-body edits and can be freshness-checked like the rest.
        // A manual scan that clobbers a generated file from a
        // non-canonical source dir fails CI loudly.
        const freshness = b.addSystemCommand(&.{
            "git",
            "diff",
            "--exit-code",
            "examples/ecommerce-zig/generated/project.generated.zig",
            "examples/ecommerce-zig/generated/manifest.json",
            "examples/ecommerce-zig/generated/operations.json",
            "examples/ecommerce-zig/generated/schema",
        });
        freshness.setName("freshness check: generated/");
        // The scan writes the files the diff reads: in order, not side
        // by side.
        freshness.step.dependOn(&scan.step);
        step_ci.dependOn(&freshness.step);

        // The guide's page of the build's errors and their golden
        // file, written from the diagnostics' table: what is committed
        // must be what the table writes.
        const build_errors = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "build-errors" });
        build_errors.setName("build-errors");
        build_errors.has_side_effects = true;
        const build_errors_freshness = b.addSystemCommand(&.{
            "git",
            "diff",
            "--exit-code",
            "docs/guide/build-errors.md",
            "src/testdata/build_diagnostics.txt",
        });
        build_errors_freshness.setName("freshness check: build errors");
        build_errors_freshness.step.dependOn(&build_errors.step);
        step_ci.dependOn(&build_errors_freshness.step);

        // The guide's reference pages, written from the argument
        // structs, their help and the limits' table: the same rule.
        const reference = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "reference" });
        reference.setName("reference");
        reference.has_side_effects = true;
        const reference_freshness = b.addSystemCommand(&.{
            "git",
            "diff",
            "--exit-code",
            "docs/guide/reference-cli.md",
            "docs/guide/reference-limits.md",
        });
        reference_freshness.setName("freshness check: reference pages");
        reference_freshness.step.dependOn(&reference.step);
        step_ci.dependOn(&reference_freshness.step);

        // The cross-language vectors, written again by the tests that
        // generate them (`zig build vectors`): what is committed must be
        // what they write, as for the scanner's output. The tests fail
        // on a stale file too, but only this names every file that is.
        // The Rust SDK's constants are written by the same run
        // (`framework/rust_constants.zig`).
        const vectors = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "vectors" });
        vectors.setName("vectors");
        vectors.has_side_effects = true;
        const vectors_freshness = b.addSystemCommand(&.{
            "git",
            "diff",
            "--exit-code",
            "packages/vectors",
            "packages/rust/kissly/src/protocol_generated.rs",
        });
        vectors_freshness.setName("freshness check: packages/vectors, protocol_generated.rs");
        vectors_freshness.step.dependOn(&vectors.step);
        step_ci.dependOn(&vectors_freshness.step);
    }

    if (default or mode == .@"test") {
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
        // The sidecar simulation: the server against a simulated
        // sidecar, built from the TypeScript example's project. A
        // compile error in it stayed on main for five days while CI
        // did not run it (docs/plans/todo.md, 2026-12-22).
        build_ci_step(b, step_ci, &.{"test-sidecar"});
        // Cross-language adapter tests (Level 1: binary protocol boundary).
        // Must run after unit-test which generates the binary vectors.
        build_ci_step(b, step_ci, &.{"test-adapter"});
        // Fuzz smoke — Linux-only for now (replay fuzzer has macOS file IO issues).
        // Fuzz smoke — all fuzzers use SimIO/FuzzIO, no platform-specific syscalls.
        build_ci_step(b, step_ci, &.{ "fuzz", "--", "smoke" });
        // Scripts help (verifies scripts compile).
        build_ci_script(b, step_ci, options.scripts, &.{"--help"}, options.zig_exe);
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
        // ci.zig builds the CLI + symlinks it before running examples.
        build_ci_script(b, step_ci, options.scripts, &.{"ci"}, options.zig_exe);
        // A new user's path end to end: scaffold, compile the project's
        // own server, run it with the real sidecar.
        build_ci_step(b, step_ci, &.{"test-project"});
        // The browser engine, in the Chrome and the Firefox GitHub's
        // Ubuntu runner has, and the pages the client's build accepts,
        // read by parse5.
        build_ci_step(b, step_ci, &.{"test-client"});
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
fn build_bench(
    b: *std.Build,
    steps: struct {
        unit_test: *std.Build.Step,
        bench: *std.Build.Step,
    },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    if (!project_is_reference(b)) return;

    const bench_sources = [_][]const u8{
        "src/state_machine_benchmark.zig",
        "src/aegis_checksum_benchmark.zig",
        "src/crc_frame_benchmark.zig",
        "src/hmac_session_benchmark.zig",
        "src/wal_parse_benchmark.zig",
        "src/route_match_benchmark.zig",
    };

    const bench_smoke_options = b.addOptions();
    bench_smoke_options.addOption(bool, "benchmark", false);

    const bench_real_options = b.addOptions();
    bench_real_options.addOption(bool, "benchmark", true);

    for (bench_sources) |src| {
        const bench_smoke = b.addTest(.{
            .root_source_file = b.path(src),
            .target = options.target,
            .optimize = options.optimize,
        });
        bench_smoke.root_module.addImport("stdx", options.stdx_module);
        project_add(b, bench_smoke, options.stdx_module);
        bench_smoke.root_module.addOptions("build_options", options.build_options);
        bench_smoke.root_module.addOptions("test_options", bench_smoke_options);
        link_sqlite(bench_smoke);
        const run_bench_smoke = b.addRunArtifact(bench_smoke);
        run_bench_smoke.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
        steps.unit_test.dependOn(&run_bench_smoke.step);

        const bench_real = b.addTest(.{
            .root_source_file = b.path(src),
            .target = options.target,
            .optimize = options.optimize,
        });
        bench_real.root_module.addImport("stdx", options.stdx_module);
        project_add(b, bench_real, options.stdx_module);
        bench_real.root_module.addOptions("build_options", options.build_options);
        bench_real.root_module.addOptions("test_options", bench_real_options);
        link_sqlite(bench_real);
        const bench_run = b.addRunArtifact(bench_real);
        bench_run.has_side_effects = true;
        steps.bench.dependOn(&bench_run.step);
    }
}
