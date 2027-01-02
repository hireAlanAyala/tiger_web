const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

/// What every server build shares, and the build file a user's machine
/// runs for their own project. The pinned-compiler check is in there,
/// so it holds for both.
const build_actions = @import("build_actions.zig");
const build_project = @import("build_project.zig");
const link_sqlite = build_project.sqlite_link;
const Part = @import("src/dte/stdx/part.zig").Part;

/// How rule H's tests under ThreadSanitizer are built
/// (`src/handoff_tsan_test.zig`): as they are, or with the one load that
/// orders an answer (`done`) or a QUERY (`turn`) before the server's read
/// of it made relaxed, to show that the tests can fail. The server's code
/// takes no weaker load in any other program: it does not compile
/// (`SharedMemoryBusType`, `WorkerDispatchOrderedType`).
const HandoffControl = enum { none, done_relaxed, turn_relaxed };

/// Platforms for cross-compiling the SHM native addon.
/// Matches TigerBeetle's Platform enum pattern (build.zig line 1328).
/// Linux only: a handlers' process is one of a Linux server's
/// (docs/guide/build-dev-deploy.md, "On Windows or a Mac").
const NativePlatform = enum {
    @"aarch64-linux",
    @"x86_64-linux",

    const all: []const NativePlatform = std.enums.values(NativePlatform);

    /// The target the addon is compiled for. The tag names the directory
    /// the addon is installed to and looked up by (`${arch}-${platform}`
    /// in sidecar.ts, `native_platform` in cli.zig); the Linux targets
    /// name the ABI, as TigerBeetle's `Platform` does for its Node client
    /// (`x86_64-linux-gnu.2.27`). A bare `x86_64-linux` resolves to musl,
    /// whose dynamic libc is `libc.so`: the addon then needed `libc.so`,
    /// which glibc systems do not have as a shared object (on Arch it is
    /// a linker script, and `dlopen` refuses it). It was renamed after
    /// the link with `patchelf` (f33a8ed), a tool the build then needed
    /// on every host. Linked against glibc 2.27, the addon needs
    /// `libc.so.6` and nothing renames it.
    fn target(platform: NativePlatform) []const u8 {
        return switch (platform) {
            .@"aarch64-linux" => "aarch64-linux-gnu.2.27",
            .@"x86_64-linux" => "x86_64-linux-gnu.2.27",
        };
    }

    fn target_resolved(platform: NativePlatform, b: *std.Build) std.Build.ResolvedTarget {
        const query = std.Target.Query.parse(.{
            .arch_os_abi = platform.target(),
        }) catch unreachable;
        const resolved = b.resolveTargetQuery(query);
        assert(resolved.result.os.tag == .linux);
        assert(resolved.result.abi == .gnu);
        return resolved;
    }
};

/// Cross-compile the SHM native addon (shm.c, markup.zig) for all platforms.
/// Matches TigerBeetle's build_node_client pattern:
/// - addLibrary(.dynamic) per platform
/// - vendored node-api-headers
/// - linker_allow_shlib_undefined = true
/// - output to packages/ts/native/dist/{platform}/shm.node
///
/// The core (`src/sidecar_core.zig`) is compiled for each platform beside
/// its addon and linked into it: the file Node loads holds the core, and
/// is made from this tree's source wherever it is made.
fn build_native_addon(
    b: *std.Build,
    options: struct {
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) *std.Build.Step {
    const step = b.step("native-addon", "Cross-compile shm.node for all platforms");

    for (NativePlatform.all) |platform| {
        const resolved_target = platform.target_resolved(b);

        // As `build_core` makes it: always with its checks, which stop a
        // process whose server broke the protocol.
        const core = b.addStaticLibrary(.{
            .name = "sidecar_core",
            .root_source_file = b.path("src/sidecar_core.zig"),
            .target = resolved_target,
            .optimize = .ReleaseSafe,
            .pic = true,
            // Its failures are said in its own words, which name no file.
            .strip = true,
        });
        core.root_module.addImport("stdx", options.stdx_module);
        core.root_module.addOptions("build_options", options.build_options);
        // The addon has a C library, and takes `memcpy` from it. The
        // compiler's support code is one object: brought in for anything
        // (the stack probe), it would bring its own `memcpy`, a slow one,
        // and that one would be used.
        core.bundle_compiler_rt = false;
        core.root_module.stack_check = false;

        const lib = b.addLibrary(.{
            .name = "shm",
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/ts/native/markup.zig"),
                .target = resolved_target,
                .optimize = .ReleaseFast,
                // Its debugging data named the folder it was built in, and
                // goes into every project; Node reads none of it.
                .strip = true,
            }),
        });

        lib.root_module.addAnonymousImport("control_bytes", .{
            .root_source_file = b.path("src/dte/control_bytes.zig"),
        });
        lib.root_module.addCSourceFile(.{
            .file = b.path("packages/ts/native/shm.c"),
            // On ARM, clang calls out of line for an atomic operation when
            // the machine that builds has a GCC of 9.3 or later, and not
            // when it has none: the file would depend on that machine, and
            // the call brings the compiler's support code in (`memcpy`
            // above). So it is said here.
            .flags = switch (platform) {
                .@"aarch64-linux" => &.{
                    "-fPIC", "-Wall", "-Wextra", "-Werror", "-mno-outline-atomics",
                },
                .@"x86_64-linux" => &.{ "-fPIC", "-Wall", "-Wextra", "-Werror" },
            },
        });

        lib.root_module.addSystemIncludePath(b.path("src/vendor/node-api-headers"));
        lib.root_module.addIncludePath(b.path("packages/core"));
        lib.linkLibrary(core);
        lib.linkLibC();
        lib.linker_allow_shlib_undefined = true;

        // The file shows the core's functions and its own three names,
        // and has no copy routine of its own (`src/archive_names.zig`).
        const names_run = b.addRunArtifact(archive_names_add(b, .{
            .stdx_module = options.stdx_module,
            .build_options = options.build_options,
        }));
        names_run.addArg("--addon");
        names_run.addFileArg(lib.getEmittedBin());
        step.dependOn(&names_run.step);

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

/// A test program: `b.addTest` with this repository's runner
/// (`src/test_runner.zig`, which says why). Every one is made here. Its
/// root module must have `stdx`, which the runner imports.
fn test_add(b: *std.Build, options: std.Build.TestOptions) *std.Build.Step.Compile {
    assert(options.test_runner == null);
    var options_ours = options;
    options_ours.test_runner = .{ .path = b.path("src/test_runner.zig"), .mode = .server };
    return b.addTest(options_ours);
}

/// A run of a test program under the `zig build` step `step_name`, whose
/// seed is said before it starts.
fn test_run(
    b: *std.Build,
    tests: *std.Build.Step.Compile,
    step_name: []const u8,
) *std.Build.Step.Run {
    assert(tests.kind == .@"test");
    const run = b.addRunArtifact(tests);
    run.addArg(b.fmt("--step={s}", .{step_name}));
    run.step.dependOn(seed_say(b, step_name));
    return run;
}

/// Say the seed that every test program of `step_name` is given, before
/// the first of them starts. What a test program writes is held back
/// until it ends (`std.Build.Step.Run`, `evalZigTest`), so the seed of
/// one that never ends, whose job is cancelled, was nowhere: CI run
/// 52028271791, 2026-12-26. This line is written by the build itself, at
/// once. One line for a step, whatever the number of its programs: the
/// build has one seed.
fn seed_say(b: *std.Build, step_name: []const u8) *std.Build.Step {
    const SeedStep = struct {
        step: std.Build.Step,
        step_name: []const u8,

        var said: std.StringArrayHashMapUnmanaged(*std.Build.Step) = .empty;

        fn make(step: *std.Build.Step, _: std.Build.Step.MakeOptions) !void {
            const seed_step: *@This() = @fieldParentPtr("step", step);
            const seed = step.owner.graph.random_seed;
            std.debug.print("{s}: seed 0x{x}; again: ./zig/zig build {s} --seed 0x{x}\n", .{
                seed_step.step_name, seed, seed_step.step_name, seed,
            });
        }
    };

    const entry = SeedStep.said.getOrPut(b.allocator, step_name) catch @panic("OOM");
    if (!entry.found_existing) {
        const seed_step = b.allocator.create(SeedStep) catch @panic("OOM");
        seed_step.* = .{
            .step = std.Build.Step.init(.{
                .id = .custom,
                .name = b.fmt("say the seed of {s}", .{step_name}),
                .owner = b,
                .makeFn = SeedStep.make,
            }),
            .step_name = step_name,
        };
        entry.value_ptr.* = &seed_step.step;
    }
    return entry.value_ptr.*;
}

/// Most processes a step's tests are shared over. test-project's longest
/// test is about an eighth of all of them (2026-12-27: 383 s of 3,300),
/// so with more than eight the run still waits for that one.
const shared_processes_max = 8;

/// Run one test program as `count` processes at once that share its
/// tests, each taking the next one nobody has (`src/test_runner.zig`,
/// `--shared`), and then check that together they ran every test once:
/// `check` is what a step depends on. To the build, a test another
/// process took is one this process skipped. Of a `part` that is not the
/// whole, the same with its tests alone.
fn test_shared(
    b: *std.Build,
    tests: *std.Build.Step.Compile,
    step_name: []const u8,
    count: u32,
    part: Part,
) struct { runs: []const *std.Build.Step.Run, check: *std.Build.Step } {
    assert(count > 0);
    assert(count <= shared_processes_max);

    // Of this one invocation of the build: two at once in one tree do not
    // share it, and no test in it was taken by an earlier run.
    const records = b.cache_root.join(b.allocator, &.{
        "tmp", b.fmt("{s}-{x}", .{ step_name, std.crypto.random.int(u64) }),
    }) catch @panic("OOM");
    const check = b.allocator.create(SharedCheck) catch @panic("OOM");
    check.* = .{
        .step = std.Build.Step.init(.{
            .id = .custom,
            .name = b.fmt("every test of {s} ran once", .{step_name}),
            .owner = b,
            .makeFn = SharedCheck.make,
        }),
        .step_name = step_name,
        .records = records,
        .count = count,
        .part = part,
    };
    const runs = b.allocator.alloc(*std.Build.Step.Run, count) catch @panic("OOM");
    for (runs, 1..) |*run, process| {
        run.* = test_run(b, tests, step_name);
        // The build heads a failure with the step's name: which process.
        run.*.setName(b.fmt("run {s}, process {d} of {d}", .{ step_name, process, count }));
        run.*.addArg(b.fmt("--shared={s}/process-{d}", .{ records, process }));
        run.*.addArg(b.fmt("--part={}", .{part}));
        check.step.dependOn(&run.*.step);
    }
    return .{ .runs = runs, .check = &check.step };
}

/// Reads what each process of `test_shared` wrote: how many tests the
/// program has, then a line for each test it ran, as it ended: its number,
/// its milliseconds, `ran` or `skipped` (by itself), and its name. Fails
/// unless every process left a record and every number is there once: of
/// one part of the tests, every number of the part and no other. The
/// build alone would not see it: a test program that ends well before it
/// was asked for a test counts as one with none.
const SharedCheck = struct {
    step: std.Build.Step,
    step_name: []const u8,
    records: []const u8,
    count: u32,
    part: Part,

    /// How many of the longest tests are said, so that every log shows
    /// what a run waits for, and `src/project_tests_longest.txt` can be
    /// written from the logs of all the parts.
    const longest_said = 20;

    const Test = struct {
        index: u32,
        elapsed_ms: u64,
        name: []const u8,

        fn longer(_: void, a: Test, b: Test) bool {
            return a.elapsed_ms > b.elapsed_ms;
        }
    };

    fn make(step: *std.Build.Step, _: std.Build.Step.MakeOptions) !void {
        const check: *SharedCheck = @fieldParentPtr("step", step);
        const arena = step.owner.allocator;

        var tests: std.ArrayListUnmanaged(Test) = .empty;
        var tests_len: ?u32 = null;
        var skipped: u32 = 0;
        for (1..check.count + 1) |process| {
            const path = step.owner.fmt("{s}/process-{d}", .{ check.records, process });
            const text = std.fs.cwd().readFileAlloc(arena, path, 1 << 20) catch |err| {
                return step.fail("process {d} of {d} left no record of its tests ({s}): {s}", .{
                    process, check.count, @errorName(err), path,
                });
            };
            var lines = std.mem.tokenizeScalar(u8, text, '\n');
            const header = lines.next() orelse "";
            const suffix = " tests";
            if (!std.mem.endsWith(u8, header, suffix)) {
                return step.fail("{s}: no count of the tests", .{path});
            }
            const len = try std.fmt.parseInt(u32, header[0 .. header.len - suffix.len], 10);
            if (len != tests_len orelse len) {
                return step.fail("{s}: {d} tests, and {d} before", .{ path, len, tests_len.? });
            }
            tests_len = len;
            while (lines.next()) |line| {
                var words = std.mem.splitScalar(u8, line, ' ');
                const index = try std.fmt.parseInt(u32, words.first(), 10);
                const elapsed_ms = try std.fmt.parseInt(u64, words.next().?, 10);
                if (std.mem.eql(u8, words.next().?, "skipped")) skipped += 1;
                try tests.append(arena, .{
                    .index = index,
                    .elapsed_ms = elapsed_ms,
                    .name = words.rest(),
                });
            }
        }

        if (tests_len.? == 0) {
            return step.fail("no test has the name -D{s}-filter gives", .{check.step_name});
        }
        const times = try arena.alloc(u32, tests_len.?);
        @memset(times, 0);
        for (tests.items) |t| {
            if (t.index >= times.len) return step.fail("no test {d}: {s}", .{ t.index, t.name });
            times[t.index] += 1;
        }
        var part_len: u32 = 0;
        for (times, 0..) |count, index| {
            const expected = @intFromBool(check.part.holds(index));
            part_len += expected;
            if (count != expected) return step.fail(
                "part {}: test {d} of {d} ran {d} times over {d} processes, not {d}",
                .{ check.part, index, times.len, count, check.count, expected },
            );
        }
        assert(tests.items.len == part_len);
        if (part_len == 0) return step.fail(
            "part {} of {s} has no test: there are {d}",
            .{ check.part, check.step_name, times.len },
        );

        std.mem.sort(Test, tests.items, {}, Test.longer);
        std.debug.print("{s}: part {}, {d} of {d} tests, each once, over {d} processes " ++
            "({d} skipped). The longest:\n", .{
            check.step_name, check.part, part_len, times.len, check.count, skipped,
        });
        for (tests.items[0..@min(longest_said, tests.items.len)]) |t| {
            std.debug.print("  {d} s  {s}\n", .{
                @divFloor(t.elapsed_ms, std.time.ms_per_s), t.name,
            });
        }
        try std.fs.cwd().deleteTree(check.records);
    }
};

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
    // 8 requests in flight is the default, the one a project's server
    // has, and measured (`build_project.pipeline_slots_default`).
    // `-Dpipeline-slots=` is for measuring others.
    const pipeline_slots: u8 = b.option(
        u8,
        "pipeline-slots",
        "Number of concurrent pipeline slots (default 8)",
    ) orelse build_project.pipeline_slots_default;
    // How many large response buffers the server allocates at startup
    // (`response_large_buffers_max` in src/dte/constants.zig).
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
    // commit SHA stamped into binary for `kissly version --verbose` +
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

    // The same with the slots a project's server has: for the fuzzers.
    const sidecar_slots_options = build_options_for(b, .{
        .sidecar_count = 2,
        .pipeline_slots = build_project.pipeline_slots_default,
        .response_large_buffers = 2,
        .config_verify = true,
        .git_commit = git_commit,
        .release = "65535.0.0",
        .release_client_min = "0.0.0",
    });

    // The same with four: for the tests of what takes more slots than
    // two (`src/sim_sidecar_slots.zig`). Four and not a project's
    // eight, because those tests fill every slot but one, and the
    // simulated IO has six clients to do it with.
    const sidecar_four_slots_options = build_options_for(b, .{
        .sidecar_count = 2,
        .pipeline_slots = 4,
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

    const project_filter = b.option(
        []const u8,
        "test-project-filter",
        "Only the tests of test-project whose names hold this (a failed one says its own)",
    );
    const project_processes = b.option(
        u32,
        "test-project-processes",
        "How many processes share test-project's tests (default: from the cores and the memory)",
    );
    if (project_processes) |count| {
        if (count == 0 or count > shared_processes_max) {
            std.debug.panic("-Dtest-project-processes: 1 to {d}", .{shared_processes_max});
        }
    }

    const project_part = if (b.option(
        []const u8,
        "test-project-part",
        "Only one part of test-project's tests, as 2/3: a third of them, the second",
    )) |text| Part.parse(text) orelse std.debug.panic(
        "-Dtest-project-part: a number and how many, as 2/3 (at most {d})",
        .{Part.count_max},
    ) else Part.whole;

    const kit_adapter = b.option(
        []const u8,
        "adapter",
        "The folder of the adapter test-kit judges (default: packages/ts)",
    ) orelse "packages/ts";
    const kit_report = b.option(
        enum { check, write, print },
        "kit-report",
        "test-kit: check the report kept beside the adapter (default), write it, or only print",
    ) orelse .check;
    const kit_long = b.option(
        bool,
        "kit-long",
        "test-kit: the long runs too (the rule `memory` and its controls); CI's and by hand",
    ) orelse false;

    const test_filter = b.option(
        []const u8,
        "test-filter",
        "Only the tests whose names hold this, for unit-test (its one large program), " ++
            "test, test-sidecar, test-integration and test-project",
    );

    // TigerBeetle's option (`build.zig:124`): the server's LLVM IR beside
    // it, for `src/copyhound.zig` and for a person.
    const emit_llvm_ir = b.option(
        bool,
        "emit-llvm-ir",
        "Install the server's LLVM IR as zig-out/bin/server.ll",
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
            "Build the fuzz binary of the sidecar's project (fuzz-sidecar)",
        ),
        // Building the CLI and running it are two steps: `cli` with no
        // arguments is a build that succeeds, never a run that asks for
        // a subcommand.
        .cli = b.step("cli", "Build the kissly CLI into zig-out/dist/kissly"),
        .cli_run = b.step("cli-run", "Run the kissly CLI (new, build, dev): cli-run -- <args>"),
        .scripts = b.step("scripts", "Run automation scripts"),
        .scan = b.step("scan", "Scan handlers for annotation and status exhaustiveness"),
        .build_errors = b.step(
            "build-errors",
            "Write docs/guide/build-errors.md and the build errors' golden file",
        ),
        .check_errors = b.step(
            "check-errors",
            "Write docs/guide/testing-errors.md and the golden file of what check refuses",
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
            "Build unit tests as ./zig-out/bin/unit-test",
        ),
        // What `src/scripts/handoff_checks.sh tsan` runs, with a prefix
        // of its own.
        .handoff_controls_build = b.step(
            "handoff-controls-build",
            "Build rule H's tests with one load made relaxed: each must show a race",
        ),
        .tidy = b.step("tidy", "Run tidy.zig discipline checks"),
        .test_integration = b.step(
            "test-integration",
            "Run binary-spawn integration tests",
        ),
        .test_transfer = b.step(
            "test-transfer",
            "Run the core's transfer test: processes in C over the library, and every fault",
        ),
        .test_transfer_full = b.step(
            "test-transfer-full",
            "Run the core's transfer test with five million messages",
        ),
        .test_kit = b.step(
            "test-kit",
            "Run the adapter kit on its controls, then on -Dadapter (packages/ts)",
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
        .test_adapter_replay = b.step(
            "test-adapter-replay",
            "Every CALL a TypeScript application answered, answered the same in another language",
        ),
        .test_compile = b.step(
            "test-compile",
            "Build every project of the repository two ways, and compare every file",
        ),
        .compiler_app = b.step(
            "compiler-app",
            "Build the application that keeps the record of builds (packages/compiler)",
        ),
        .test_compiler_app = b.step(
            "test-compiler-app",
            "Check that application, and give the repository's projects to it as it runs",
        ),
        .zig_adapter_app = b.step(
            "zig-adapter-app",
            "Build the program of an app's Zig actions, scanned already (-Dadapter-app)",
        ),
        .test_zig_adapter = b.step(
            "test-zig-adapter",
            "Run the Zig sidecar's adapter over its test project (working, not official)",
        ),
        .test_zig_vectors = b.step(
            "test-zig-vectors",
            "Of test-zig-adapter, the part that reads the vectors: what the kit asks file by file",
        ),
        .test_surface = b.step(
            "test-surface",
            "Hold each SDK's calls to packages/vectors/surface.json",
        ),
        .test_install = b.step(
            "test-install",
            "Run the install script against a server of files on this machine",
        ),
        .test_rust = b.step(
            "test-rust",
            "Run the Rust SDK's rustfmt, clippy and tests on the pinned toolchain",
        ),
        .test_client = b.step(
            "test-client",
            "Run the browser engine's arrival model and its tests in headless Chromium and Firefox",
        ),
        .bench = b.step("bench", "Run micro-benchmarks (real mode)"),
        .bench_bridge = b.step(
            "bench-bridge",
            "Run the bridge's benchmark alone (real mode), as bridge-compare does",
        ),
        .bridge_count = b.step(
            "bridge-count",
            "Install bridge-count: the bridge's parts at a fixed load, to count instructions of",
        ),
        .ledger = b.step(
            "ledger",
            "Check the production server's large fixed-size writes against src/write_ledger.txt",
        ),
        .ci = b.step("ci", "Run the full CI pipeline"),
    };

    // Cross-compile native addon for all platforms before building the CLI,
    // so @embedFile can find the platform-specific shm.node binary.
    const native_addon_step = build_native_addon(b, .{
        .stdx_module = stdx_module,
        .build_options = main_options,
    });

    // --- Artifacts ---
    //
    // Each builder takes two anonymous structs: `steps` (subset of declared
    // steps it populates) and `options` (shared deps). Matches TB's pattern
    // at tigerbeetle/build.zig:690-711, 1094-1135. No named SharedDeps type;
    // each builder's signature documents what it needs.
    const exe = build_framework(b, .{ .install = steps.install, .run = steps.run }, .{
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
    const benchmark_exe = build_benchmark(b, .{ .install = steps.install }, .{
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
        .test_filter = test_filter,
    });
    build_sidecar_sim(b, .{
        .test_sidecar = steps.test_sidecar,
        .seeds_build = steps.seeds_build,
    }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = sidecar_sim_options,
        .slots_build_options = sidecar_four_slots_options,
        .test_filter = test_filter,
    });
    if (test_filter == null) {
        build_memory_snapshot(b, .{ .test_sidecar = steps.test_sidecar }, .{
            .target = target,
            .stdx_module = stdx_module,
            .build_options = project_options,
        });
    }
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
            .sidecar_build_options = sidecar_slots_options,
            .print_exe = print_exe,
        },
    );
    build_cli(b, .{ .install = steps.install, .cli = steps.cli, .cli_run = steps.cli_run }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = main_options,
        .native_addon_step = native_addon_step,
    });
    build_zig_sidecar(b, .{ .install = steps.install }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
    });
    build_core(b, .{
        .install = steps.install,
        .test_transfer = steps.test_transfer,
        .test_transfer_full = steps.test_transfer_full,
    }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = main_options,
    });
    const scripts_exe = build_scripts(b, .{
        .install = steps.install,
        .scripts = steps.scripts,
    }, .{
        .target = target,
        .stdx_module = stdx_module,
        .build_options = main_options,
    });
    const scanner = build_scanner(b, .{ .install = steps.install, .scan = steps.scan }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
    });
    build_kit(b, .{ .test_kit = steps.test_kit, .native_addon = native_addon_step }, .{
        .target = target,
        .stdx_module = stdx_module,
        .scanner = scanner,
        .adapter = kit_adapter,
        .report = @tagName(kit_report),
        .long = kit_long,
    });
    build_build_errors(b, .{ .build_errors = steps.build_errors }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
    });
    build_check_errors(b, .{ .check_errors = steps.check_errors }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = main_options,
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
    // With a filter, the aggregated program alone (`build_unit_test_binary`):
    // it holds the tests of every file these run as programs of their own.
    if (test_filter == null) {
        build_unit_tests(b, .{
            .unit_test = steps.unit_test,
            .handoff_controls_build = steps.handoff_controls_build,
        }, .{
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
    }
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
            .test_filter = test_filter,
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
        .benchmark_exe = benchmark_exe,
        .build_options = main_options,
        .test_filter = test_filter,
    });
    build_project_tests(b, .{
        .cli = steps.cli,
        .test_project = steps.test_project,
        .test_production = steps.test_production,
    }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = project_options,
        .project_processes = project_processes,
        // With `-Dtest-filter` too: the whole suite is never what it asked for.
        .project_filter = project_filter orelse test_filter,
        .project_part = project_part,
    });
    build_compiler_app(b, .{
        .cli = steps.cli,
        .compiler_app = steps.compiler_app,
        .test_compiler_app = steps.test_compiler_app,
    }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = main_options,
    });
    build_adapter_tests(b, .{
        .test_adapter = steps.test_adapter,
        .native_addon = native_addon_step,
    });
    build_zig_adapter(b, .{
        .cli = steps.cli,
        .test_zig_adapter = steps.test_zig_adapter,
        .test_zig_vectors = steps.test_zig_vectors,
        .zig_adapter_app = steps.zig_adapter_app,
        .test_adapter_replay = steps.test_adapter_replay,
    }, .{
        .target = target,
        .optimize = optimize,
        .stdx_module = stdx_module,
        .build_options = main_options,
        .scanner = scanner,
        .app = b.option(
            []const u8,
            "adapter-app",
            "For zig-adapter-app: the folder that holds the app's src/, a whole path.",
        ),
        .app_scan = b.option(
            []const u8,
            "adapter-app-scan",
            "For zig-adapter-app: the folder the scan wrote its files in, a whole path.",
        ),
    });
    build_compile_compare(b, .{
        .cli = steps.cli,
        .test_compile = steps.test_compile,
    }, .{
        .target = target,
        .stdx_module = stdx_module,
        .build_options = main_options,
        .scanner = scanner,
    });
    build_rust_tests(b, .{ .test_rust = steps.test_rust }, .{
        .target = target,
        .stdx_module = stdx_module,
        .build_options = main_options,
    });
    build_install_tests(b, .{ .test_install = steps.test_install });
    build_surface_check(b, .{ .test_surface = steps.test_surface });
    build_client_tests(b, .{
        .install = steps.install,
        .test_client = steps.test_client,
        .native_addon = native_addon_step,
    });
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
        .{
            .unit_test = steps.unit_test,
            .bench = steps.bench,
            .bench_bridge = steps.bench_bridge,
            .bridge_count = steps.bridge_count,
            .native_addon = native_addon_step,
        },
        .{
            .target = target,
            .optimize = optimize,
            .stdx_module = stdx_module,
            .build_options = main_options,
            .test_filter = test_filter,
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

/// The TypeScript example's project file, as `kissly build` wrote it.
const project_example = "examples/ecommerce-ts/framework/project.generated.zig";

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

/// Main kissly binary + populates `install` and `run` steps.
fn build_framework(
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
        .name = "server",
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
            "server.ll",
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
        .name = "server-check",
        .target = options.target,
        .optimize = options.optimize,
        .stdx_module = options.stdx_module,
        .build_options = options.build_options,
        .project_root = b.path(project_root(b)),
    });
    steps.check.dependOn(&check_exe.step);

    // The other program a project is compiled into.
    const simulated_exe = build_project.server_add(b, .{
        .name = "server-simulated",
        .program = .check,
        .target = options.target,
        .optimize = options.optimize,
        .stdx_module = options.stdx_module,
        .build_options = options.build_options,
        .project_root = b.path(project_root(b)),
    });
    steps.check.dependOn(&simulated_exe.step);
}

/// `benchmark`: the shop's load, for our own measurements
/// (`src/benchmark_main.zig`). Installed beside the shop's server.
fn build_benchmark(
    b: *std.Build,
    steps: struct { install: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "benchmark",
        .root_source_file = b.path("src/benchmark_main.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    exe.root_module.addImport("stdx", options.stdx_module);
    build_project.project_add(b, exe, options.stdx_module, b.path(project_reference));
    exe.root_module.addOptions("build_options", options.build_options);
    link_sqlite(exe);
    if (project_is_reference(b)) {
        steps.install.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
    return exe;
}

/// `wal-replay` binary + populates `install` and `replay` steps.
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
        .name = "wal-replay",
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
        /// Null: every test.
        test_filter: ?[]const u8,
    },
) void {
    if (!project_is_reference(b)) return;

    const sim_tests = test_add(b, .{
        .name = "sim-test",
        .root_source_file = b.path("src/sim.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .filters = if (options.test_filter) |*name| name[0..1] else &.{},
    });
    sim_tests.root_module.addImport("stdx", options.stdx_module);
    project_add(b, sim_tests, options.stdx_module);
    sim_tests.root_module.addOptions("build_options", options.build_options);
    link_sqlite(sim_tests);
    steps.seeds_build.dependOn(&b.addInstallArtifact(sim_tests, .{}).step);
    const run_sim_tests = test_run(b, sim_tests, "test");
    run_sim_tests.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    steps.test_sim.dependOn(&run_sim_tests.step);
}

/// Sidecar simulation tests + populates `test-sidecar` step. Uses
/// caller-provided `build_options` because sidecar-sim has its own
/// shape (config_verify always on, two sidecars, two slots).
///
/// Its project is the TypeScript example's: the file `kissly build`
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
        slots_build_options: *std.Build.Step.Options,
        /// Null: every test.
        test_filter: ?[]const u8,
    },
) void {
    if (!project_is_reference(b)) return;

    const sidecar_sim = test_add(b, .{
        .name = "sim-sidecar-test",
        .root_source_file = b.path("src/sim_sidecar.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .filters = if (options.test_filter) |*name| name[0..1] else &.{},
    });
    sidecar_sim_project_add(b, sidecar_sim, options.stdx_module);
    sidecar_sim.root_module.addOptions("build_options", options.build_options);
    link_sqlite(sidecar_sim);
    steps.seeds_build.dependOn(&b.addInstallArtifact(sidecar_sim, .{}).step);
    const run_sidecar_sim = test_run(b, sidecar_sim, "test-sidecar");
    run_sidecar_sim.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    steps.test_sidecar.dependOn(&run_sidecar_sim.step);

    if (options.test_filter != null) return;

    const slots_sim = test_add(b, .{
        .name = "sim-sidecar-slots-test",
        .root_source_file = b.path("src/sim_sidecar_slots.zig"),
        .target = options.target,
        .optimize = options.optimize,
        // Not the tests of the files it reaches: `unit-test` runs those.
        .filters = &.{"mutation slot"},
    });
    sidecar_sim_project_add(b, slots_sim, options.stdx_module);
    slots_sim.root_module.addOptions("build_options", options.slots_build_options);
    link_sqlite(slots_sim);
    steps.test_sidecar.dependOn(&test_run(b, slots_sim, "test-sidecar").step);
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
    const snapshot = test_add(b, .{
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
    const snapshot_run = test_run(b, snapshot, "test-sidecar");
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
        .root_source_file = b.path("examples/ecommerce-ts/framework/project.generated.zig"),
    });
    compile.root_module.addImport("project", project);
}

/// The fuzz binaries + populates `fuzz`, `fuzz:build` and
/// `fuzz-sidecar:build`. Two binaries from one dispatcher
/// (`src/fuzz_tests.zig`), because a binary has one project:
///   - `fuzz`: the shop's (`fuzzers.names`);
///   - `fuzz-sidecar`: the sidecar simulation's, the TypeScript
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
        .name = "fuzz",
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
    compile_add(b, fuzz_exe);
    steps.install.dependOn(&b.addInstallArtifact(fuzz_exe, .{}).step);

    const fuzz_sidecar_exe = b.addExecutable(.{
        .name = "fuzz-sidecar",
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

/// test-project's processes take two thirds of the cores this build may
/// use, which in a run of the gates are its slot's (src/scripts/gates.sh):
/// a test's time is a project's server being compiled, which is one
/// thread, and the third left is for the other gates and for the servers
/// the tests run.
///
/// The memory for one is twice a compile's (about 1 GiB) or a browser's:
/// two runs of the gates may go on at once.
const project_process_memory = 2 * 1024 * 1024 * 1024;

/// How many processes share test-project's tests on this machine: at
/// least one, whatever it has.
fn project_processes_for_machine() u32 {
    const cores = std.Thread.getCpuCount() catch 1;
    const memory = std.process.totalSystemMemory() catch project_process_memory;
    const most = @min(
        @divFloor(cores * 2, 3),
        @divFloor(memory, project_process_memory),
        shared_processes_max,
    );
    return @intCast(@max(1, most));
}

/// Project tests scaffold a project with the installed `kissly` CLI and
/// run it with the real sidecar. Same shape as
/// `build_integration_tests`, but the binary under test is the CLI a
/// user runs, so the step depends on `cli`, which installs it and builds
/// nothing else, and uses the installed path rather than one executable's
/// emitted bin.
fn build_project_tests(
    b: *std.Build,
    steps: struct {
        cli: *std.Build.Step,
        test_project: *std.Build.Step,
        test_production: *std.Build.Step,
    },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
        /// Null: as many as the machine is for.
        project_processes: ?u32,
        /// Null: every test.
        project_filter: ?[]const u8,
        project_part: Part,
    },
) void {
    const project_tests_options = b.addOptions();
    project_tests_options.addOption(
        []const u8,
        "cli_exe",
        b.getInstallPath(cli_install_dir, "kissly"),
    );
    // The compiler this build runs with: the CLI under test builds the
    // project's server with it and downloads nothing.
    project_tests_options.addOption([]const u8, "zig_exe", b.graph.zig_exe);

    const project_tests = test_add(b, .{
        .name = "test-project",
        .root_source_file = b.path("src/project_tests.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .filters = if (options.project_filter) |*name| name[0..1] else &.{},
    });
    compile_add(b, project_tests);
    project_tests.root_module.addImport("stdx", options.stdx_module);
    project_tests.root_module.addOptions("test_options", project_tests_options);
    // `constants.zig`, which a limit the tests read is worked out from.
    project_tests.root_module.addOptions("build_options", options.build_options);
    // The server's bus, which makes its region with the C library's
    // `shm_open` (`src/project_tests_handoff.zig`).
    project_tests.linkLibC();

    // Several processes that share the tests, and a check after them that
    // every test ran.
    const processes = options.project_processes orelse project_processes_for_machine();
    const shared = test_shared(
        b,
        project_tests,
        "test-project",
        processes,
        options.project_part,
    );
    for (shared.runs) |run_process| {
        run_process.has_side_effects = true;
        // Twice the runner's own: one of these builds a project more than
        // once, and gives each thing it waits for two minutes.
        run_process.addArg("--time-limit-s=600");
        run_process.addPrefixedFileArg("--longest=", b.path("src/project_tests_longest.txt"));
        run_process.step.dependOn(steps.cli);
    }
    steps.test_project.dependOn(shared.check);

    // Whether the simulated server does what the production server does
    // (`src/sim_production.zig`): a binary of its own, because a server
    // is compiled into it, with the example's project and the options
    // the CLI builds its server with. Before the others, not beside
    // them: it needs a machine that answers. Not before one part of the
    // tests: CI runs it in `ci -- examples`, which has compiled the
    // example's server, most of its time.
    const production = test_add(b, .{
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
    const run_production = test_run(b, production, "test-production");
    run_production.has_side_effects = true;
    run_production.setCwd(b.path("."));
    run_production.step.dependOn(steps.cli);
    if (options.project_part.count == 1) {
        for (shared.runs) |run_process| run_process.step.dependOn(&run_production.step);
    }
    steps.test_production.dependOn(&run_production.step);
}

/// Where the CLI is installed: `zig-out/dist/kissly`. It is the
/// program that is handed out, and it has the same name as the server
/// a project builds, because it passes the server's commands on to it
/// (`cli.zig`, `server_forward`). `zig-out/bin/server` stays the
/// reference app's server, which the tests, benchmarks and scripts of
/// this repository run.
const cli_install_dir: std.Build.InstallDir = .{ .custom = "dist" };

/// The `kissly` CLI + populates the `cli` step. It holds no server:
/// it carries the source a project's server is built from, packed by
/// `src/source_archive.zig`, and drives the compiler
/// (docs/internal/decision-project-compile.md). That is why it is a
/// program of its own and not three more subcommands of `src/main.zig`.
/// It lives at the repository root because it embeds files from
/// packages/, templates/ and docs/guide/, and a file can only embed what
/// is at or below its module's root.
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
        /// The server's own: `kissly benchmark` sends and forwards with
        /// the server's IO (`src/dte/io.zig`), which reads its constants.
        build_options: *std.Build.Step.Options,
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

    const cli_exe = b.addExecutable(.{
        .name = "kissly",
        .root_source_file = b.path("cli.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    cli_exe.root_module.addImport("stdx", options.stdx_module);
    cli_exe.root_module.addOptions("build_options", options.build_options);
    cli_exe.root_module.addAnonymousImport("framework_source", .{
        .root_source_file = archive,
    });
    cli_exe.root_module.addAnonymousImport("framework_source_id", .{
        .root_source_file = archive_id,
    });

    // For shm_unlink: the CLI removes the shared memory of a server
    // it stopped.
    cli_exe.linkLibC();
    // `kissly build` runs the project's schema.sql and migrations in
    // memory (`annotation_migrations.zig`).
    link_sqlite(cli_exe);
    // `kissly build` reads the page's JavaScript (`client_js.zig`).
    tree_sitter_link(b, cli_exe);
    client_engine_add(b, cli_exe);
    compile_add(b, cli_exe);

    cli_exe.step.dependOn(options.native_addon_step);
    const cli_install = build_project.HandedOut.add(b, cli_exe, cli_install_dir);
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

/// The program that counts the names the core's archive, or the addon
/// that holds the core, shows and needs (`src/archive_names.zig`).
fn archive_names_add(
    b: *std.Build,
    options: struct {
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) *std.Build.Step.Compile {
    const names = b.addExecutable(.{
        .name = "archive-names",
        .root_source_file = b.path("src/archive_names.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    names.root_module.addImport("stdx", options.stdx_module);
    names.root_module.addOptions("build_options", options.build_options);
    return names;
}

/// The core as a library (`src/sidecar_core.zig`): `libsidecar_core.a` with
/// its header, what a sidecar in any language links. And its transfer
/// test (`src/transfer_driver.zig`): the server's code in one process,
/// clients in C over the header in others, linked with the library and
/// with the one that has faults planted in it
/// (`src/sidecar_core_planted.zig`), which is linked into nothing else.
/// The test also counts the names the archive shows
/// (`src/archive_names.zig`) and runs the library's own tests as it is
/// shipped. Linux only, as the library is.
fn build_core(
    b: *std.Build,
    steps: struct {
        install: *std.Build.Step,
        test_transfer: *std.Build.Step,
        test_transfer_full: *std.Build.Step,
    },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    if (!project_is_reference(b)) return;
    if (options.target.result.os.tag != .linux) return;

    // The test is of the library as it ships.
    const library_optimize = build_project.core_optimize;
    var libraries: [2]*std.Build.Step.Compile = undefined;
    for (&libraries, [_][]const u8{ "sidecar_core", "sidecar_core_planted" }) |*library, name| {
        library.* = build_project.core_add(b, name, .{
            .target = options.target,
            .stdx_module = options.stdx_module,
            .build_options = options.build_options,
        });
    }
    libraries[0].installHeader(b.path("packages/core/sidecar_core.h"), "sidecar_core.h");
    steps.install.dependOn(&b.addInstallArtifact(libraries[0], .{}).step);

    var clients: [2]*std.Build.Step.Compile = undefined;
    const client_names = [_][]const u8{ "transfer-client", "transfer-client-planted" };
    const client_flags = [_][]const []const u8{
        &.{ "-std=gnu11", "-Wall", "-Wextra", "-Werror" },
        &.{ "-std=gnu11", "-Wall", "-Wextra", "-Werror", "-DSIDECAR_PLANTED" },
    };
    for (&clients, libraries, client_names, client_flags) |*client, library, name, flags| {
        client.* = b.addExecutable(.{
            .name = name,
            .target = options.target,
            .optimize = library_optimize,
        });
        client.*.addCSourceFile(.{
            .file = b.path("packages/core/test/transfer_client.c"),
            .flags = flags,
        });
        client.*.addIncludePath(b.path("packages/core"));
        client.*.linkLibrary(library);
        client.*.linkLibC();
    }

    const driver = b.addExecutable(.{
        .name = "transfer-driver",
        .root_source_file = b.path("src/transfer_driver.zig"),
        .target = options.target,
        .optimize = library_optimize,
    });
    driver.root_module.addImport("stdx", options.stdx_module);
    driver.root_module.addOptions("build_options", options.build_options);
    driver.linkLibC();

    const names_run = b.addRunArtifact(archive_names_add(b, .{
        .stdx_module = options.stdx_module,
        .build_options = options.build_options,
    }));
    names_run.addFileArg(libraries[0].getEmittedBin());

    // The library's own tests, in the mode it ships in: beside the
    // unit tests' Debug build of the same file.
    const library_tests = b.addTest(.{
        .name = "sidecar-core-test",
        .root_source_file = b.path("src/sidecar_core.zig"),
        .target = options.target,
        .optimize = library_optimize,
        .filters = &.{"library:"},
    });
    library_tests.root_module.addImport("stdx", options.stdx_module);
    library_tests.root_module.addOptions("build_options", options.build_options);
    library_tests.linkLibC();
    const library_tests_run = b.addRunArtifact(library_tests);
    library_tests_run.has_side_effects = true;

    for ([_]*std.Build.Step{ steps.test_transfer, steps.test_transfer_full }) |step| {
        step.dependOn(&names_run.step);
        step.dependOn(&library_tests_run.step);
        const run = b.addRunArtifact(driver);
        run.addPrefixedFileArg("--client=", clients[0].getEmittedBin());
        run.addPrefixedFileArg("--client-planted=", clients[1].getEmittedBin());
        if (step == steps.test_transfer_full) {
            run.addArg("--messages=5000000");
        } else if (b.args) |args| {
            // One scenario: `zig build test-transfer -- --only=torn-copy`.
            run.addArgs(args);
        }
        // It runs processes and measures nothing a cache could keep.
        run.has_side_effects = true;
        step.dependOn(&run.step);
    }
}

/// The adapter kit (`src/kit_runner.zig`; `docs/plans/adapter-kit.md`): one
/// adapter's folder judged from outside against `packages/kit/rules.json`,
/// after the kit has failed its own broken adapters
/// (`packages/kit/controls/`). The runner imports nothing of the server. It
/// waits for the native addon because TypeScript's commands load it; an
/// adapter that needs none loses a few seconds.
fn build_kit(
    b: *std.Build,
    steps: struct { test_kit: *std.Build.Step, native_addon: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        stdx_module: *std.Build.Module,
        /// The build's scanner: the kit has it read each adapter's copy of
        /// the kit's app, as a project's build would.
        scanner: *std.Build.Step.Compile,
        adapter: []const u8,
        report: []const u8,
        long: bool,
    },
) void {
    if (!project_is_reference(b)) return;
    const runner = b.addExecutable(.{
        .name = "kit-runner",
        .root_source_file = b.path("src/kit_runner.zig"),
        .target = options.target,
        // Always with its checks: it starts processes and reads files, and
        // its speed is theirs.
        .optimize = .Debug,
    });
    runner.root_module.addImport("stdx", options.stdx_module);
    // The kit is the app's server over shared memory (`src/kit_serve.zig`):
    // the region is opened by libc's calls, as the server opens it.
    runner.linkLibC();
    // A folder for each adapter, so that two are judged side by side.
    const tmp = b.cache_root.join(b.allocator, &.{
        "tmp", b.fmt("kit-{s}", .{std.fs.path.basename(options.adapter)}),
    }) catch @panic("OOM");
    const run = b.addRunArtifact(runner);
    run.setCwd(b.path("."));
    run.addArgs(&.{
        "--kit=packages/kit",
        "--vectors=packages/vectors",
        "--controls",
        b.fmt("--adapter={s}", .{options.adapter}),
        b.fmt("--report={s}", .{options.report}),
        b.fmt("--tmp={s}", .{tmp}),
    });
    if (options.long) run.addArg("--long");
    run.addPrefixedFileArg("--scanner=", options.scanner.getEmittedBin());
    run.step.dependOn(steps.native_addon);
    // It runs processes and reads folders no cache knows of.
    run.has_side_effects = true;
    steps.test_kit.dependOn(&run.step);
}

/// `scripts` binary + populates `scripts` step. Always Debug —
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
        .name = "scripts",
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
) *std.Build.Step.Compile {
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
    compile_add(b, exe);
    steps.install.dependOn(&b.addInstallArtifact(exe, .{}).step);

    const cmd = b.addRunArtifact(exe);
    if (b.args) |args| {
        cmd.addArgs(args);
    } else {
        cmd.addArg("examples/ecommerce-zig/handlers/");
    }
    steps.scan.dependOn(&cmd.step);
    return exe;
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
    compile_add(b, exe);
    exe.root_module.addImport("stdx", options.stdx_module);
    const cmd = b.addRunArtifact(exe);
    cmd.setCwd(b.path("."));
    cmd.has_side_effects = true;
    steps.build_errors.dependOn(&cmd.step);
}

/// The page of what `check` refuses a test for and its golden file,
/// written from the examples, each read by the parser and held to a
/// small shop on SQLite (`main` of `src/check_refusal_examples.zig`).
/// `ci -- scan` checks both are fresh.
fn build_check_errors(
    b: *std.Build,
    steps: struct { check_errors: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    const exe = b.addExecutable(.{
        .name = "check-errors",
        .root_source_file = b.path("src/check_refusal_examples.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    exe.root_module.addImport("stdx", options.stdx_module);
    exe.root_module.addOptions("build_options", options.build_options);
    link_sqlite(exe);
    const cmd = b.addRunArtifact(exe);
    cmd.setCwd(b.path("."));
    cmd.has_side_effects = true;
    steps.check_errors.dependOn(&cmd.step);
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
    compile.root_module.addAnonymousImport("client_sources", .{
        .root_source_file = b.path("packages/client/client_sources.zig"),
    });
}

/// What the build takes from the compiler's application
/// (`packages/compiler/src/compile.zig`), a module of its own for the same
/// reason. `compile_facts_source` and the like are the text of its files
/// that decide what a fact says, which the test of `readers_digest` hashes.
fn compile_add(b: *std.Build, compile: *std.Build.Step.Compile) void {
    compile.root_module.addAnonymousImport("compile", .{
        .root_source_file = b.path("packages/compiler/src/compile.zig"),
    });
    for ([_][]const u8{ "compile_facts", "compile_scan", "compile_take" }) |name| {
        compile.root_module.addAnonymousImport(b.fmt("{s}_source", .{name}), .{
            .root_source_file = b.path(b.fmt("packages/compiler/src/{s}.zig", .{name})),
        });
    }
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
/// runs alongside `unit-test` (the kcov-attachable aggregator
/// binary, see build_unit_test_binary). Per-file gives faster
/// feedback for `zig build unit-test`; aggregator gives a single
/// install-only artifact that kcov can attach to. TB has only the
/// aggregator because they don't have separate kcov-vs-fast-iteration
/// requirements; we have both.
fn build_unit_tests(
    b: *std.Build,
    steps: struct {
        unit_test: *std.Build.Step,
        handoff_controls_build: *std.Build.Step,
    },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    // stdx's own tests. A program of their own: everywhere else its files
    // are the module `stdx`, and a file cannot be in two. Here that module
    // is the root, and so what the runner imports.
    const stdx_tests = test_add(b, .{
        .name = "stdx-test",
        .root_source_file = b.path("src/dte/stdx/stdx.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    stdx_tests.root_module.addImport("stdx", stdx_tests.root_module);
    const stdx_tests_run = test_run(b, stdx_tests, "unit-test");
    // The flags' test compiles the small program it runs.
    stdx_tests_run.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    steps.unit_test.dependOn(&stdx_tests_run.step);

    // Pure modules — no libc, no sqlite.
    add_module_tests(b, steps.unit_test, options, .pure, &.{
        "src/dte/message_pool.zig",
        "src/dte/multiversion.zig",
        "src/build_diagnostic.zig",
        "src/build_diagnostic_examples.zig",
        "src/client_html.zig",
        "src/dte/limits.zig",
    });

    // The build's reading of the page's JavaScript and of a handler
    // file's literals: tree-sitter, in C.
    // The scan runs the client's checks (`annotation_client.zig`), so
    // every file that reaches the scanner links it. The limits page names
    // one of the client's limits (`limits_build.zig`).
    add_module_tests(b, steps.unit_test, options, .tree_sitter, &.{
        "src/reference.zig",
        "src/docs_check.zig",
        "src/annotation_scanner.zig",
        "src/annotation_scanner_test.zig",
        "src/annotation_scanner_worker_test.zig",
        "src/annotation_code.zig",
        "src/annotation_code_test.zig",
        "src/annotation_body_checks.zig",
        "src/annotation_handle_checks.zig",
        "src/annotation_handle_checks_test.zig",
        "src/annotation_render_checks.zig",
        "src/annotation_render_checks_test.zig",
        "src/annotation_get_writes.zig",
        "src/annotation_placement.zig",
        "src/annotation_zig_phases.zig",
        "src/annotation_zig_plan.zig",
        "src/annotation_query_limit.zig",
        "src/annotation_sql.zig",
        "src/annotation_binding.zig",
        "src/annotation_binding_test.zig",
        "src/annotation_call_shape_test.zig",
        "src/annotation_database_use_test.zig",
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
        "src/dte/http.zig",
        "src/dte/marks.zig",
        "src/dte/time.zig",
        "src/dte/auth.zig",
        "src/dte/checksum.zig",
        "src/dte/secrets.zig",
        "src/dte/parse.zig",
        "src/dte/route_table.zig",
    });

    // libc-only modules (Linux-only: io/linux.zig, message_bus.zig,
    // worker_dispatch.zig, worker_integration_test.zig).
    if (options.target.result.os.tag == .linux) {
        add_module_tests(b, steps.unit_test, options, .libc, &.{
            "src/dte/message_bus.zig",
            "src/dte/io/linux.zig",
            "src/dte/worker_dispatch.zig",
        });
    }

    // Rule H, the hand-off of both regions, on threads under
    // ThreadSanitizer (`src/handoff_tsan_test.zig`): the real server
    // and process sides, with a report failing the step. Linux, where
    // CI runs it on x86-64 and aarch64 (an aarch64 kernel with more than
    // 28 bits of mmap randomness must be lowered first:
    // .github/workflows/ci.yml). Its filter keeps the tests of the
    // files it imports to their own roots. And its controls
    // (`HandoffControl`), built and not run: `handoff_checks.sh tsan`
    // runs them, and they must fail.
    if (options.target.result.os.tag == .linux) {
        for (std.enums.values(HandoffControl)) |control| {
            const handoff = test_add(b, .{
                .name = b.fmt("handoff-{s}", .{@tagName(control)}),
                .root_source_file = b.path("src/handoff_tsan_test.zig"),
                .target = options.target,
                .optimize = options.optimize,
                .filters = switch (control) {
                    .none => &.{"rule H on threads"},
                    // The one test whose load the control weakens.
                    .done_relaxed => &.{"rule H on threads: "},
                    .turn_relaxed => &.{"rule H on threads, worker region: "},
                },
            });
            const control_options = b.addOptions();
            control_options.addOption(HandoffControl, "control", control);
            handoff.root_module.addOptions("handoff_control", control_options);
            handoff.root_module.addImport("stdx", options.stdx_module);
            handoff.root_module.addOptions("build_options", options.build_options);
            handoff.root_module.sanitize_thread = true;
            handoff.linkLibC();
            if (control == .none) {
                steps.unit_test.dependOn(&test_run(b, handoff, "unit-test").step);
            } else {
                const install = b.addInstallArtifact(handoff, .{});
                steps.handoff_controls_build.dependOn(&install.step);
            }
        }
    }

    // The IO layer and TigerBeetle's tests of the per-OS implementation
    // under it (`io/test.zig`), on every platform we run on; and the
    // supervisor, whose process calls are libc's (`waitid`).
    add_module_tests(b, steps.unit_test, options, .libc, &.{
        "src/dte/io.zig",
        "src/dte/supervisor.zig",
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
        const t = test_add(b, .{
            .root_source_file = b.path(mod),
            .target = options.target,
            .optimize = options.optimize,
        });
        t.root_module.addImport("stdx", options.stdx_module);
        t.root_module.addOptions("build_options", options.build_options);
        switch (linkage) {
            // `build_diagnostic.zig` names a place in a file as the lists do.
            .pure => compile_add(b, t),
            .libc => t.linkLibC(),
            .sqlite => link_sqlite(t),
            .tree_sitter => {
                link_sqlite(t);
                tree_sitter_link(b, t);
                client_engine_add(b, t);
                compile_add(b, t);
            },
        }
        const run = test_run(b, t, "unit-test");
        run.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
        unit_test_step.dependOn(&run.step);
    }
}

/// Produces `zig-out/bin/unit-test`, the kcov-attachable
/// aggregated test binary, plus `stdx-test` (separate target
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

    const shop_tests = test_add(b, .{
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
    steps.unit_test.dependOn(&test_run(b, shop_tests, "unit-test").step);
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
        /// Null: every test.
        test_filter: ?[]const u8,
    },
) void {
    if (!project_is_reference(b)) return;

    const unit_test_filters = if (options.test_filter) |*name| name[0..1] else &.{};
    const unit_test_binary =
        unit_test_binary_add(b, options, "unit-test", unit_test_filters);
    steps.unit_test_build.dependOn(&b.addInstallArtifact(unit_test_binary, .{}).step);

    const run_unit_test_binary = test_run(b, unit_test_binary, "unit-test");
    run_unit_test_binary.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    steps.unit_test.dependOn(&run_unit_test_binary.step);
    if (options.test_filter != null) return;

    // The cross-language vectors (`packages/vectors/`, `dte/vectors.zig`):
    // the tests that generate them, and only those (every one has
    // "vector" in its name but the shm layout's), run so that each
    // writes its file again. `ci -- scan` then compares the files with
    // the tree, as it does the scanner's output. The shop's two
    // (`enums.json`, `registry_checksum.json`) are its own tests'.
    const vectors_binary = unit_test_binary_add(b, options, "vectors-test", &.{
        "vector",
        "shm_layout.json is generated",
    });
    const run_vectors = test_run(b, vectors_binary, "vectors");
    run_vectors.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    run_vectors.setEnvironmentVariable("FRAMEWORK_VECTORS_WRITE", "1");
    run_vectors.setCwd(b.path("."));
    run_vectors.has_side_effects = true;
    steps.vectors.dependOn(&run_vectors.step);

    // stdx tests as a separate target. Mirrors TigerBeetle's
    // `test-stdx` at `tigerbeetle/build.zig:895-903`: separate
    // `b.addTest`, separate install artifact, separate run artifact,
    // both wired into the unit-test pipeline.
    const stdx_test_binary = test_add(b, .{
        .name = "stdx-test",
        .root_source_file = b.path("src/dte/stdx/stdx.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    // Its runner imports it by name, as every test program's does.
    stdx_test_binary.root_module.addImport("stdx", stdx_test_binary.root_module);
    steps.unit_test_build.dependOn(&b.addInstallArtifact(stdx_test_binary, .{}).step);
    const run_stdx_tests = test_run(b, stdx_test_binary, "unit-test");
    run_stdx_tests.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
    steps.unit_test.dependOn(&run_stdx_tests.step);
}

/// The aggregated unit-test binary (`src/unit_tests.zig`), with
/// the tests whose names hold one of `filters`, or every test.
fn unit_test_binary_add(
    b: *std.Build,
    options: anytype,
    name: []const u8,
    filters: []const []const u8,
) *std.Build.Step.Compile {
    const unit_test_binary = test_add(b, .{
        .name = name,
        .root_source_file = b.path("src/unit_tests.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .filters = filters,
    });
    unit_test_binary.root_module.addImport("stdx", options.stdx_module);
    project_add(b, unit_test_binary, options.stdx_module);
    unit_test_binary.root_module.addOptions("build_options", options.build_options);
    // `test_options` matches TB's `tigerbeetle/build.zig:885-893,915`
    // pattern: a build-time module that exposes a `benchmark: bool`
    // toggle. `dte/bench.zig` reads it at line 77 to switch
    // between smoke (small inputs, silent) and benchmark (real
    // inputs, prints) modes. The aggregator carries
    // `dte/bench.zig` so it has to provide the option module.
    //
    // **Intent: aggregator runs in smoke mode.** TB's `b.args`
    // populates from `zig build test -- "benchmark: name"`-style
    // invocations; ours doesn't because `unit_test_binary` is an
    // install-only step (`addInstallArtifact`, not `addRunArtifact`),
    // so `b.args` is empty here regardless of how `zig build` was
    // invoked. Result: `test_options.benchmark` is always false,
    // bench files always run their smoke variant inside
    // `unit-test` — the desired behavior. The TB-style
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
    compile_add(b, unit_test_binary);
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
    const tidy_tests = test_add(b, .{
        .name = "tidy-test",
        .root_source_file = b.path("src/tidy.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    tidy_tests.root_module.addImport("stdx", options.stdx_module);
    const run_tidy_tests = test_run(b, tidy_tests, "tidy");
    steps.tidy.dependOn(&run_tidy_tests.step);
}

/// TB-shape integration tests that spawn the pre-built kissly
/// binary and assert CLI/binary-shape properties (boots, listens,
/// serves, exits clean). Mirrors `tigerbeetle/src/integration_tests.zig`
/// + `tigerbeetle/build.zig:991-1018`.
///
/// The test binary itself contains no kissly code; it spawns
/// `./kissly`. Handler-pipeline coverage does NOT live here —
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
        benchmark_exe: *std.Build.Step.Compile,
        build_options: *std.Build.Step.Options,
        /// Null: every test.
        test_filter: ?[]const u8,
    },
) void {
    const integration_tests_options = b.addOptions();
    integration_tests_options.addOptionPath("server_exe", options.exe.getEmittedBin());
    integration_tests_options.addOptionPath(
        "benchmark_exe",
        options.benchmark_exe.getEmittedBin(),
    );
    const packs_exe = integration_packs_exe(b, .{
        .target = options.target,
        .optimize = options.optimize,
        .stdx_module = options.stdx_module,
        .build_options = options.build_options,
    });
    integration_tests_options.addOptionPath("server_packs_exe", packs_exe.getEmittedBin());
    // The TypeScript example's: a server that starts processes for its
    // handlers, which the shop's, all in Zig, does not.
    const handlers_exe = build_project.server_add(b, .{
        .name = "framework-handlers",
        .target = options.target,
        .optimize = options.optimize,
        .stdx_module = options.stdx_module,
        .build_options = options.build_options,
        .project_root = b.path("examples/ecommerce-ts/framework/project.generated.zig"),
    });
    integration_tests_options.addOptionPath("server_handlers_exe", handlers_exe.getEmittedBin());

    const integration_tests = test_add(b, .{
        .name = "test-integration",
        .root_source_file = b.path("src/integration_tests.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .filters = if (options.test_filter) |*name| name[0..1] else &.{},
    });
    integration_tests.root_module.addImport("stdx", options.stdx_module);
    integration_tests.root_module.addOptions("test_options", integration_tests_options);

    const run_integration_tests = test_run(b, integration_tests, "test-integration");
    run_integration_tests.has_side_effects = true;
    // One test is run on the server alone, which its path already names.
    if (options.test_filter == null) run_integration_tests.step.dependOn(steps.install);

    steps.test_integration.dependOn(&run_integration_tests.step);
}

/// The shop's server as one of an application that packs files
/// (`src/integration_packs_project.zig`), for the tests that upload some.
fn integration_packs_exe(b: *std.Build, options: struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    stdx_module: *std.Build.Module,
    build_options: *std.Build.Step.Options,
}) *std.Build.Step.Compile {
    const exe = build_project.server_add(b, .{
        .name = "framework-packs",
        .target = options.target,
        .optimize = options.optimize,
        .stdx_module = options.stdx_module,
        .build_options = options.build_options,
        .project_root = b.path("src/integration_packs_project.zig"),
    });
    // The shop's files are its own, beside its root: a named import.
    const shop = b.createModule(.{ .root_source_file = b.path(project_reference) });
    shop.addImport("stdx", options.stdx_module);
    shop.addImport("host", exe.root_module);
    exe.root_module.import_table.get("project").?.addImport("shop", shop);
    return exe;
}

/// The adapter whose actions are compiled into its program
/// (`packages/zig/`): its test project scanned as one that runs beside
/// its server, the program compiled against it, and the adapter's tests,
/// which start that program too. Working, not official: what is missing
/// is in `packages/zig/README.md`.
fn build_zig_adapter(
    b: *std.Build,
    steps: struct {
        cli: *std.Build.Step,
        test_zig_adapter: *std.Build.Step,
        test_zig_vectors: *std.Build.Step,
        zig_adapter_app: *std.Build.Step,
        test_adapter_replay: *std.Build.Step,
    },
    options: AdapterOptions,
) void {
    const directory = "packages/zig";
    const app = adapter_app(b, .{
        .actions = &.{directory ++ "/app/src"},
        .operations = directory ++ "/app/operations.json",
    }, options);
    // As a server is built, and as it is while an action is written: what
    // an action has on its stack must fit in both.
    var options_release = options;
    options_release.optimize = .ReleaseSafe;
    const program = build_actions.program_add(b, &app, options_release.actions());
    var options_debug = options;
    options_debug.optimize = .Debug;
    const program_debug = build_actions.program_add(b, &app, options_debug.actions());

    // The program of an app that is not in this repository, as the kit
    // builds its app's copy: `packages/zig/adapter.json`, `app`. The kit
    // has scanned it, so what the scan wrote is what is compiled.
    if (options.app != null and options.app_scan != null) {
        const folder = options.app.?;
        const scan_folder = options.app_scan.?;
        const app_given = build_actions.modules_add(b, .{
            .actions = build_actions.copied_folder(b, .{
                .cwd_relative = b.pathJoin(&.{ folder, "src" }),
            }),
            .project = .{
                .cwd_relative = b.pathJoin(&.{ scan_folder, "project.generated.zig" }),
            },
            .table = .{
                .cwd_relative = b.pathJoin(&.{ scan_folder, "actions.generated.zig" }),
            },
        }, options.actions());
        const program_given = build_actions.program_add(b, &app_given, options_release.actions());
        steps.zig_adapter_app.dependOn(&b.addInstallArtifact(program_given, .{}).step);
    } else {
        steps.zig_adapter_app.dependOn(&b.addFail(
            "zig-adapter-app: -Dadapter-app=<the app's folder> and -Dadapter-app-scan=<what " ++
                "the scan wrote>, both whole paths",
        ).step);
    }

    // The first app, written in Zig, and what the replay adds to it, its
    // pages compiled. Its folder is what the adapter's commands are run in.
    const first_app = adapter_app_pages(b, .{
        .actions = &.{ "examples/first-app-zig/src", directory ++ "/test/replay/src" },
        .operations = "src/testdata/adapter_replay/operations.json",
    }, options);
    const first_app_folder = b.addWriteFiles();
    _ = first_app_folder.addCopyFile(
        build_actions.program_add(b, &first_app, options.actions()).getEmittedBin(),
        "framework/bin/actions",
    );
    build_adapter_replay(b, .{
        .cli = steps.cli,
        .test_adapter_replay = steps.test_adapter_replay,
    }, .{
        .target = options.target,
        .optimize = options.optimize,
        .stdx_module = options.stdx_module,
        .build_options = options.build_options,
        .adapter_folder = directory,
        .adapter_app = first_app_folder.getDirectory(),
    });
    // The two are one application: what is no action is the same file.
    for ([_][]const u8{ "schema.sql", "migrations", "tests" }) |path| {
        const same = b.addSystemCommand(&.{
            "diff",
            "-r",
            b.fmt("examples/first-app/{s}", .{path}),
            b.fmt("examples/first-app-zig/{s}", .{path}),
        });
        same.setCwd(b.path("."));
        same.has_side_effects = true;
        same.expectExitCode(0);
        steps.test_zig_adapter.dependOn(&same.step);
    }

    // The tests start the program: where it is, compiled into them.
    const paths = b.addOptions();
    paths.addOptionPath("program", program.getEmittedBin());
    paths.addOptionPath("program_debug", program_debug.getEmittedBin());
    const tests = adapter_tests_add(b, &app, paths, .{ .name = "adapter-test" }, options);
    steps.test_zig_adapter.dependOn(&test_run(b, tests, "test-zig-adapter").step);
    // The same program with only the tests that read the vectors: the kit
    // runs it for each file, five times each, and the others take minutes.
    const vectors_tests = adapter_tests_add(b, &app, paths, .{
        .name = "adapter-vectors-test",
        .filters = &.{ "vectors_test.", "tables_test." },
    }, options);
    steps.test_zig_vectors.dependOn(&test_run(b, vectors_tests, "test-zig-vectors").step);

    // The program beside a server: the test is the server's side.
    const serve_tests = test_add(b, .{
        .name = "adapter-serve-test",
        .root_source_file = b.path("src/adapter_serve_test.zig"),
        .target = options.target,
        .optimize = options.optimize,
        // Its own: it imports the server's files for their code.
        .filters = &.{"serve:"},
    });
    serve_tests.root_module.addImport("stdx", options.stdx_module);
    serve_tests.root_module.addOptions("build_options", options.build_options);
    serve_tests.root_module.addOptions("paths", paths);
    serve_tests.root_module.addImport("project", app.project);
    serve_tests.root_module.addImport("fingerprint", app.fingerprint);
    serve_tests.linkLibC();
    const serve_run = test_run(b, serve_tests, "test-zig-adapter");
    steps.test_zig_adapter.dependOn(&serve_run.step);

    // The kit's app, asked what the kit asks of it. Its registry is the
    // kit's own.
    const kit_app = adapter_app(b, .{
        .actions = &.{directory ++ "/kit_app/src"},
        .operations = "packages/kit/app/operations.json",
    }, options);
    const kit_tests = test_add(b, .{
        .name = "adapter-kit-app-test",
        .root_source_file = b.path(directory ++ "/test/kit_app_test.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    kit_app.imports_add(kit_tests.root_module, options.stdx_module);
    steps.test_zig_adapter.dependOn(&test_run(b, kit_tests, "test-zig-adapter").step);

    const first_app_tests = test_add(b, .{
        .name = "adapter-first-app-test",
        .root_source_file = b.path(directory ++ "/test/first_app_test.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    first_app.imports_add(first_app_tests.root_module, options.stdx_module);
    steps.test_zig_adapter.dependOn(&test_run(b, first_app_tests, "test-zig-adapter").step);

    const fingerprint_tests = test_add(b, .{
        .name = "adapter-fingerprint-test",
        .root_source_file = b.path(directory ++ "/fingerprint.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    fingerprint_tests.root_module.addImport("stdx", options.stdx_module);
    const fingerprint_run = test_run(b, fingerprint_tests, "test-zig-adapter");
    steps.test_zig_adapter.dependOn(&fingerprint_run.step);

    // An action that is not of its shape does not compile, and is told
    // why: each mistake alone, and the words it must be answered with.
    for (adapter_mistakes) |mistake| {
        const name, const words = mistake;
        const refused = b.addObject(.{
            .name = b.fmt("mistake-{s}", .{name}),
            .root_source_file = b.path(directory ++ "/test/mistakes.zig"),
            .target = options.target,
            .optimize = .Debug,
        });
        app.imports_add(refused.root_module, options.stdx_module);
        const which = b.addOptions();
        which.addOption([]const u8, "name", name);
        refused.root_module.addOptions("mistake", which);
        refused.expect_errors = .{ .contains = words };
        steps.test_zig_adapter.dependOn(&refused.step);
    }
}

/// The adapter's tests (`packages/zig/test/adapter_test.zig`) over its test
/// project, all of them or those a filter names.
fn adapter_tests_add(
    b: *std.Build,
    app: *const build_actions.App,
    paths: *std.Build.Step.Options,
    which: struct { name: []const u8, filters: []const []const u8 = &.{} },
    options: AdapterOptions,
) *std.Build.Step.Compile {
    const tests = test_add(b, .{
        .name = which.name,
        .root_source_file = b.path("packages/zig/test/adapter_test.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .filters = which.filters,
    });
    app.imports_add(tests.root_module, options.stdx_module);
    for ([_][]const u8{
        "frames.json",              "param_vectors.json",         "json_vectors.json",
        "answer_vectors.json",      "random_vectors.json",        "query_param_vectors.json",
        "primitives.json",          "row_sets.bin",               "registry_checksum.json",
        "route_match_vectors.json", "route_table_vectors.json",   "method_vectors.json",
        "pack_name_vectors.json",   "worker_result_vectors.json",
    }) |name| {
        tests.root_module.addAnonymousImport(name, .{
            .root_source_file = b.path(b.fmt("packages/vectors/{s}", .{name})),
        });
    }
    tests.root_module.addOptions("paths", paths);
    tests.root_module.addImport("fingerprint", app.fingerprint);
    return tests;
}

/// The application that keeps the record of builds (`packages/compiler/`),
/// built by the CLI of this source as anyone's project is
/// (`src/compiler_app.zig`), and the test that runs it.
fn build_compiler_app(
    b: *std.Build,
    steps: struct {
        cli: *std.Build.Step,
        compiler_app: *std.Build.Step,
        test_compiler_app: *std.Build.Step,
    },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    const cli_exe = b.getInstallPath(cli_install_dir, "kissly");
    const program = b.addExecutable(.{
        .name = "compiler_app",
        .root_source_file = b.path("src/compiler_app.zig"),
        .target = b.graph.host,
        .optimize = options.optimize,
    });
    program.root_module.addImport("stdx", options.stdx_module);
    program.linkLibC();
    compile_add(b, program);
    const make = b.addRunArtifact(program);
    make.addArgs(&.{ cli_exe, b.graph.zig_exe });
    // When `KISSLY_CACHE` names no other. The gates empty it when it is
    // over its bound, with the rest of `.zig-cache`.
    make.addArg(b.pathFromRoot(".zig-cache/tmp/framework-cache"));
    if (b.args) |args| make.addArgs(args);
    make.setCwd(b.path("."));
    // It looks itself whether there is anything to do.
    make.has_side_effects = true;
    make.step.dependOn(steps.cli);
    steps.compiler_app.dependOn(&make.step);

    const test_options = b.addOptions();
    // What `src/project_tests.zig` starts a project with.
    test_options.addOption([]const u8, "cli_exe", cli_exe);
    test_options.addOption([]const u8, "zig_exe", b.graph.zig_exe);
    const tests = test_add(b, .{
        .name = "test-compiler-app",
        .root_source_file = b.path("src/compiler_app_test.zig"),
        .target = options.target,
        .optimize = options.optimize,
        // Its own: `project_tests.zig` is imported for its server.
        .filters = &.{"compiler app"},
    });
    tests.root_module.addImport("stdx", options.stdx_module);
    tests.root_module.addOptions("test_options", test_options);
    tests.root_module.addOptions("build_options", options.build_options);
    link_sqlite(tests);
    tests.linkLibC();
    tree_sitter_link(b, tests);
    client_engine_add(b, tests);
    compile_add(b, tests);
    const run = test_run(b, tests, "test-compiler-app");
    run.has_side_effects = true;
    // As `test-project`'s: it builds a project.
    run.addArg("--time-limit-s=600");
    run.step.dependOn(steps.cli);
    steps.test_compiler_app.dependOn(&run.step);
}

/// The cross-language replay (`src/adapter_replay.zig`): the TypeScript
/// application on a real server, and each CALL it answered given to an
/// adapter. Which adapter is what `options` says and nothing else: its
/// folder, and that of the same application as it was built for it.
fn build_adapter_replay(
    b: *std.Build,
    steps: struct { cli: *std.Build.Step, test_adapter_replay: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
        adapter_folder: []const u8,
        adapter_app: std.Build.LazyPath,
    },
) void {
    const test_options = b.addOptions();
    // What `src/project_tests.zig` starts a project with.
    test_options.addOption([]const u8, "cli_exe", b.getInstallPath(cli_install_dir, "kissly"));
    test_options.addOption([]const u8, "zig_exe", b.graph.zig_exe);
    test_options.addOption([]const u8, "adapter_folder", options.adapter_folder);
    test_options.addOptionPath("adapter_app", options.adapter_app);
    const tests = test_add(b, .{
        .name = "test-adapter-replay",
        .root_source_file = b.path("src/adapter_replay.zig"),
        .target = options.target,
        .optimize = options.optimize,
        // Its own: `project_tests.zig` is imported for its server.
        .filters = &.{"adapter replay"},
    });
    tests.root_module.addImport("stdx", options.stdx_module);
    tests.root_module.addOptions("test_options", test_options);
    tests.root_module.addOptions("build_options", options.build_options);
    tests.linkLibC();
    const run = test_run(b, tests, "test-adapter-replay");
    run.has_side_effects = true;
    // As `test-project`'s: it builds a project.
    run.addArg("--time-limit-s=600");
    run.step.dependOn(steps.cli);
    steps.test_adapter_replay.dependOn(&run.step);
}

/// Each project of the repository built two ways, every file compared
/// (`src/compile_compare.zig`).
fn build_compile_compare(
    b: *std.Build,
    steps: struct { cli: *std.Build.Step, test_compile: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
        /// What scans the projects that are not built by the CLI.
        scanner: *std.Build.Step.Compile,
    },
) void {
    const compare = b.addExecutable(.{
        .name = "compile-compare",
        .root_source_file = b.path("src/compile_compare.zig"),
        .target = options.target,
        // With its checks: what takes long is what it starts.
        .optimize = .Debug,
    });
    compare.root_module.addImport("stdx", options.stdx_module);
    compare.root_module.addOptions("build_options", options.build_options);
    // For the project tests it takes its mistakes and largest projects from.
    const test_options = b.addOptions();
    test_options.addOption([]const u8, "cli_exe", b.getInstallPath(cli_install_dir, "kissly"));
    test_options.addOption([]const u8, "zig_exe", b.graph.zig_exe);
    compare.root_module.addOptions("test_options", test_options);
    compare.linkLibC();
    compile_add(b, compare);

    const run = b.addRunArtifact(compare);
    run.setCwd(b.path("."));
    run.addArg(b.fmt("--cli={s}", .{b.getInstallPath(cli_install_dir, "kissly")}));
    run.addPrefixedFileArg("--scanner=", options.scanner.getEmittedBin());
    run.addArg(b.fmt("--zig={s}", .{b.graph.zig_exe}));
    if (b.args) |args| run.addArgs(args);
    // It runs processes and reads folders no cache knows of.
    run.has_side_effects = true;
    run.step.dependOn(steps.cli);
    steps.test_compile.dependOn(&run.step);
}

/// What SQL the compiler does not know is told, after the call's name
/// (`packages/zig/src/statement.zig`, `sql_known`).
const sql_made_words = ": its SQL is not known when the project is compiled. It has to be, " ++
    "so that nothing a visitor typed can become part of a statement. Write the SQL out, at " ++
    "the call or in a `const`, and give each value as a parameter: `\"... WHERE id = " ++
    "?1\", .{ctx.id}`. A helper that is given SQL says `comptime sql: []const u8`; for one " ++
    "statement or another, write two calls";

/// Each mistake of `packages/zig/test/mistakes.zig`, and its compile
/// error, all of it from "error:" on: the build looks for the end of a
/// line, not for a part of one.
const adapter_mistakes = [_]struct { []const u8, []const u8 }{
    .{
        "route_shape",
        "error: [route] .get_item: it is not a route's shape. It is `pub fn " ++
            "route(params: t.RouteParams, body: []const u8) ?t.Message`; this one is `fn " ++
            "(context.RouteParams) ?context.Message`",
    },
    .{
        "prefetch_row",
        "error: expected type 'storage.QueryType(items.ItemRow)', found " ++
            "'storage.QueryType(mistakes.mistakes.Row)'",
    },
    .{
        "prefetch_anytype",
        "error: [prefetch] .get_item: a parameter of it is `anytype`: say its type. It " ++
            "is `pub fn prefetch(ctx: t.RequestContext(Data), storage: *t.Storage) " ++
            "t.Queries(Prefetch)`; this one is `fn (context.RequestContextType(items.Data), " ++
            "anytype) storage.QueriesType(items.Prefetch)`",
    },
    .{
        "handle_returns",
        "error: [handle] .get_item: it does not return a t.HandleResult. It is `pub fn " ++
            "handle(ctx: t.HandlerContext(Prefetch, Data, Status), db: *t.Db) " ++
            "t.HandleResult`; this one is `fn " ++
            "(context.HandlerContextType(items.Prefetch,items.Data,items.Status), " ++
            "*storage.Db) items.Status`",
    },
    .{
        "render_page",
        "error: [render] .get_item: it returns nothing: what it answers is what it writes on " ++
            "the page. It is `pub fn render(ctx: t.HandlerContext(Prefetch, Data, " ++
            "Status), page: *t.Page) void`; this one is `fn " ++
            "(context.HandlerContextType(items.Prefetch,items.Data,items.Status), " ++
            "*page.Page) []const u8`",
    },
    .{
        "render_markup",
        "error: [render] .get_item: it is not given the page, which it writes its answer on: " ++
            "`page.html(markup, .{});`. It is `pub fn render(ctx: " ++
            "t.HandlerContext(Prefetch, Data, Status), page: *t.Page) void`; this one is " ++
            "`fn (context.HandlerContextType(items.Prefetch,items.Data,items.Status)) " ++
            "[]const u8`",
    },
    // A phase returns no error; which of the four, and where its error goes.
    .{
        "route_error",
        "error: [route] .get_item: a phase returns no error: a helper may, and the phase " ++
            "catches it and returns null for a request that is not to be answered. It is " ++
            "`pub fn route(params: t.RouteParams, body: []const u8) ?t.Message`; this one is " ++
            "`fn (context.RouteParams, []const u8) error{Bad}!?context.Message`",
    },
    .{
        "prefetch_error",
        "error: [prefetch] .get_item: a phase returns no error: a helper may, and the phase " ++
            "catches it and leaves what can fail to the route, which returns null. It is " ++
            "`pub fn prefetch(ctx: t.RequestContext(Data), storage: *t.Storage) " ++
            "t.Queries(Prefetch)`; this one is `fn (context.RequestContextType(items.Data), " ++
            "*storage.Storage) error{Bad}!storage.QueriesType(items.Prefetch)`",
    },
    .{
        "handle_error",
        "error: [handle] .get_item: a phase returns no error: a helper may, and the phase " ++
            "catches it and returns a status, which the render puts in words. It is `pub fn " ++
            "handle(ctx: t.HandlerContext(Prefetch, Data, Status), db: *t.Db) " ++
            "t.HandleResult`; this one is `fn " ++
            "(context.HandlerContextType(items.Prefetch,items.Data,items.Status), " ++
            "*storage.Db) error{Bad}!context.HandleResult`",
    },
    .{
        "render_error",
        "error: [render] .get_item: a phase returns no error: a helper may, and the phase " ++
            "catches it and puts something on the page. It is `pub fn render(ctx: " ++
            "t.HandlerContext(Prefetch, Data, Status), page: *t.Page) void`; this one is " ++
            "`fn (context.HandlerContextType(items.Prefetch,items.Data,items.Status), " ++
            "*page.Page) error{Bad}!void`",
    },
    .{
        "worker_returns",
        "error: [worker] .count_words: it returns `!void`: nothing, or an error, which is a " ++
            "failed run. What it did is the action it names, `t.action.<name>(ctx.id, data);`. " ++
            "It is `pub fn <name>(ctx: t.WorkerContext(Data), db: *t.ReadDb) !void`; this one " ++
            "is `fn (context.WorkerContextType(items.Data), *worker.ReadDb) u32`",
    },
    // SQL that is made while the action runs, in each call that takes SQL.
    .{ "prefetch_sql_made", "error: storage.query" ++ sql_made_words },
    .{ "prefetch_list_sql_made", "error: storage.query_all" ++ sql_made_words },
    .{ "handle_sql_made", "error: db.execute" ++ sql_made_words },
    .{ "handle_sql_made_helper", "error: db.execute" ++ sql_made_words },
    .{ "worker_sql_made", "error: db.query" ++ sql_made_words },
    .{ "worker_list_sql_made", "error: db.query_all" ++ sql_made_words },
    // The compiler's own words.
    .{
        "handle_worker_name",
        "error: no field or member function named 'count_wrods' in " ++
            "'worker.CallsType(.worker)'",
    },
    .{
        "handle_worker_data",
        "error: no field named 'words' in struct 'jobs.Work'",
    },
    .{
        "handle_try",
        "error: expected type 'context.HandleResult', found " ++
            "'error{Overflow,InvalidCharacter}'",
    },
    // A field of the action's own in what the handle returns, or on the
    // context of the phases after it.
    .{
        "handle_note",
        "error: no field named 'note' in struct 'context.HandleResult'",
    },
    .{
        "handle_context_data",
        "error: cannot assign to constant",
    },
    .{
        "handle_context_row",
        "error: cannot assign to constant",
    },
    .{
        "handle_context_field",
        "error: no field named 'note' in struct " ++
            "'context.HandlerContextType(items.Prefetch,items.Data,items.Status)'",
    },
    .{
        "handle_context_pointer",
        "error: [handle] .get_item: its context is not the one its render is given. It is " ++
            "`pub fn handle(ctx: t.HandlerContext(Prefetch, Data, Status), db: *t.Db) " ++
            "t.HandleResult`; this one is `fn " ++
            "(*context.HandlerContextType(items.Prefetch,items.Data,items.Status), " ++
            "*storage.Db) context.HandleResult`",
    },
    .{
        "render_row_mutable",
        "error: the field `name` of the row mistakes.mistakes.RowMutable is a []u8, which no " ++
            "column gives. It is a bool, a whole number of at most 64 bits, a float, text " ++
            "([]const u8), an id (u128), t.Blob, or one of them optional, for a column that " ++
            "may be NULL",
    },
    .{
        "data_mutable",
        "error: a value of type []u8 has no JSON here. It is a bool, a whole number of at most " ++
            "64 bits, an id (u128), a float, text ([]const u8), a list or a struct of these, " ++
            "or one of them optional",
    },
    // No status is written for the action.
    .{ "handle_status", "error: missing struct field: status" },
    .{
        "handle_rows_negative",
        "error: a write's third argument says the rows it changes: `.{ .rows = 1 }`, a whole " ++
            "number of at most 32 bits, `.{ .rows = .any }`, or `.{}` for an INSERT of one " ++
            "row. This is -1",
    },
    .{
        "handle_rows_large",
        "error: a write's third argument says the rows it changes: `.{ .rows = 1 }`, a whole " ++
            "number of at most 32 bits, `.{ .rows = .any }`, or `.{}` for an INSERT of one " ++
            "row. This is 4294967296",
    },
    .{
        "handle_rows_part",
        "error: a write's third argument says the rows it changes: `.{ .rows = 1 }`, a whole " ++
            "number of at most 32 bits, `.{ .rows = .any }`, or `.{}` for an INSERT of one " ++
            "row. This is comptime_float",
    },
    .{
        "handle_rows_word",
        "error: a write's third argument says the rows it changes: `.{ .rows = 1 }`, a whole " ++
            "number of at most 32 bits, `.{ .rows = .any }`, or `.{}` for an INSERT of one " ++
            "row. This is `.all`",
    },
    .{
        "render_status",
        "error: [handle] .get_item: it answers `.not_found`, which " ++
            "mistakes.mistakes.StatusFewer does not have",
    },
    .{
        "render_plain",
        "error: the field `item` of mistakes.mistakes.PrefetchPlain is a u32, which no read " ++
            "gives: write `?Row` for one row, or `[]const Row` for a list. A value that is no " ++
            "row belongs in the route's data",
    },
    .{
        "render_list_mutable",
        "error: the field `item` of mistakes.mistakes.render_list_type.PrefetchList is a " ++
            "[]mistakes.mistakes.Row, which no read gives: write `?Row` for one row, or " ++
            "`[]const Row` for a list. A value that is no row belongs in the route's data",
    },
    .{
        "render_list_optional",
        "error: the field `item` of mistakes.mistakes.render_list_type.PrefetchList is a " ++
            "?[]const mistakes.mistakes.Row, which no read gives: write `?Row` for one row, or " ++
            "`[]const Row` for a list. A value that is no row belongs in the route's data",
    },
    .{
        "render_list_of_text",
        "error: the field `item` of mistakes.mistakes.render_list_type.PrefetchList is a " ++
            "[]const []const u8, which no read gives: write `?Row` for one row, or " ++
            "`[]const Row` for a list. A value that is no row belongs in the route's data",
    },
    .{
        "render_list",
        "error: [prefetch] .get_item: it does not return the reads of the render's Prefetch. It " ++
            "is `pub fn prefetch(ctx: t.RequestContext(Data), storage: *t.Storage) " ++
            "t.Queries(Prefetch)`; this one is `fn (context.RequestContextType(items.Data), " ++
            "*storage.Storage) storage.QueriesType(items.Prefetch)`",
    },
    .{
        "prefetch_list_of_none",
        "error: storage.query_all: a list of at most 0 rows holds none",
    },
    // The words are the compiler's, and the types it names are no names of
    // `t`: each is shown where it is declared, with what it does have.
    .{
        "route_operation",
        "error: enum 'project.generated.Operation' has no member named 'get_itme'",
    },
    .{
        "handle_status_unknown",
        "error: enum 'project.generated.Status' has no member named 'gone'",
    },
    .{
        "handle_random",
        "error: no field or member function named 'uuid' in 'random.Random'",
    },
    .{
        "render_key",
        "error: a field of mistakes.mistakes.PrefetchKey has a name of 256 bytes; the most is " ++
            "255 (prefetch_key_max)",
    },
    .{
        "render_column",
        "error: the field `at` of the row mistakes.mistakes.RowPointer is a *u32, which " ++
            "no column gives. It is a bool, a whole number of at most 64 bits, a float, text " ++
            "([]const u8), an id (u128), t.Blob, or one of them optional, for a column that " ++
            "may be NULL",
    },
};

const AdapterOptions = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    stdx_module: *std.Build.Module,
    build_options: *std.Build.Step.Options,
    scanner: *std.Build.Step.Compile,
    /// The folder of an app to build the program of (`-Dadapter-app`), a
    /// whole path, and the one the scan wrote in (`-Dadapter-app-scan`).
    app: ?[]const u8,
    app_scan: ?[]const u8,

    fn actions(options: AdapterOptions) build_actions.Options {
        return .{
            .target = options.target,
            .optimize = options.optimize,
            .stdx_module = options.stdx_module,
            .build_options = options.build_options,
        };
    }
};

/// Scan an app and make its modules. Its actions are copied into one
/// folder of the build's cache, and the table of them beside the copies:
/// a file imports its neighbours by path, so the table that imports them
/// all is the root of one module with them.
fn adapter_app(
    b: *std.Build,
    source: struct {
        /// The folders of its actions, together one.
        actions: []const []const u8,
        operations: []const u8,
    },
    options: AdapterOptions,
) build_actions.App {
    const copied = b.addWriteFiles();
    for (source.actions) |path| _ = copied.addCopyDirectory(b.path(path), "", .{});
    const actions = copied.getDirectory();

    const scan = b.addRunArtifact(options.scanner);
    scan.setCwd(b.path("."));
    scan.addDirectoryArg(actions);
    scan.addArgs(&.{ "--zig=process", "--registry-check" });
    scan.addPrefixedFileArg("--registry=", b.path(source.operations));
    const project_file = scan.addPrefixedOutputFileArg("--project-zig=", "project.generated.zig");
    _ = scan.addPrefixedOutputFileArg("--manifest=", "manifest.json");
    const table = scan.addPrefixedOutputFileArg("--actions-zig=", "actions.generated.zig");

    return build_actions.modules_add(b, .{
        .actions = actions,
        .project = project_file,
        .table = table,
    }, options.actions());
}

/// The same, with the page step: the actions are scanned and their pages
/// compiled (`src/adapter_scan.zig`), and the program is compiled, and its
/// fingerprint taken, from the copy that step wrote (`framework/run/`),
/// never from the actions as they are written.
fn adapter_app_pages(
    b: *std.Build,
    source: struct { actions: []const []const u8, operations: []const u8 },
    options: AdapterOptions,
) build_actions.App {
    const project = b.addWriteFiles();
    for (source.actions) |path| _ = project.addCopyDirectory(b.path(path), "src", .{});
    _ = project.addCopyFile(b.path(source.operations), "operations.json");

    const scanner = b.addExecutable(.{
        .name = "adapter-scan",
        .root_source_file = b.path("src/adapter_scan.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    scanner.root_module.addImport("stdx", options.stdx_module);
    link_sqlite(scanner);
    tree_sitter_link(b, scanner);
    client_engine_add(b, scanner);
    compile_add(b, scanner);
    const scan = b.addRunArtifact(scanner);
    scan.addDirectoryArg(project.getDirectory());
    const built = scan.addOutputDirectoryArg("project");

    return build_actions.modules_add(b, .{
        .actions = built.path(b, "framework/run"),
        .project = built.path(b, "framework/project.generated.zig"),
        .table = built.path(b, "framework/actions.generated.zig"),
        .folder = "src",
    }, options.actions());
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
        "packages/ts/test/locale_test.ts",
        "packages/ts/test/json_stop_test.ts",
        "packages/ts/test/assert_test.ts",
        "packages/ts/test/packs_test.ts",
        "packages/ts/test/prefetch_capture_test.ts",
        "packages/ts/test/worker_test.ts",
        "packages/ts/test/worker_result_vectors_test.ts",
        "packages/ts/test/action_test.ts",
        "packages/ts/test/worker_run_test.ts",
        "packages/ts/test/serde_params_test.ts",
        "packages/ts/test/rows_test.ts",
        "packages/ts/test/round_trip_test.ts",
        "packages/ts/test/fuzz_test.ts",
        "packages/ts/test/fingerprint_test.ts",
        "packages/ts/test/package_build_test.ts",
        "packages/ts/test/compile_test.ts",
        "packages/ts/test/load_failure_test.ts",
        "packages/ts/test/import_resolution_test.ts",
    }) |test_file| {
        const cmd = b.addSystemCommand(&.{ "npx", "--no", "--", "tsx", test_file });
        steps.test_adapter.dependOn(&cmd.step);
    }

    // The native code, built from its source by this build: a prebuilt
    // one would be testing whatever was compiled last. The request
    // region's poll, and the worker region's calls with the worker host
    // over them (both regions are read through it alone, rule H). And the
    // tests whose handlers write markup: it is searched there (items.ts).
    for ([_][]const u8{
        "packages/ts/test/shm_poll_test.ts",
        "packages/ts/test/worker_slot_test.ts",
        "packages/ts/test/worker_host_test.ts",
        "packages/ts/test/one_processor_test.ts",
        "packages/ts/test/items_test.ts",
        "packages/ts/test/replay_test.ts",
        "packages/ts/test/failure_place_test.ts",
        "packages/ts/test/binding_test.ts",
        // Node's half of the bridge, in smoke mode: it runs, and its
        // answers are whole.
        "packages/ts/test/bridge_benchmark.ts",
    }) |test_file| {
        const native = b.addSystemCommand(&.{ "npx", "--no", "--", "tsx", test_file });
        native.step.dependOn(steps.native_addon);
        steps.test_adapter.dependOn(&native.step);
    }

    // The hand-off's transcript on this tree alone (`scripts --
    // handoff-compare` compares two): it fails when a kind of step or an
    // outcome it must see was never seen, so what the comparison covers
    // cannot shrink unnoticed.
    const transcript = b.addSystemCommand(&.{
        "npx",                                    "--no",     "--",       "tsx",
        "packages/ts/test/handoff_transcript.ts", "--tree=.", "--seed=0", "--steps=20000",
    });
    _ = transcript.addPrefixedOutputFileArg("--out=", "handoff_transcript.jsonl");
    transcript.step.dependOn(steps.native_addon);
    steps.test_adapter.dependOn(&transcript.step);

    // The sidecar itself, on a region this test makes: the limits a
    // handler can meet. It loads the same native code.
    const limits = b.addSystemCommand(&.{
        "npx", "--no", "--", "tsx", "packages/ts/test/sidecar_limits_test.ts",
    });
    limits.step.dependOn(steps.native_addon);
    steps.test_adapter.dependOn(&limits.step);
}

/// The Rust SDK (`packages/rust/sdk/`): on the toolchain
/// `packages/rust/rust-toolchain.toml` pins, refusing any other,
/// `cargo fmt --check`, clippy with every warning an error, and its tests,
/// offline and locked (`src/scripts/test_rust.sh`). Its vector tests read
/// the committed `packages/vectors/`; their freshness is `ci -- scan`'s.
/// The script is given the folder of the core's library, compiled here
/// from this tree's source: the crate's programs link it
/// (`packages/rust/sdk/build.rs`).
fn build_rust_tests(
    b: *std.Build,
    steps: struct { test_rust: *std.Build.Step },
    options: struct {
        target: std.Build.ResolvedTarget,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
    },
) void {
    const run = b.addSystemCommand(&.{ "bash", "src/scripts/test_rust.sh" });
    const run_vectors = b.addSystemCommand(&.{ "bash", "src/scripts/test_rust.sh" });
    // The library is Linux's alone: elsewhere the script has no folder,
    // and says so.
    if (options.target.result.os.tag == .linux) {
        const core = build_project.core_add(b, "sidecar_core", .{
            .target = options.target,
            .stdx_module = options.stdx_module,
            .build_options = options.build_options,
        });
        run.addDirectoryArg(core.getEmittedBinDirectory());
        run_vectors.addDirectoryArg(core.getEmittedBinDirectory());
    }
    run.setName("test_rust.sh");
    run.has_side_effects = true;
    steps.test_rust.dependOn(&run.step);

    // The tests that read the vectors, alone: what the adapter kit runs
    // for each file (`packages/rust/adapter.json`, `vectors`), with the
    // folder to read named in KIT_VECTORS.
    run_vectors.addArg("vectors");
    run_vectors.setName("test_rust.sh vectors");
    run_vectors.has_side_effects = true;
    b.step(
        "test-rust-vectors",
        "Run only the Rust SDK's tests that read the vectors (KIT_VECTORS, or packages/vectors)",
    ).dependOn(&run_vectors.step);

    // The program of an app's Rust actions, as the kit builds its app's
    // copy (`packages/rust/adapter.json`, `app`): the scan wrote the
    // package, and the Rust compiler is given it with the core to link.
    const app_step = b.step(
        "rust-adapter-app",
        "Build the program of an app's Rust actions, scanned already (-Drust-app)",
    );
    const app_scan = b.option(
        []const u8,
        "rust-app",
        "For rust-adapter-app: the folder the scan wrote its files in, a whole path.",
    );
    if (app_scan != null and options.target.result.os.tag == .linux) {
        const core = build_project.core_add(b, "sidecar_core", .{
            .target = options.target,
            .stdx_module = options.stdx_module,
            .build_options = options.build_options,
        });
        const app = b.addSystemCommand(&.{ "bash", "src/scripts/rust_app.sh" });
        app.addDirectoryArg(core.getEmittedBinDirectory());
        app.addArg(app_scan.?);
        app.setName("rust_app.sh");
        app.has_side_effects = true;
        app_step.dependOn(&app.step);
    } else {
        app_step.dependOn(&b.addFail(
            "rust-adapter-app: -Drust-app=<what the scan wrote>, a whole path, on Linux",
        ).step);
    }
}

/// The script that installs `kissly` on a person's machine
/// (`src/scripts/install.sh`), against a server of files on this one: what
/// it puts in place, and every machine and download it refuses
/// (`src/scripts/install_test.ts`). It needs no build and no network.
fn build_install_tests(b: *std.Build, steps: struct { test_install: *std.Build.Step }) void {
    const run = b.addSystemCommand(&.{
        "npx", "--no", "--", "tsx", "src/scripts/install_test.ts",
    });
    run.setName("install_test.ts");
    run.has_side_effects = true;
    steps.test_install.dependOn(&run.step);
}

/// Each SDK's calls, held to the one list of them
/// (`packages/vectors/surface.json`), and the check held to what it is
/// there to catch. It reads the TypeScript SDK with the TypeScript
/// compiler the repository's lockfile installed, and the Rust SDK with
/// the pinned toolchain's rustdoc; with either missing it fails.
fn build_surface_check(b: *std.Build, steps: struct { test_surface: *std.Build.Step }) void {
    var before: ?*std.Build.Step = null;
    for ([_][]const u8{ "surface_check.ts", "surface_check_test.ts" }) |name| {
        const run = b.addSystemCommand(&.{ "npx", "--no", "--", "tsx" });
        run.addArg(b.fmt("src/scripts/{s}", .{name}));
        run.setName(name);
        run.has_side_effects = true;
        // One after the other: each fails with its own words.
        if (before) |step| run.step.dependOn(step);
        before = &run.step;
        steps.test_surface.dependOn(&run.step);
    }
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
/// the installed `fuzz` writes them, from a seed the test prints.
/// parse5 is that test's alone, from the root's node_modules (`npm ci`).
fn build_client_tests(
    b: *std.Build,
    steps: struct {
        install: *std.Build.Step,
        test_client: *std.Build.Step,
        native_addon: *std.Build.Step,
    },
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
    // The tests' own connection to a browser.
    const socket = b.addSystemCommand(&.{ "node", "packages/client/test/socket_test.js" });
    socket.setName("client socket");
    socket.has_side_effects = true;
    socket.step.dependOn(&wire.step);
    const chromium = b.addSystemCommand(&.{ "node", "packages/client/test/browser_test.js" });
    chromium.setName("client browser: chromium");
    chromium.has_side_effects = true;
    chromium.step.dependOn(&socket.step);
    // The stand-in's pages are written on the SDK's own page (test/sdk.js),
    // whose markup is searched in the native addon.
    chromium.step.dependOn(steps.native_addon);
    const firefox = b.addSystemCommand(&.{
        "node", "packages/client/test/browser_test.js", "--browser=firefox",
    });
    firefox.setName("client browser: firefox");
    firefox.has_side_effects = true;
    firefox.step.dependOn(&chromium.step);
    steps.test_client.dependOn(&firefox.step);
    // The page process of `kissly check` (packages/pages/), alone: the
    // test is its network and its clock. jsdom is its one package, from
    // the root's node_modules (`npm ci`).
    const check_pages = b.addSystemCommand(&.{ "node", "packages/pages/test/pages_test.mjs" });
    check_pages.setName("check pages");
    check_pages.has_side_effects = true;
    check_pages.step.dependOn(&firefox.step);
    steps.test_client.dependOn(&check_pages.step);
    // The fuzz binaries are the reference project's (`build_fuzz`).
    if (!project_is_reference(b)) return;

    const pages = b.addSystemCommand(&.{
        "node",
        "packages/client/test/pages_test.js",
        b.getInstallPath(.bin, "fuzz"),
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
        .name = "server",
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
        // `test` in four parts of about as long, each for a machine of
        // its own in CI. Each step of `test` is in one of the four.
        @"test-unit", // The scan and what is generated, unit tests.
        @"test-sim", // The simulations, adapter tests, fuzz smoke, bench.
        @"test-compile", // Every project built two ways.
        @"test-compile-app", // packages/compiler run, and as the second way.
        fuzz, // Fuzz smoke + commit-SHA seeded fuzz run.
        clients, // Example project tests (adapter + integration), the browser engine.
        // `clients` without test-project, which CI divides over machines
        // of its own (`-Dtest-project-part=`).
        examples,
        // The canonical scan and its freshness check, alone: part of
        // `test`, and run by `src/scripts/gates.sh`, which runs the
        // rest of `test` gate by gate.
        scan,
        default, // smoke + test + clients.
        all,
    };

    const mode: CIMode = if (b.args) |args| mode: {
        if (args.len != 1) {
            const usage = "ci: expected 1 argument " ++
                "(smoke|test|test-unit|test-sim|test-compile|test-compile-app|fuzz|clients|" ++
                "examples|scan)";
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
            "-Dproject=examples/ecommerce-ts/framework/project.generated.zig",
        });
        build_ci_step(b, step_ci, &.{"tidy"});
        build_ci_script(b, step_ci, options.scripts, &.{"--help"}, options.zig_exe);
    }

    const test_unit = default or mode == .@"test" or mode == .@"test-unit";
    const test_sim = default or mode == .@"test" or mode == .@"test-sim";
    const test_compile = default or mode == .@"test" or mode == .@"test-compile";
    const test_compile_app = default or mode == .@"test" or mode == .@"test-compile-app";

    if (test_unit or mode == .scan) {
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

        // The same for the page of what `check` refuses a test for.
        const check_errors = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "check-errors" });
        check_errors.setName("check-errors");
        check_errors.has_side_effects = true;
        const check_errors_freshness = b.addSystemCommand(&.{
            "git",
            "diff",
            "--exit-code",
            "docs/guide/testing-errors.md",
            "src/testdata/check_refusals.txt",
        });
        check_errors_freshness.setName("freshness check: check's errors");
        check_errors_freshness.step.dependOn(&check_errors.step);
        step_ci.dependOn(&check_errors_freshness.step);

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
        // (`dte/rust_constants.zig`), and the core's C header
        // (`sidecar_core.zig`) with its structures for the Rust SDK
        // (`sidecar_core_rust.zig`).
        const vectors = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "vectors" });
        vectors.setName("vectors");
        vectors.has_side_effects = true;
        const vectors_freshness = b.addSystemCommand(&.{
            "git",
            "diff",
            "--exit-code",
            "packages/vectors",
            "packages/rust/sdk/src/protocol_generated.rs",
            "packages/rust/sdk/src/binding_generated.rs",
            "packages/core/sidecar_core.h",
        });
        vectors_freshness.setName(
            "freshness check: packages/vectors, the Rust SDK's generated files, sidecar_core.h",
        );
        vectors_freshness.step.dependOn(&vectors.step);
        step_ci.dependOn(&vectors_freshness.step);
    }

    if (test_unit) {
        // Unit tests.
        build_ci_step(b, step_ci, &.{"unit-test"});
        // The core as a library, between separate processes
        // (`build_core`): the everyday count, and every planted fault.
        build_ci_step(b, step_ci, &.{"test-transfer"});
    }

    if (test_compile) {
        // Every project built two ways (`build_compile_compare`). Once: the
        // files a build writes are the same on every processor, so CI's job
        // on arm64 has no such part. `--release`: some thousand builds are
        // made here, one of a thousand actions takes many times as
        // long with a debug CLI, and this is the CLI that is handed out.
        build_ci_step(b, step_ci, &.{ "--release", "test-compile" });
    }

    if (test_compile_app) {
        // The application that is to be the second of the two ways, by its
        // own check and by the orchestrator.
        build_ci_step(b, step_ci, &.{ "--release", "test-compiler-app" });
        // And as the second way: it is built by then, and is not again.
        build_ci_step(b, step_ci, &.{ "--release", "test-compile", "--", "--second=app" });
    }

    if (test_sim) {
        // Simulation tests.
        build_ci_step(b, step_ci, &.{"test"});
        // The sidecar simulation: the server against a simulated
        // sidecar, built from the TypeScript example's project. A
        // compile error in it stayed on main for five days while CI
        // did not run it (docs/plans/todo.md, 2026-12-22).
        build_ci_step(b, step_ci, &.{"test-sidecar"});
        // Cross-language adapter tests (Level 1: binary protocol boundary).
        // They read the vectors that are committed (`packages/vectors/`).
        build_ci_step(b, step_ci, &.{"test-adapter"});
        // The Zig sidecar's adapter, over a project of its own.
        build_ci_step(b, step_ci, &.{"test-zig-adapter"});
        // The TypeScript application's CALLs, answered by that adapter.
        build_ci_step(b, step_ci, &.{"test-adapter-replay"});
        build_ci_step(b, step_ci, &.{"test-install"});
        // Fuzz smoke — Linux-only for now (replay fuzzer has macOS file IO issues).
        // Fuzz smoke — all fuzzers use SimIO/FuzzIO, no platform-specific syscalls.
        build_ci_step(b, step_ci, &.{ "fuzz", "--", "smoke" });
        // Scripts help (verifies scripts compile).
        build_ci_script(b, step_ci, options.scripts, &.{"--help"}, options.zig_exe);
        // Benchmark pipeline probe — runs every primitive + pipeline
        // bench end-to-end on the CI runner. NOT a regression gate
        // (assert_budget fires only in smoke mode, inside unit-test);
        // this confirms the bench pipeline builds and executes on
        // ubuntu-22.04. Phase F recalibrates budgets against output
        // from this exact runner class. In this half because it is the
        // shorter one.
        build_ci_step(b, step_ci, &.{"bench"});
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

    const clients = default or mode == .clients;
    if (clients or mode == .examples) {
        // Example project integration test (Level 2: full handler logic).
        // ci.zig builds the CLI + symlinks it before running examples.
        build_ci_script(b, step_ci, options.scripts, &.{"ci"}, options.zig_exe);
        // The browser engine, in the Chrome and the Firefox GitHub's
        // Ubuntu runner has, and the pages the client's build accepts,
        // read by parse5.
        build_ci_step(b, step_ci, &.{"test-client"});
    }
    if (mode == .examples) {
        // The simulated server beside the production server, on the
        // example the script above builds. `test-project` has it too,
        // but not a part of it.
        build_ci_step(b, step_ci, &.{"test-production"});
    }

    if (clients) {
        // A new user's path end to end: scaffold, compile the project's
        // own server, run it with the real sidecar.
        build_ci_step(b, step_ci, &.{"test-project"});
    }
}

/// Microbenchmark sources, compiled twice each:
///   - smoke: small inputs, silent, assert_budget fires. Part of unit-test.
///   - real:  large inputs, prints. Part of `zig build bench`.
///
/// SQLite is linked into every bench artifact uniformly, matching all
/// other artifacts in this build. Primitive benches (aegis_checksum,
/// hmac_session, etc.) don't import storage today, but the framework will
/// use SQLite for persistent internal state (replay state, audit logs,
/// rate limiting, idempotency keys) — bundling it everywhere keeps build
/// configuration uniform and avoids "I forgot to flip the flag" gotchas.
/// TB-shape: one binary, same dependencies everywhere; no "lite" variants.
fn build_bench(
    b: *std.Build,
    steps: struct {
        unit_test: *std.Build.Step,
        bench: *std.Build.Step,
        /// The bridge's benchmark and no other: what
        /// `scripts -- bridge-compare` runs at the base and at the head.
        bench_bridge: *std.Build.Step,
        bridge_count: *std.Build.Step,
        native_addon: *std.Build.Step,
    },
    options: struct {
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.OptimizeMode,
        stdx_module: *std.Build.Module,
        build_options: *std.Build.Step.Options,
        /// Null: every test. The smoke runs are no named test's.
        test_filter: ?[]const u8,
    },
) void {
    if (!project_is_reference(b)) return;

    // Node's half of the bridge (packages/ts/test/bridge_benchmark.ts),
    // through the addon this build compiles. Its smoke run is one of
    // `test-adapter`'s. tsx: the repository's own (`build_adapter_tests`).
    const bench_node = b.addSystemCommand(&.{
        "npx",                                  "--no",        "--", "tsx",
        "packages/ts/test/bridge_benchmark.ts", "--benchmark",
    });
    bench_node.step.dependOn(steps.native_addon);
    bench_node.has_side_effects = true;
    steps.bench.dependOn(&bench_node.step);

    const bench_sources = [_][]const u8{
        "src/state_machine_benchmark.zig",
        "src/aegis_checksum_benchmark.zig",
        "src/hmac_session_benchmark.zig",
        "src/wal_parse_benchmark.zig",
        "src/route_match_benchmark.zig",
        "src/pack_name_benchmark.zig",
        "src/bridge_benchmark.zig",
    };

    const bench_smoke_options = b.addOptions();
    bench_smoke_options.addOption(bool, "benchmark", false);

    const bench_real_options = b.addOptions();
    bench_real_options.addOption(bool, "benchmark", true);

    for (bench_sources) |src| {
        const bench_smoke = test_add(b, .{
            .root_source_file = b.path(src),
            .target = options.target,
            .optimize = options.optimize,
        });
        bench_smoke.root_module.addImport("stdx", options.stdx_module);
        project_add(b, bench_smoke, options.stdx_module);
        bench_smoke.root_module.addOptions("build_options", options.build_options);
        bench_smoke.root_module.addOptions("test_options", bench_smoke_options);
        link_sqlite(bench_smoke);
        if (options.test_filter == null) {
            const run_bench_smoke = test_run(b, bench_smoke, "unit-test");
            run_bench_smoke.setEnvironmentVariable("ZIG_EXE", b.graph.zig_exe);
            steps.unit_test.dependOn(&run_bench_smoke.step);
        }

        const bench_real = test_add(b, .{
            .root_source_file = b.path(src),
            .target = options.target,
            .optimize = options.optimize,
        });
        bench_real.root_module.addImport("stdx", options.stdx_module);
        project_add(b, bench_real, options.stdx_module);
        bench_real.root_module.addOptions("build_options", options.build_options);
        bench_real.root_module.addOptions("test_options", bench_real_options);
        link_sqlite(bench_real);
        const bench_run = test_run(b, bench_real, "bench");
        bench_run.has_side_effects = true;
        steps.bench.dependOn(&bench_run.step);
        if (std.mem.eql(u8, src, "src/bridge_benchmark.zig")) {
            steps.bench_bridge.dependOn(&bench_run.step);
        }
    }

    // The same file as a program: the parts at a fixed load, for an
    // instruction counter (`scripts -- bridge-compare`).
    {
        const count = b.addExecutable(.{
            .name = "bridge-count",
            .root_source_file = b.path("src/bridge_benchmark.zig"),
            .target = options.target,
            .optimize = options.optimize,
        });
        count.root_module.addImport("stdx", options.stdx_module);
        project_add(b, count, options.stdx_module);
        count.root_module.addOptions("build_options", options.build_options);
        count.root_module.addOptions("test_options", bench_real_options);
        link_sqlite(count);
        steps.bridge_count.dependOn(&b.addInstallArtifact(count, .{}).step);
    }
}
