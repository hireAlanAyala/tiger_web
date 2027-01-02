//! Two ways to build a project leave the same files: `zig build test-compile`.
//!
//! A way is what makes a project's files from its source (`Way`). Each is
//! run as the program a developer is handed (`zig-out/dist`), in the
//! project's folder, as `build` and as `dev`; it stops before the server
//! is compiled (`product.env_generate_only`). Everything each left is then
//! compared: every file of the folder, the source too, byte by byte, what
//! was printed, and how it ended. Nothing is left out and nothing is made
//! alike first. A difference between two runs of one way is a finding
//! about that way, and is mended there.
//!
//! Both ways are today's scanner unless `--second=app` is given, so what is
//! proved is that a build is the same twice, and that this program would see
//! one that is not. With it the second way is the application
//! (`compile_compare_app.zig`): it makes the two generated files it can, and
//! each sample it does not take is named.
//!
//! That it would is asked of it at each run (`Damage`): six faults are
//! planted in what the second way left, one at a time, and each must be
//! seen, and be the one thing seen.
//!
//! Then the same in a folder that was built before (`Series`): a project
//! is changed a little and built again, many times in one folder, and each
//! build is compared with one from nothing of the same source. A file that
//! an earlier build left is seen there. Some of those builds are killed
//! at a moment drawn from the seed: the source must be as it was, and the
//! next build must be whole. With the application, its server is killed in
//! the middle of some builds too, and started again on the data it left.
//!
//! The samples are one list (`compile_compare_samples.zig`). Each says how
//! its build ends, so two ways that both fail for a reason of this machine
//! are not taken for two that agree.
//!
//!     ./zig/zig build test-compile
//!     ./zig/zig build test-compile -- --sample=examples/first-app
//!     ./zig/zig build test-compile -- --sample=examples/first-app --damage=file_missing
//!     ./zig/zig build test-compile -- --sample=examples/first-app --seed=1 --edits=14
//!     ./zig/zig build test-compile -- --quick
//!     ./zig/zig build test-compile -- --second=app
//!     ./zig/zig build test-compile -- --second=app --quick
//!
//! Not in `fuzzers.zig` nor `cfo.zig`: a fuzzer there is one process, and
//! this starts thousands. `test-transfer` is the precedent.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const stdx = @import("stdx");

const compare_app = @import("compile_compare_app.zig");
const diagnostic = @import("build_diagnostic.zig");
const edits_make = @import("compile_compare_edits.zig");
const product = @import("product.zig");
const mistakes_typescript = @import("project_tests_mistakes.zig");
const mistakes_zig = @import("project_tests_zig_mistakes.zig");
const samples_list = @import("compile_compare_samples.zig");
const tree = @import("compile_compare_tree.zig");

const Sample = samples_list.Sample;
const Difference = tree.Difference;
const Edits = edits_make.Edits;

comptime {
    // It starts a process group and kills it.
    assert(builtin.os.tag == .linux);
}

/// What makes a project's files: a value of `product.env_compile_with`
/// (`CompileWith` in cli.zig).
const Way = enum { scanner, app };

const way_first: Way = .scanner;

/// How a project is built: the two differ in what they write
/// (`annotation_client.Options`).
const Mode = enum { build, dev };

/// A fault planted in what the second way left (`Damage.plant`), which the
/// comparison must see. Each is one a second way could make.
const Damage = enum {
    /// One byte of a generated file.
    byte_changed,
    file_missing,
    file_more,
    /// One line of what the build said.
    line_dropped,
    /// A refused build that ended as one that passed.
    exit_code_zero,
    /// Two actions with each other's numbers.
    numbers_swapped,

    const byte_path = "framework/manifest.json";
    const missing_path = "framework/project.generated.zig";
    const more_path = "framework/run/more.js";
    const numbers_path = "operations.json";

    /// A sample that has what the damage is done to.
    fn sample_name(damage: Damage) []const u8 {
        return switch (damage) {
            .byte_changed, .file_missing, .file_more, .numbers_swapped => "examples/first-app",
            .line_dropped, .exit_code_zero => "mistakes/ts/01-annotation_not_read",
        };
    }

    fn plant(damage: Damage, arena: std.mem.Allocator, built: std.fs.Dir, ended: *Ended) !void {
        switch (damage) {
            .byte_changed => {
                const text = try built.readFileAlloc(arena, byte_path, tree.file_size_max);
                text[text.len / 2] ^= 1;
                try built.writeFile(.{ .sub_path = byte_path, .data = text });
            },
            .file_missing => try built.deleteFile(missing_path),
            .file_more => try built.writeFile(.{ .sub_path = more_path, .data = "" }),
            .line_dropped => {
                const first = std.mem.indexOfScalar(u8, ended.stderr, '\n') orelse
                    return error.NothingToDamage;
                ended.stderr = ended.stderr[first + 1 ..];
            },
            .exit_code_zero => {
                if (ended.code() != 1) return error.NothingToDamage;
                ended.term = .{ .Exited = 0 };
            },
            .numbers_swapped => {
                const text = try built.readFileAlloc(arena, numbers_path, tree.file_size_max);
                // Two that are there, each once: `: 1,` and `: 2,`.
                const one = std.mem.indexOf(u8, text, ": 1,") orelse return error.NothingToDamage;
                const two = std.mem.indexOf(u8, text, ": 2,") orelse return error.NothingToDamage;
                text[one + 2] = '2';
                text[two + 2] = '1';
                try built.writeFile(.{ .sub_path = numbers_path, .data = text });
            },
        }
    }

    /// Whether what was seen is the damage and nothing else.
    fn seen(damage: Damage, compared: *const Compared) bool {
        const ends_same = std.meta.eql(compared.a.term, compared.b.term);
        const stderr_same = compared.stderr == null;
        if (compared.stdout != null) return false;
        switch (damage) {
            .line_dropped => return !stderr_same and ends_same and compared.files.len == 0,
            .exit_code_zero => return !ends_same and stderr_same and compared.files.len == 0,
            else => {},
        }
        if (!ends_same or !stderr_same or compared.files.len != 1) return false;
        const file = &compared.files[0];
        return switch (damage) {
            .byte_changed => file.what == .text and std.mem.eql(u8, file.path, byte_path),
            .file_missing => file.what == .only_a and std.mem.eql(u8, file.path, missing_path),
            .file_more => file.what == .only_b and std.mem.eql(u8, file.path, more_path),
            .numbers_swapped => file.what == .text and std.mem.eql(u8, file.path, numbers_path),
            .line_dropped, .exit_code_zero => unreachable, // Answered above.
        };
    }
};

/// How many builds run at once: as many as there are processors, and no
/// more than this. Each holds some 100 MB and most of one processor; with
/// more, a desk's computer has no room for what else runs on it.
const jobs_max = 8;

/// How long one build may take before it is killed and the run fails. The
/// largest sample takes about 20 s alone (`project_tests_size.zig`), and
/// several times that beside seven others. As long as one test may take
/// (`test_runner.zig`).
const build_time_max_ms = 5 * std.time.ms_per_min;

/// The most bytes a build prints on one stream. An error is a screen, and
/// a build shows at most `diagnostic.errors_max` of them.
const printed_max = 4 * 1024 * 1024;

/// How many samples with a fault are shown in full, and how many files of
/// each: the first ones say what is wrong, and one cause makes hundreds.
/// The rest are counted.
const samples_shown_max = 10;
const files_shown_max = 3;

/// A project built again and again in one folder, by the name of its
/// sample.
const Series = struct {
    sample: []const u8,
    language: samples_list.Language,
    builds: u32 = series_builds,
    quick: bool = false,
};

const series_all = [_]Series{
    // First, as the largest sample is: one of its builds takes as long as
    // twenty of another's.
    .{ .sample = samples_list.largest, .language = .ts, .builds = series_builds_largest },
    .{ .sample = "examples/first-app", .language = .ts, .quick = true },
    .{ .sample = "examples/first-app-zig", .language = .zig, .quick = true },
    .{ .sample = "examples/ecommerce-ts", .language = .ts },
    .{ .sample = "examples/first-feature", .language = .ts },
    .{ .sample = "examples/files", .language = .ts },
    .{ .sample = "examples/one-part", .language = .ts },
    .{ .sample = "examples/recipes/ask-dont-trust", .language = .ts },
    .{ .sample = "examples/recipes/chaining-actions", .language = .ts },
    .{ .sample = "examples/recipes/keep-old-promises", .language = .ts },
    .{ .sample = "examples/recipes/one-source-of-truth", .language = .ts },
    // No example is in Rust, and these have workers and a cron.
    .{ .sample = "src/testdata/zig_workers", .language = .zig },
    .{ .sample = "src/testdata/rust_workers", .language = .rust },
};

/// How many builds a series has: enough for each kind of change some
/// times over, and for a killed build now and then (`cut_chance`). The
/// whole run is to stay under ten minutes on GitHub's machines; when it
/// does not, this falls, never a sample. At night there are more
/// (`seeds.yml`).
const series_builds = 40;
const series_builds_quick = 30;
/// Of the largest sample: with more, its one series is what the whole run
/// waits for, and its changes are the same kinds as every other's.
const series_builds_largest = 8;

/// What a used folder is known to hold that one from nothing does not:
/// faults that this program found, each with its entry in
/// docs/plans/todo.md. Each is counted and said at every run, and any
/// other difference fails it. One goes when its fault is mended.
const FaultKnown = enum {
    assets_empty,
    rust_copies_kept,
    file_half_written,

    fn words(fault: FaultKnown) []const u8 {
        return switch (fault) {
            .assets_empty => "framework/assets stays, empty, when the last file of assets/ " ++
                "is deleted",
            .rust_copies_kept => "framework/rust/src keeps the copy and the glue of a file of " ++
                "src/ that is gone",
            .file_half_written => "a file that a killed build was writing stays, under a " ++
                "name of random letters",
        };
    }

    /// `killed`: whether a build of this folder was killed before.
    fn of(difference: *const Difference, killed: bool) ?FaultKnown {
        const kind = switch (difference.what) {
            .only_b => |kind| kind,
            else => return null,
        };
        const path = difference.path;
        // A file in it would be a difference of its own.
        if (kind == .directory and std.mem.eql(u8, path, "framework/assets")) return .assets_empty;
        // `src/main.rs` is written by every build, and names the files it reads.
        if (std.mem.startsWith(u8, path, "framework/rust/src/")) return .rust_copies_kept;
        if (!killed or kind != .file) return null;
        if (!std.mem.startsWith(u8, path, "framework/")) return null;
        // As `std.fs.AtomicFile` names a file until it is whole.
        const name = std.fs.path.basename(path);
        const name_len = std.fs.base64_encoder.calcSize(std.fs.AtomicFile.random_bytes_len);
        if (name.len != name_len) return null;
        for (name) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return null;
        }
        return .file_half_written;
    }
};

/// The seed of every run. A full run has a second one, new each time.
const seed_fixed = 1;

/// How often a build of a series is killed: three of the quick thirty.
const cut_chance = stdx.PRNG.ratio(1, 10);
/// The moment is this part of how long the same build took from nothing, or
/// of how often the last build asked the application.
const cut_parts = 1024;
/// With the application more are, half of them at a request: few builds of
/// the quick form ask it, as a third of its builds is refused.
const cut_chance_app = stdx.PRNG.ratio(1, 5);
/// And how often its server is killed in the middle of one.
const server_cut_chance = stdx.PRNG.ratio(1, 5);
/// How many builds the series with a stale answer in it may take to show
/// it. A change that is not in the project file shows nothing.
const stale_builds_max = 20;

const work_path = ".zig-cache/tmp/test-compile";
const kinds_not_reached_path = work_path ++ "-kinds-not-reached.txt";
const kinds_path = "src/testdata/compile_compare_kinds.txt";

const CLIArgs = struct {
    /// The command as a developer has it.
    cli: []const u8,
    /// What this repository's own build scans with.
    scanner: []const u8,
    /// The pinned compiler, for what asks for it.
    zig: []const u8,
    /// What the first way is compared with.
    second: Way = .scanner,
    /// One sample, by its name.
    sample: ?[]const u8 = null,
    /// Left in what the second way made of every sample: the run fails, and
    /// shows what a difference looks like.
    damage: ?Damage = null,
    /// Not the samples, but the series of this seed alone: the sample's,
    /// or each one.
    seed: ?u64 = null,
    /// With a seed: how many builds a series has.
    edits: ?u32 = null,
    /// The samples but the largest, which takes longer than all others:
    /// `gates.sh --quick`; and few small changes, of two projects. With the
    /// application, those changes alone.
    quick: bool = false,
};

pub fn main() !u8 {
    var gpa_state = std.heap.GeneralPurposeAllocator(.{ .thread_safe = true }){};
    defer assert(gpa_state.deinit() == .ok);

    const gpa = gpa_state.allocator();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var args = try std.process.argsWithAllocator(arena);
    const cli_args = stdx.flags(&args, CLIArgs);

    // Another run in this tree has the same folder: this one waits for it.
    try std.fs.cwd().makePath(work_path);
    const lock = try std.fs.cwd().createFile(work_path ++ ".lock", .{ .truncate = false });
    defer lock.close();

    try lock.lock(.exclusive);
    // Emptied here and not at the end of the run before, which may have
    // been killed.
    try std.fs.cwd().deleteTree(work_path);
    try std.fs.cwd().makePath(work_path);
    defer std.fs.cwd().deleteTree(work_path) catch {};

    var run = try Run.init(gpa, arena, &cli_args);
    defer run.deinit();

    // Not in `init`: the application is given what is in `run`.
    if (cli_args.second == .app) try run.app_start(arena);
    return if (try run.all(arena)) 0 else 1;
}

/// How a build ended, and what it printed.
const Ended = struct {
    term: std.process.Child.Term,
    stdout: []const u8,
    stderr: []const u8,

    /// As a shell says it: a signal's number is added to 128.
    fn code(ended: *const Ended) u32 {
        return switch (ended.term) {
            .Exited => |exit_code| exit_code,
            .Signal => |signal| 128 + signal,
            .Stopped, .Unknown => unreachable, // Waited for to its end.
        };
    }
};

/// What the series have found so far.
const SeriesCounts = struct {
    builds: u32 = 0,
    refused: u32 = 0,
    /// Refused builds after which `framework/` was not as before them.
    refused_changed: u32 = 0,
    cuts: u32 = 0,
    /// Killed before it ended by itself.
    cuts_early: u32 = 0,
    different: u32 = 0,
    /// How many builds had each.
    known: std.EnumArray(FaultKnown, u32) = .initFill(0),
    app: SeriesAppCounts = .{},
    /// The series that took longest: one is never shared between processors,
    /// so the whole run is no shorter than it.
    longest: []const u8 = "",
    longest_ms: u64 = 0,
};

/// And of the application, when it is the second way.
const SeriesAppCounts = struct {
    /// Builds whose two generated files it made.
    made: u32 = 0,
    /// By its own counts.
    files_sent: u32 = 0,
    files_known: u32 = 0,
    /// Builds killed after they had asked it, and before they ended.
    cuts_asking: u32 = 0,
    /// Builds in the middle of which its server was killed.
    server_cuts: u32 = 0,
};

/// What the samples showed of the application, each counted once for each
/// mode it is built in.
const AppCounts = struct {
    same: u32 = 0,
    refused: u32 = 0,
    faults: u32 = 0,
    /// By the application's own counts.
    files_sent: u32 = 0,
    files_known: u32 = 0,
    /// The samples it does not take: a line each.
    not_yet: std.ArrayListUnmanaged(u8) = .{},
    not_yet_count: u32 = 0,
};

/// What is the same for every sample, and what they have found so far.
const Run = struct {
    gpa: std.mem.Allocator,
    cli_args: *const CLIArgs,
    cli: []const u8,
    scanner: []const u8,
    work: std.fs.Dir,
    bases: samples_list.Bases,
    environments: std.EnumArray(Way, std.process.EnvMap),
    /// Every one, and those this run compares.
    samples_all: []const Sample,
    samples: []const Sample,
    /// Where what differed is kept.
    kept_path: []const u8,

    /// Of `samples`, twice over: once for each mode.
    next: std.atomic.Value(u32) = .init(0),
    /// Held to print, and for what is below.
    mutex: std.Thread.Mutex = .{},
    series_next: std.atomic.Value(u32) = .init(0),
    compared: u32 = 0,
    different: u32 = 0,
    kinds: std.EnumSet(diagnostic.Kind) = .{},
    /// The second way, when it is the application, and what it showed. The
    /// samples are built with this one, all at once.
    app: ?*compare_app.App = null,
    app_made: []const u8 = "",
    app_environment: std.process.EnvMap,
    app_expected: compare_app.Expected = .{ .lines = &.{} },
    app_counts: AppCounts = .{},
    /// The seeds of this run's series.
    seeds: []const u64 = &.{},
    series: SeriesCounts = .{},
    /// The first fault of the run itself: nothing more is begun after it.
    fault: ?anyerror = null,

    fn init(gpa: std.mem.Allocator, arena: std.mem.Allocator, cli_args: *const CLIArgs) !Run {
        const cwd = std.fs.cwd();
        const root = try cwd.realpathAlloc(arena, ".");
        var environments: std.EnumArray(Way, std.process.EnvMap) = undefined;
        for (std.enums.values(Way)) |way| {
            var environment = try std.process.getEnvMap(arena);
            try environment.put(product.env_zig, try cwd.realpathAlloc(arena, cli_args.zig));
            // No build here reaches the compiler; if one did, it would not
            // write in the caches of whoever runs this.
            const cache = try std.fs.path.join(arena, &.{ root, work_path, "cache" });
            try environment.put(product.env_cache, cache);
            try environment.put(product.env_generate_only, "1");
            try environment.put(product.env_compile_with, @tagName(way));
            environments.set(way, environment);
        }
        const git = try command_run(arena, .{
            .argv = &.{ "git", "rev-parse", "--git-path", "gates/failures" },
            .cwd = ".",
            .environment = environments.getPtrConst(.scanner),
        });
        if (git.code() != 0) return error.GitFailed;
        const failures = std.mem.trimRight(u8, git.stdout, "\n");
        const samples = try samples_list.samples_make(arena);
        var run: Run = .{
            .gpa = gpa,
            .cli_args = cli_args,
            .cli = try cwd.realpathAlloc(arena, cli_args.cli),
            .scanner = try cwd.realpathAlloc(arena, cli_args.scanner),
            .work = try cwd.openDir(work_path, .{ .iterate = true }),
            .bases = undefined,
            .environments = environments,
            .app_environment = std.process.EnvMap.init(arena),
            .samples_all = samples,
            .samples = samples,
            .kept_path = try std.fmt.allocPrint(arena, "{s}/test-compile-{d}", .{
                failures, std.time.timestamp(),
            }),
        };
        errdefer run.work.close();

        try run.bases_make(arena);
        return run;
    }

    fn app_start(run: *Run, arena: std.mem.Allocator) !void {
        assert(run.app == null);
        const cwd = std.fs.cwd();
        run.app_expected = try compare_app.Expected.read(arena);
        const zig = run.environments.getPtrConst(.app).get(product.env_zig).?;
        run.app_environment = try std.process.getEnvMap(arena);
        try run.app_environment.put(product.env_zig, zig);
        run.app_made = try compare_app.make(arena, &.{
            .cli = run.cli,
            .zig = zig,
            // As `zig build compiler-app` has it (build.zig).
            .cache = try std.fs.path.join(arena, &.{
                try cwd.realpathAlloc(arena, "."), ".zig-cache/tmp/framework-cache",
            }),
        });
        const app = try arena.create(compare_app.App);
        try run.app_start_in(app, arena, "app");
        run.app = app;
        try app_environment_put(arena, run.environments.getPtr(.app), app);
    }

    /// One application more, with data of its own, in a folder of this name.
    fn app_start_in(
        run: *Run,
        app: *compare_app.App,
        arena: std.mem.Allocator,
        name: []const u8,
    ) !void {
        try run.work.makeDir(name);
        try app.start(run.gpa, &.{
            .made = run.app_made,
            .cli = run.cli,
            .folder = try run.work.realpathAlloc(arena, name),
            .environment = &run.app_environment,
        });
    }

    /// What tells a build to ask this application.
    fn app_environment_put(
        arena: std.mem.Allocator,
        environment: *std.process.EnvMap,
        app: *const compare_app.App,
    ) !void {
        const port = try std.fmt.allocPrint(arena, "{d}", .{app.between.port()});
        try environment.put(product.env_compile_app, port);
        try environment.put(product.env_compile_said, compare_app.said_path);
    }

    fn deinit(run: *Run) void {
        run.app_counts.not_yet.deinit(run.gpa);
        if (run.app) |app| app.stop();
        for (&run.bases.values) |*base| base.close();
        run.work.close();
    }

    /// What `kissly new` makes, once for each language.
    fn bases_make(run: *Run, arena: std.mem.Allocator) !void {
        const environment = run.environments.getPtrConst(.scanner);
        for (std.enums.values(samples_list.Language)) |language| {
            const name = try std.fmt.allocPrint(arena, "new-{s}", .{@tagName(language)});
            const made = try command_run(arena, .{
                .argv = &.{
                    run.cli,
                    "new",
                    try std.fmt.allocPrint(arena, "--{s}", .{@tagName(language)}),
                    name,
                },
                .cwd = work_path,
                .environment = environment,
            });
            if (made.code() != 0) return fault_say("`new`", &made);
            if (language == .ts) {
                // As `project_new` in project_tests.zig, which says why.
                const installed = try command_run(arena, .{
                    .argv = &.{ "npm", "ci", "--prefer-offline", "--no-audit", "--no-fund" },
                    .cwd = try std.fs.path.join(arena, &.{ work_path, name }),
                    .environment = environment,
                });
                if (installed.code() != 0) return fault_say("`npm ci`", &installed);
            }
            run.bases.set(language, try run.work.openDir(name, .{ .iterate = true }));
        }
    }

    fn all(run: *Run, arena: std.mem.Allocator) !bool {
        const stdout = std.io.getStdOut().writer();
        const folders_missing = try run.folders_check(arena);
        if (run.cli_args.sample) |name| {
            const chosen = for (run.samples) |*sample| {
                if (std.mem.eql(u8, sample.name, name)) break sample;
            } else {
                std.debug.print("test-compile: no sample is named {s}. They are:\n", .{name});
                for (run.samples) |sample| std.debug.print("  {s}\n", .{sample.name});
                return false;
            };
            run.samples = chosen[0..1];
        }
        // The largest is the first of the list.
        if (run.cli_args.quick and run.samples.len > 1) run.samples = run.samples[1..];

        try stdout.print("test-compile: {s} against {s}\n", .{
            @tagName(way_first), @tagName(run.cli_args.second),
        });
        if (run.cli_args.seed) |seed| return run.series_again(arena, seed);
        if (run.app != null) return run.app_all(arena, stdout);
        const damages_seen = try run.damages_check(arena, stdout);
        try run.jobs_run(job_run);

        try stdout.print("  samples: {d}, built {d} times each way: {d} different " ++
            "or with another end than theirs\n", .{
            run.samples.len, run.compared, run.different,
        });
        if (run.different > samples_shown_max) {
            try stdout.print("  not shown: {d} more\n", .{
                run.different - samples_shown_max,
            });
        }
        const kinds_kept = run.cli_args.sample != null or try run.kinds_check(arena, stdout);
        const samples_same = run.different == 0 and folders_missing == 0 and kinds_kept;
        if (!samples_same or !damages_seen or run.cli_args.sample != null) {
            return samples_same and damages_seen;
        }
        return run.series_seeds_run(arena, stdout);
    }

    /// The series of a full run, or of a quick one.
    fn series_seeds_run(run: *Run, arena: std.mem.Allocator, writer: anytype) !bool {
        const seed_new = std.crypto.random.int(u32);
        const seeds = [_]u64{ seed_fixed, seed_new };
        run.seeds = try arena.dupe(u64, if (run.cli_args.quick) seeds[0..1] else &seeds);
        return run.series_all_run(writer);
    }

    /// The samples with the application as the second way, and the series.
    fn app_all(run: *Run, arena: std.mem.Allocator, writer: anytype) !bool {
        if (run.cli_args.damage != null) {
            try writer.writeAll("test-compile: --damage is of the scanner against itself\n");
            return false;
        }
        const names_known = try run.app_expected_check(writer);
        const faults_seen = run.cli_args.sample != null or
            try run.app_faults_check(arena, writer);
        if (run.cli_args.quick) {
            try writer.writeAll("  not built from nothing, as this is --quick: the samples\n");
        } else {
            const samples_same = try run.app_samples_run(writer);
            if (!samples_same or run.cli_args.sample != null) {
                return samples_same and names_known and faults_seen;
            }
        }
        if (!names_known or !faults_seen) return false;
        return run.series_seeds_run(arena, writer);
    }

    fn app_samples_run(run: *Run, writer: anytype) !bool {
        try run.jobs_run(job_run);

        const counts = &run.app_counts;
        try writer.print("  samples: {d}, built {d} times each way\n" ++
            "  the same, both generated files made by the application: {d} " ++
            "({d} files sent to it, {d} it had read)\n" ++
            "  refused by the scan before it is asked: {d}\n" ++
            "  not yet, each made by the scanner: {d}\n{s}" ++
            "  faults: {d}\n", .{
            run.samples.len,      run.compared,         counts.same,
            counts.files_sent,    counts.files_known,   counts.refused,
            counts.not_yet_count, counts.not_yet.items, counts.faults,
        });
        // Each in one of them.
        assert(run.compared == counts.same + counts.refused + counts.not_yet_count + counts.faults);
        if (counts.same == 0 and run.cli_args.sample == null) {
            try writer.writeAll("  FAULT: the application made the files of no sample\n");
            return false;
        }
        return counts.faults == 0;
    }

    /// Every line of the list is of a sample there is, and of one that the
    /// application would be asked about.
    fn app_expected_check(run: *const Run, writer: anytype) !bool {
        var known = true;
        for (run.app_expected.lines) |*line| {
            for (run.samples_all) |*sample| {
                if (!std.mem.eql(u8, sample.name, line.sample)) continue;
                if (sample.refused == null) break;
                known = false;
                try writer.print("  FAULT: {s} names {s}, which the scan refuses before the " ++
                    "application is asked: remove the line\n", .{
                    compare_app.expected_path, line.sample,
                });
                break;
            } else {
                known = false;
                try writer.print("  FAULT: {s} names {s}, and no sample is that\n", .{
                    compare_app.expected_path, line.sample,
                });
            }
        }
        return known;
    }

    /// Plant each fault between the CLI and the application, and see that
    /// it is taken for what it is.
    fn app_faults_check(run: *Run, arena: std.mem.Allocator, writer: anytype) !bool {
        const sample = for (run.samples_all) |*sample| {
            if (std.mem.eql(u8, sample.name, compare_app.fault_sample)) break sample;
        } else return error.SampleOfFaultNotFound;
        const between = run.app.?.between;
        defer between.plant(null);

        const faults = std.enums.values(compare_app.Fault);
        var seen: u32 = 0;
        for (faults) |fault| {
            if (fault == .output_stale) {
                if (try run.app_stale_seen(arena, writer)) seen += 1;
                continue;
            }
            var folder = try run.work.makeOpenPath("fault", .{ .iterate = true });
            defer folder.close();

            between.plant(fault);
            const way: Way = if (fault == .not_asked) .scanner else .app;
            const compared = try run.sample_compare(arena, folder, "fault", sample, .build, way);
            const verdict = run.app_verdict(sample, &compared);
            if (fault.seen(verdict)) {
                seen += 1;
            } else {
                try writer.print("test-compile: NOT SEEN  {s}, planted in {s}: {}\n", .{
                    @tagName(fault), sample.name, std.json.fmt(verdict, .{}),
                });
                try compared.print(writer);
            }
            try run.work.deleteTree("fault");
        }
        try writer.print("  planted faults seen: {d} of {d}\n", .{ seen, faults.len });
        return seen == faults.len;
    }

    /// A series with one application, which from the second build on is
    /// answered with the project file of the first. One of the builds must
    /// show it, by another file or by its own word.
    fn app_stale_seen(run: *Run, arena: std.mem.Allocator, writer: anytype) !bool {
        const name = "series-stale";
        const app = try arena.create(compare_app.App);
        try run.app_start_in(app, arena, name ++ "-app");
        defer app.stop();

        const series = for (&series_all) |*series| {
            if (std.mem.eql(u8, series.sample, compare_app.fault_sample)) break series;
        } else return error.SampleOfFaultNotFound;
        var state = try SeriesState.init(run, arena, name, series, seed_fixed, app);
        defer state.folder.close();

        state.cuts = false;
        for (0..stale_builds_max) |index| {
            if (index > 0) app.between.plant(.output_stale);
            const compared = try state.build_next(arena, @intCast(index)) orelse continue;
            const wrong = compared.wrong orelse .different;
            if (index > 0 and compare_app.Fault.output_stale.seen(.{ .fault = wrong })) {
                // What it counted is of a planted fault.
                run.series = .{};
                return true;
            }
            try writer.print("test-compile: another fault than the one planted: {s}\n", .{
                wrong.words(),
            });
            try compared.print(writer);
            return false;
        }
        try writer.print("test-compile: NOT SEEN  {s}, planted in {s}, in {d} builds\n", .{
            @tagName(compare_app.Fault.output_stale), series.sample, stale_builds_max,
        });
        return false;
    }

    fn app_verdict(
        run: *const Run,
        sample: *const Sample,
        compared: *const Compared,
    ) compare_app.Verdict {
        return compare_app.Verdict.of(.{
            .said = compared.said,
            .same = compared.same() and end_expected(sample, &compared.a),
            .fetched = fetched_of(run.app.?, compared.said),
            .refused = sample.refused != null,
            .scanned = sample.scan != null,
            .expected = run.app_expected.why(sample.name),
        });
    }

    /// What came back for the build that said this.
    fn fetched_of(app: *const compare_app.App, said: compare_app.Said) compare_app.Fetched {
        return switch (said) {
            .made => |made| app.between.fetched_take(made.build),
            .not_yet, .failed, .nothing => .{},
        };
    }

    /// Count what a sample showed. Whether the two ways left something else,
    /// which is then shown as any difference is. The caller holds the mutex.
    fn app_count(
        run: *Run,
        sample: *const Sample,
        mode: Mode,
        compared: *const Compared,
    ) !bool {
        const counts = &run.app_counts;
        switch (run.app_verdict(sample, compared)) {
            .same => {
                counts.same += 1;
                counts.files_sent += compared.said.made.sent;
                counts.files_known += compared.said.made.known;
                return false;
            },
            .refused => {
                counts.refused += 1;
                return false;
            },
            .not_yet => |why| {
                counts.not_yet_count += 1;
                try counts.not_yet.writer(run.gpa).print("    {s}, as {s}: {s}\n", .{
                    sample.name, @tagName(mode), why,
                });
                return false;
            },
            .fault => |wrong| {
                counts.faults += 1;
                if (counts.faults > samples_shown_max) return wrong == .different;
                const stdout = std.io.getStdOut().writer();
                try stdout.print("test-compile: FAULT  {s}, as {s}: {s}\n", .{
                    sample.name, @tagName(mode), wrong.words(),
                });
                try said_print(compared.said, stdout);
                return wrong == .different;
            },
        }
    }

    fn said_print(said: compare_app.Said, writer: anytype) !void {
        switch (said) {
            .made => try writer.writeAll("  the build said: the application made its files\n"),
            .nothing => try writer.writeAll("  the build said nothing of the application\n"),
            .not_yet, .failed => |why| try writer.print("  the build said: {s} {s}\n", .{
                why.why, why.file,
            }),
        }
    }

    /// Do the work in threads, and wait for them.
    fn jobs_run(run: *Run, comptime work: fn (*Run, u32) void) !void {
        const jobs = @min(try std.Thread.getCpuCount(), jobs_max);
        var threads: [jobs_max]std.Thread = undefined;
        for (threads[0..jobs], 0..) |*thread, job| {
            thread.* = try std.Thread.spawn(.{}, work, .{ run, @as(u32, @intCast(job)) });
        }
        for (threads[0..jobs]) |thread| thread.join();
        if (run.fault) |fault| return fault;
    }

    /// Plant each damage and see that it is seen. Before the samples: when
    /// this program is blind, what it says of them is worth nothing.
    fn damages_check(run: *Run, arena: std.mem.Allocator, writer: anytype) !bool {
        // One is left in by hand, in one sample or all.
        if (run.cli_args.damage != null or run.cli_args.sample != null) return true;
        const damages = std.enums.values(Damage);
        var seen: u32 = 0;
        for (damages) |damage| {
            const sample = for (run.samples) |*sample| {
                if (std.mem.eql(u8, sample.name, damage.sample_name())) break sample;
            } else return error.SampleOfDamageNotFound;
            var folder = try run.work.makeOpenPath("damage", .{ .iterate = true });
            defer folder.close();

            const name = "damage";
            var compared = try run.sample_compare(arena, folder, name, sample, .build, .scanner);
            try damage_plant(arena, folder, damage, &compared);
            if (damage.seen(&compared)) {
                seen += 1;
            } else {
                try writer.print("test-compile: NOT SEEN  {s}, planted in {s}. What was seen:\n", .{
                    @tagName(damage), sample.name,
                });
                try compared.print(writer);
            }
            try run.work.deleteTree("damage");
        }
        try writer.print("  planted damage seen: {d} of {d}\n", .{ seen, damages.len });
        return seen == damages.len;
    }

    fn folders_check(run: *Run, arena: std.mem.Allocator) !u32 {
        const listed = try command_run(arena, .{
            .argv = &.{ "git", "ls-files", "--cached", "--others", "--exclude-standard" },
            .cwd = ".",
            .environment = run.environments.getPtrConst(.scanner),
        });
        if (listed.code() != 0) return fault_say("`git ls-files`", &listed);
        return samples_list.folders_check(listed.stdout, run.samples, std.io.getStdErr().writer());
    }

    /// How many kinds of build error the samples reached: kept in a file,
    /// and it may only rise.
    fn kinds_check(run: *Run, arena: std.mem.Allocator, writer: anytype) !bool {
        const reached: u32 = @intCast(run.kinds.count());
        const text = try std.fs.cwd().readFileAlloc(arena, kinds_path, 4096);
        const kept = try std.fmt.parseInt(u32, std.mem.trim(u8, text, "\n"), 10);
        try writer.print("  kinds of error reached: {d} of {d} (the others: {s})\n", .{
            reached, std.enums.values(diagnostic.Kind).len, kinds_not_reached_path,
        });
        var not_reached = std.ArrayList(u8).init(arena);
        for (std.enums.values(diagnostic.Kind)) |kind| {
            if (!run.kinds.contains(kind)) try not_reached.writer().print("{s}\n", .{
                @tagName(kind),
            });
        }
        try std.fs.cwd().writeFile(.{
            .sub_path = kinds_not_reached_path,
            .data = not_reached.items,
        });
        if (reached > kept) try writer.print("  more than before: write {d} in {s}\n", .{
            reached, kinds_path,
        });
        if (reached < kept) try writer.print("  FEWER than before, {d} ({s}): a sample that " ++
            "reached one is gone, or its build stops at another\n", .{ kept, kinds_path });
        return reached >= kept;
    }

    /// One thread: a sample after another, each in this thread's folder.
    fn job_run(run: *Run, job: u32) void {
        while (true) {
            const index = run.next.fetchAdd(1, .monotonic);
            const modes = std.enums.values(Mode);
            if (index >= run.samples.len * modes.len) return;
            {
                run.mutex.lock();
                defer run.mutex.unlock();

                if (run.fault != null) return;
            }
            const sample = &run.samples[index / modes.len];
            const mode = modes[index % modes.len];
            // Scanned with one set of arguments: there is no `dev` of it.
            if (sample.scan != null and mode != .build) continue;
            run.sample_run(job, sample, mode) catch |err| {
                run.mutex.lock();
                defer run.mutex.unlock();

                std.debug.print("test-compile: {s}, as {s}: {s}\n", .{
                    sample.name, @tagName(mode), @errorName(err),
                });
                if (run.fault == null) run.fault = err;
                return;
            };
        }
    }

    fn sample_run(run: *Run, job: u32, sample: *const Sample, mode: Mode) !void {
        var arena_state = std.heap.ArenaAllocator.init(run.gpa);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        const name = try std.fmt.allocPrint(arena, "job-{d}", .{job});
        try run.work.deleteTree(name);
        var folder = try run.work.makeOpenPath(name, .{ .iterate = true });
        defer folder.close();

        const second = run.cli_args.second;
        var compared = try run.sample_compare(arena, folder, name, sample, mode, second);
        if (run.cli_args.damage) |damage| try damage_plant(arena, folder, damage, &compared);
        const expected = end_expected(sample, &compared.a);

        run.mutex.lock();
        defer run.mutex.unlock();

        run.compared += 1;
        kinds_add(&run.kinds, compared.a.stderr);
        if (run.app != null) {
            if (!try run.app_count(sample, mode, &compared)) return;
        } else if (compared.same() and expected) return;
        run.different += 1;
        if (run.different > samples_shown_max) return;
        try run.difference_print(arena, folder, sample, mode, &compared);
    }

    /// The sample made in `before/`, built one way into `a/` and the other
    /// into `b/`, and the two compared.
    fn sample_compare(
        run: *Run,
        arena: std.mem.Allocator,
        folder: std.fs.Dir,
        folder_name: []const u8,
        sample: *const Sample,
        mode: Mode,
        second: Way,
    ) !Compared {
        {
            var before = try folder.makeOpenPath("before", .{ .iterate = true });
            defer before.close();

            try samples_list.prepare(arena, sample, &run.bases, before);
        }
        const a = try run.way_run(arena, folder, folder_name, "a", sample, mode, way_first);
        const b = try run.way_run(arena, folder, folder_name, "b", sample, mode, second);
        var compared = try Compared.make(arena, folder, "a", "b", a, b);
        compared.said = try compare_app.Said.take(arena, folder);
        return compared;
    }

    /// Plant a damage in what the second way left, and compare again.
    fn damage_plant(
        arena: std.mem.Allocator,
        folder: std.fs.Dir,
        damage: Damage,
        compared: *Compared,
    ) !void {
        var built = try folder.openDir("b", .{});
        defer built.close();

        var b = compared.b;
        try damage.plant(arena, built, &b);
        compared.* = try Compared.make(arena, folder, "a", "b", compared.a, b);
    }

    /// Build a copy of `before` one way, in a folder whose path is the same
    /// for both: one that gets into a file is then the same in both, and is
    /// no difference. Then it is moved to `to`.
    fn way_run(
        run: *Run,
        arena: std.mem.Allocator,
        folder: std.fs.Dir,
        folder_name: []const u8,
        to: []const u8,
        sample: *const Sample,
        mode: Mode,
        way: Way,
    ) !Ended {
        {
            var before = try folder.openDir("before", .{ .iterate = true });
            defer before.close();

            var project = try folder.makeOpenPath("p", .{});
            defer project.close();

            try tree.copy(arena, before, project, &.{});
        }
        const argv: []const []const u8 = if (sample.scan) |arguments|
            try std.mem.concat(arena, []const u8, &.{ &.{run.scanner}, arguments })
        else
            try arena.dupe([]const u8, &.{ run.cli, @tagName(mode) });
        const ended = try command_run(arena, .{
            .argv = argv,
            .cwd = try std.fs.path.join(arena, &.{ work_path, folder_name, "p" }),
            .environment = run.environments.getPtrConst(way),
        });
        try folder.rename("p", to);
        return ended;
    }

    fn difference_print(
        run: *Run,
        arena: std.mem.Allocator,
        folder: std.fs.Dir,
        sample: *const Sample,
        mode: Mode,
        compared: *const Compared,
    ) !void {
        const stdout = std.io.getStdOut().writer();
        try stdout.print("test-compile: {s}  {s}, as {s}\n  A: {s}, from nothing\n" ++
            "  B: {s}, from nothing{s}{s}\n", .{
            if (compared.same()) "WRONG END" else "DIFFERENT",
            sample.name,
            @tagName(mode),
            @tagName(way_first),
            @tagName(run.cli_args.second),
            if (run.cli_args.damage == null) "" else ", then the damage ",
            if (run.cli_args.damage) |damage| @tagName(damage) else "",
        });
        try compared.print(stdout);
        if (!end_expected(sample, &compared.a)) {
            try stdout.print("  A was to end with {s}, and said:\n{s}{s}\n", .{
                if (sample.refused) |kind| @tagName(kind) else "exit code 0",
                compared.a.stdout,
                compared.a.stderr,
            });
        }
        const kept = try run.keep(arena, folder, &.{ "before", "a", "b" });
        try stdout.print("  kept:  {s}/  (a/, b/, before/)\n" ++
            "  again: ./zig/zig build test-compile -- --sample={s}{s}\n", .{
            kept, sample.name, if (run.app == null) "" else " --second=app",
        });
    }

    /// Copy what differs out of the work folder, which the next run
    /// empties, to where the gates keep what failed.
    fn keep(
        run: *Run,
        arena: std.mem.Allocator,
        folder: std.fs.Dir,
        parts: []const []const u8,
    ) ![]const u8 {
        const number = run.different + run.series.different;
        const kept = try std.fmt.allocPrint(arena, "{s}/{d}", .{ run.kept_path, number });
        for (parts) |part| {
            var from = folder.openDir(part, .{ .iterate = true }) catch |err| switch (err) {
                // No build of the series was killed before.
                error.FileNotFound => continue,
                else => return err,
            };
            defer from.close();

            const path = try std.fs.path.join(arena, &.{ kept, part });
            var to = try std.fs.cwd().makeOpenPath(path, .{});
            defer to.close();

            try tree.copy(arena, from, to, &.{});
        }
        return kept;
    }

    /// The series of one seed and nothing else: of one sample, as a run
    /// that failed says it, or of all.
    fn series_again(run: *Run, arena: std.mem.Allocator, seed: u64) !bool {
        const stdout = std.io.getStdOut().writer();
        if (run.cli_args.sample == null) {
            run.seeds = try arena.dupe(u64, &.{seed});
            return run.series_all_run(stdout);
        }
        const sample = &run.samples[0];
        const series = for (&series_all) |*series| {
            if (std.mem.eql(u8, series.sample, sample.name)) break series;
        } else {
            std.debug.print("test-compile: --seed needs the --sample of a series:\n", .{});
            for (series_all) |series| std.debug.print("  {s}\n", .{series.sample});
            return false;
        };
        const builds = run.cli_args.edits orelse series_builds_quick;
        // The one that is started already: nothing else asks it.
        try run.series_run(arena, 0, series, seed, builds, run.app);
        try run.series_print(stdout);
        return run.series.different == 0;
    }

    fn series_all_run(run: *Run, writer: anytype) !bool {
        assert(run.seeds.len > 0);
        // Before the builds: a run that is killed has said its seeds.
        try writer.print("  small changes, seeds: {any}\n", .{run.seeds});
        for (&series_all) |*series| {
            const why = run.app_expected.why(series.sample) orelse continue;
            if (run.cli_args.quick and !series.quick) continue;
            try writer.print("  not yet, no small changes of it: {s}: {s}\n", .{
                series.sample, why,
            });
        }
        try run.jobs_run(series_job);
        try run.series_print(writer);
        const counts = &run.series.app;
        if (run.app != null and run.cli_args.edits == null) {
            // Each is what these series are for.
            if (counts.files_known == 0 or counts.server_cuts == 0 or counts.cuts_asking == 0) {
                try writer.writeAll("  FAULT: one of these never happened: a file it had read, " ++
                    "its server killed, a build killed while it asked\n");
                return false;
            }
        }
        return run.series.different == 0;
    }

    fn series_print(run: *const Run, writer: anytype) !void {
        const counts = &run.series;
        try writer.print("  builds after small changes: {d} ({d} refused), each against one " ++
            "from nothing: {d} different\n" ++
            "  builds killed: {d}, {d} of them before they ended\n" ++
            "  refused builds that changed framework/: {d} of {d}\n", .{
            counts.builds,  counts.refused,    counts.different,
            counts.cuts,    counts.cuts_early, counts.refused_changed,
            counts.refused,
        });
        try writer.print("  the longest series: {s}, {d} s\n", .{
            counts.longest, counts.longest_ms / std.time.ms_per_s,
        });
        if (run.app != null) try writer.print(
            "  both generated files made by the application: {d} ({d} files sent to it, {d} it " ++
                "had read)\n" ++
                "  builds killed while they asked it: {d}\n" ++
                "  its server killed in the middle of a build: {d}, and started again on its " ++
                "data each time\n",
            .{
                counts.app.made,        counts.app.files_sent,  counts.app.files_known,
                counts.app.cuts_asking, counts.app.server_cuts,
            },
        );
        for (std.enums.values(FaultKnown)) |fault| {
            try writer.print("  known, in {d} builds: {s}\n", .{
                counts.known.get(fault), fault.words(),
            });
        }
    }

    fn series_job(run: *Run, job: u32) void {
        run.series_job_run(job) catch |err| {
            run.mutex.lock();
            defer run.mutex.unlock();

            std.debug.print("test-compile: the application of series: {s}\n", .{@errorName(err)});
            if (run.fault == null) run.fault = err;
        };
    }

    /// One series after another. With an application of this thread's own:
    /// it is killed without a build of another series failing by it, and
    /// what it remembers is of all of them.
    fn series_job_run(run: *Run, job: u32) !void {
        var arena_state = std.heap.ArenaAllocator.init(run.gpa);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        var app: ?*compare_app.App = null;
        if (run.app != null) {
            const started = try arena.create(compare_app.App);
            try run.app_start_in(started, arena, try std.fmt.allocPrint(arena, "app-{d}", .{job}));
            app = started;
        }
        defer if (app) |started| started.stop();

        while (true) {
            const index = run.series_next.fetchAdd(1, .monotonic);
            if (index >= series_all.len * run.seeds.len) return;
            const series = &series_all[index / run.seeds.len];
            if (run.cli_args.quick and !series.quick) continue;
            // `series_all_run` named it.
            if (run.app_expected.why(series.sample) != null) continue;
            {
                run.mutex.lock();
                defer run.mutex.unlock();

                if (run.fault != null) return;
            }
            const builds = if (run.cli_args.quick)
                series_builds_quick
            else if (run.cli_args.edits) |edits|
                // The largest has its own number, whatever is asked for.
                if (series.builds < series_builds) series.builds else edits
            else
                series.builds;
            const seed = run.seeds[index % run.seeds.len];
            var series_arena = std.heap.ArenaAllocator.init(run.gpa);
            defer series_arena.deinit();

            run.series_run(series_arena.allocator(), job, series, seed, builds, app) catch |err| {
                run.mutex.lock();
                defer run.mutex.unlock();

                std.debug.print("test-compile: {s}, seed {d}: {s}\n", .{
                    series.sample, seed, @errorName(err),
                });
                if (run.fault == null) run.fault = err;
                return;
            };
        }
    }

    /// Build the sample, change it a little, build it again in the same
    /// folder, and so on. It ends at the first build that differs: what
    /// follows from a wrong folder is wrong too.
    fn series_run(
        run: *Run,
        arena: std.mem.Allocator,
        job: u32,
        series: *const Series,
        seed: u64,
        builds: u32,
        app: ?*compare_app.App,
    ) !void {
        const name = try std.fmt.allocPrint(arena, "series-{d}", .{job});
        var series_state = try SeriesState.init(run, arena, name, series, seed, app);
        defer series_state.folder.close();

        var timer = try std.time.Timer.start();
        defer run.series_time_add(series.sample, timer.read() / std.time.ns_per_ms);

        for (0..builds) |index| {
            var arena_state = std.heap.ArenaAllocator.init(run.gpa);
            defer arena_state.deinit();

            const arena_build = arena_state.allocator();
            const compared = try series_state.build_next(arena_build, @intCast(index));
            const found = compared orelse continue;
            run.mutex.lock();
            defer run.mutex.unlock();

            run.series.different += 1;
            if (run.different + run.series.different > samples_shown_max) return;
            try run.series_difference_print(arena_build, &series_state, seed, index + 1, &found);
            return;
        }
        // One series alone: who asked for it reads what was done.
        if (run.cli_args.seed == null) return;
        try std.io.getStdOut().writer().writeAll(series_state.edits.said.items);
    }

    fn series_time_add(run: *Run, sample: []const u8, time_ms: u64) void {
        run.mutex.lock();
        defer run.mutex.unlock();

        if (run.series.longest.len > 0 and time_ms <= run.series.longest_ms) return;
        run.series.longest = sample;
        run.series.longest_ms = time_ms;
    }

    fn series_difference_print(
        run: *Run,
        arena: std.mem.Allocator,
        series_state: *const SeriesState,
        seed: u64,
        builds: usize,
        compared: *const Compared,
    ) !void {
        const stdout = std.io.getStdOut().writer();
        const name = series_state.sample.name;
        try stdout.print("test-compile: {s}  {s}, as {s}\n  A: {s}, from nothing\n" ++
            "  B: {s}, build {d} in one folder (seed {d})\n", .{
            if (compared.same()) "FAULT" else "DIFFERENT",
            name,
            @tagName(series_state.mode),
            @tagName(way_first),
            @tagName(run.cli_args.second),
            builds,
            seed,
        });
        if (compared.wrong) |wrong| {
            try stdout.print("  {s}\n", .{wrong.words()});
            try said_print(compared.said, stdout);
        }
        try compared.print(stdout);
        const kept = try run.keep(arena, series_state.folder, &.{ "before", "a", "p", "cut" });
        try std.fs.cwd().writeFile(.{
            .sub_path = try std.fs.path.join(arena, &.{ kept, "edits.txt" }),
            .data = series_state.edits.said.items,
        });
        if (series_state.app) |app| try std.fs.cwd().copyFile(
            try app.log_path(),
            std.fs.cwd(),
            try std.fs.path.join(arena, &.{ kept, "app-log.txt" }),
            .{},
        );
        try stdout.print("  kept:  {s}/  (a/, p/: B's, before/, edits.txt, cut/: as the last " ++
            "killed build left it)\n" ++
            "  again: ./zig/zig build test-compile -- --sample={s} --seed={d} --edits={d}{s}\n", .{
            kept, name, seed, builds, if (run.app == null) "" else " --second=app",
        });
    }
};

/// The mistakes the project tests make in a language, for a series to
/// make: those of its files that the project has.
fn mistakes_of(
    arena: std.mem.Allocator,
    language: samples_list.Language,
) ![]const Edits.Mistake {
    var mistakes = std.ArrayList(Edits.Mistake).init(arena);
    switch (language) {
        .ts => for (mistakes_typescript.mistakes_all) |mistake| try mistakes.append(.{
            .path = mistake.path,
            .from = mistake.from,
            .to = mistake.to,
        }),
        .zig => for (mistakes_zig.mistakes) |mistake| try mistakes.append(.{
            .path = mistake.path,
            .from = mistake.from,
            .to = mistake.to,
        }),
        // The project tests have no such table for Rust: its series is
        // refused for broken SQL, deleted files and copied texts.
        .rust => {},
    }
    return mistakes.items;
}

/// A series between two of its builds. In its folder: `p/`, the project
/// every build of it is made in; `before/`, its source before the last
/// one; `a/`, that source built from nothing.
const SeriesState = struct {
    run: *Run,
    folder: std.fs.Dir,
    folder_name: []const u8,
    sample: *const Sample,
    edits: Edits,
    mode: Mode = .build,
    /// A build in this folder was killed.
    killed: bool = false,
    /// The second way, when it is the application, and what its builds are
    /// told.
    app: ?*compare_app.App,
    environment: std.process.EnvMap,
    /// How often the last build that it made asked it.
    asked_last: u32 = 0,
    /// Nothing runs beside it in this series, so how long the source took
    /// from nothing is what the next build takes. With the application it is
    /// how long the last build took that it made: a part of it is its.
    time_ms: u64 = 0,
    /// The server is to be killed in the next build that asks it.
    server_cut_due: bool = false,
    /// Whether any build is cut.
    cuts: bool = true,

    const project_built = "framework";
    const numbers_path = "operations.json";

    /// The project as its sample is, in an empty folder of this name.
    fn init(
        run: *Run,
        arena: std.mem.Allocator,
        name: []const u8,
        series: *const Series,
        seed: u64,
        app: ?*compare_app.App,
    ) !SeriesState {
        const sample = for (run.samples_all) |*sample| {
            if (std.mem.eql(u8, sample.name, series.sample)) break sample;
        } else return error.SampleOfSeriesNotFound;
        const second: Way = if (app == null) .scanner else .app;
        var environment = try env_map_copy(arena, run.environments.getPtrConst(second));
        if (app) |some| try Run.app_environment_put(arena, &environment, some);
        try run.work.deleteTree(name);
        var folder = try run.work.makeOpenPath(name, .{ .iterate = true });
        errdefer folder.close();

        {
            var project = try folder.makeOpenPath("p", .{});
            defer project.close();

            try samples_list.prepare(arena, sample, &run.bases, project);
        }
        return .{
            .run = run,
            .folder = folder,
            .folder_name = name,
            .sample = sample,
            .edits = Edits.init(arena, seed, try mistakes_of(arena, series.language)),
            .app = app,
            .environment = environment,
        };
    }

    /// Who is killed in a build, and when.
    const Cut = union(enum) {
        none,
        /// The build, after this part of `cut_parts` of its time.
        time: u32,
        /// The build or the application's server, at a request.
        request: compare_app.Between.Cut,

        fn of_build(cut: *const Cut) bool {
            return switch (cut.*) {
                .none => false,
                .time => true,
                .request => |request| request.what == .build,
            };
        }

        fn words(cut: *const Cut) []const u8 {
            if (cut.of_build()) return ", killed";
            return if (cut.* == .none) "" else ", the application's server killed";
        }
    };

    /// As much is drawn where nothing can be cut as where something is: the
    /// changes of a seed are the same whatever took place. `refused`: the source
    /// is, built from nothing.
    fn cut_draw(series: *SeriesState, index: u32, refused: bool) Cut {
        const random = &series.edits.random;
        const build = random.chance(if (series.app == null) cut_chance else cut_chance_app);
        const part = random.int_inclusive(u32, cut_parts - 1);
        // The first build makes the folder that the others are built over.
        const possible = series.cuts and index > 0;
        // Nothing more is drawn for the scanner alone: the changes of its
        // seeds stay as they were.
        if (series.app == null) return if (build and possible) .{ .time = part } else .none;

        const server = random.chance(server_cut_chance);
        const by_request = random.boolean();
        const sent = random.boolean();
        if (!possible) return .none;
        if (build and !by_request) return .{ .time = part };
        if (server) series.server_cut_due = true;
        if (!build and !series.server_cut_due) return .none;
        // The scan refuses it, so it asks nothing; or no build asked yet.
        if (refused or series.asked_last == 0) return .none;
        if (!build) series.server_cut_due = false;
        return .{ .request = .{
            .what = if (build) .build else .server,
            .at = 1 + series.asked_last * part / cut_parts,
            .sent = sent,
        } };
    }

    /// Change the project, build it, and compare. Null: all is as it must
    /// be. What is drawn does not depend on how long a build took, so a
    /// seed makes the same changes on every machine.
    fn build_next(series: *SeriesState, arena: std.mem.Allocator, index: u32) !?Compared {
        const run = series.run;
        const random = &series.edits.random;
        var project = try series.folder.openDir("p", .{ .iterate = true });
        defer project.close();

        if (index > 0) try series.edits.change(project);
        series.mode = if (random.boolean()) .build else .dev;
        // The source, and what the builds before this one made of it.
        try series.part_copy(arena, project, "before", .source);
        try series.part_copy(arena, project, "made_before", .made);
        const a = try series.build_from_nothing(arena);
        const refused = a.code() != 0;
        const cut = series.cut_draw(index, refused);
        try series.edits.say("-- build {d}, as {s}{s}", .{
            index + 1, @tagName(series.mode), cut.words(),
        });
        const b = try series.build_used(arena, &cut);
        if (cut.of_build()) return series.cut_check(arena, project, a, b);

        try series.edits.build_ended(project, refused);
        var compared = try Compared.make(arena, series.folder, "a", "p", a, b);
        // A refused build makes nothing that is to be as if from nothing.
        if (refused) compared.files = try files_outside(arena, compared.files);
        var known: std.EnumSet(FaultKnown) = .{};
        compared.files = try series.files_unknown(arena, compared.files, &known);
        // And it leaves what the builds before it made.
        const changes = if (refused and index > 0)
            try series.made_changes(arena, project)
        else
            &.{};
        if (changes.len > 0) {
            compared.files = try std.mem.concat(arena, Difference, &.{ compared.files, changes });
        }

        if (series.app) |app| try series.app_judge(arena, app, refused, &cut, &compared);

        run.mutex.lock();
        defer run.mutex.unlock();

        var known_met = known.iterator();
        while (known_met.next()) |fault| run.series.known.getPtr(fault).* += 1;
        run.series.builds += 1;
        if (refused) run.series.refused += 1;
        if (changes.len > 0) run.series.refused_changed += 1;
        return if (compared.same() and compared.wrong == null) null else compared;
    }

    /// The build in the used folder, and who is to be killed in it.
    fn build_used(series: *SeriesState, arena: std.mem.Allocator, cut: *const Cut) !Ended {
        const said_name = std.fs.path.basename(compare_app.said_path);
        // Of a killed build: it may be half a line.
        series.folder.deleteFile(said_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        if (series.app) |app| app.between.cut_set(switch (cut.*) {
            .none, .time => null,
            .request => |request| request,
        });
        var timer = try std.time.Timer.start();
        const ended = try command_run(arena, .{
            .argv = &.{ series.run.cli, @tagName(series.mode) },
            .cwd = try std.fs.path.join(arena, &.{ work_path, series.folder_name, "p" }),
            .environment = &series.environment,
            .kill_after_ms = switch (cut.*) {
                .time => |part| series.time_ms * part / cut_parts,
                .none, .request => null,
            },
            .kill_when = if (cut.of_build() and cut.* == .request)
                &series.app.?.between.cut_now
            else
                null,
        });
        const app = series.app orelse return ended;
        // Asked only by this series. A request of a build that was killed may
        // be on its way still: that is one of the things the next one meets.
        if (cut.* == .none and ended.code() == 0) {
            series.asked_last = app.between.asked.load(.acquire);
            series.time_ms = timer.read() / std.time.ns_per_ms;
        }
        if (server_cut(app, cut)) try app.start_again();
        return ended;
    }

    fn server_cut(app: *const compare_app.App, cut: *const Cut) bool {
        if (cut.* != .request or cut.request.what != .server) return false;
        return app.between.cut_now.load(.acquire);
    }

    /// What the build said of the application, beside what it left.
    fn app_judge(
        series: *SeriesState,
        arena: std.mem.Allocator,
        app: *compare_app.App,
        refused: bool,
        cut: *const Cut,
        compared: *Compared,
    ) !void {
        compared.said = try compare_app.Said.take(arena, series.folder);
        const verdict = compare_app.Verdict.of(.{
            .said = compared.said,
            .same = compared.same(),
            .fetched = Run.fetched_of(app, compared.said),
            .refused = refused,
            .scanned = false,
            .expected = null,
        });
        // It is to fail then, and to leave what the scanner makes.
        const cut_there = server_cut(app, cut);
        if (verdict == .fault and !(cut_there and verdict.fault == .failed)) {
            compared.wrong = verdict.fault;
        }

        series.run.mutex.lock();
        defer series.run.mutex.unlock();

        const counts = &series.run.series.app;
        if (compared.said == .made) {
            counts.made += 1;
            counts.files_sent += compared.said.made.sent;
            counts.files_known += compared.said.made.known;
        }
        if (cut_there) counts.server_cuts += 1;
    }

    /// The source built in an empty folder, whose path is `p/` while it is
    /// built: see `way_run`.
    fn build_from_nothing(series: *SeriesState, arena: std.mem.Allocator) !Ended {
        try series.folder.rename("p", "used");
        try series.folder.deleteTree("a");
        var timer = try std.time.Timer.start();
        const ended = try series.run.way_run(
            arena,
            series.folder,
            series.folder_name,
            "a",
            series.sample,
            series.mode,
            way_first,
        );
        if (series.app == null or series.time_ms == 0) {
            series.time_ms = timer.read() / std.time.ns_per_ms;
        }
        try series.folder.rename("used", "p");
        return ended;
    }

    /// The build was killed, at any moment or just after its end. The
    /// source is as it was, and the actions' numbers are whole: the old
    /// ones, or the new. The next build, which is compared as every other
    /// is, shows whether the rest can be built over.
    fn cut_check(
        series: *SeriesState,
        arena: std.mem.Allocator,
        project: std.fs.Dir,
        a: Ended,
        b: Ended,
    ) !?Compared {
        series.killed = true;
        try series.folder.deleteTree("cut");
        var cut = try series.folder.makeOpenPath("cut", .{});
        defer cut.close();

        try tree.copy(arena, project, cut, &.{});
        // Its end and its words are those of a build that was killed.
        var old = try Compared.make(arena, series.folder, "before", "p", a, a);
        old.files = try files_outside(arena, old.files);
        const new = try Compared.make(arena, series.folder, "a", "p", a, a);
        const numbers_new = for (new.files) |*file| {
            if (std.mem.eql(u8, file.path, numbers_path)) break false;
        } else true;
        const same = old.files.len == 0 or (old.files.len == 1 and
            std.mem.eql(u8, old.files[0].path, numbers_path) and numbers_new);

        series.run.mutex.lock();
        defer series.run.mutex.unlock();

        series.run.series.cuts += 1;
        if (b.term == .Signal) {
            series.run.series.cuts_early += 1;
            const asked = if (series.app) |app| app.between.asked.load(.acquire) else 0;
            if (asked > 0) series.run.series.app.cuts_asking += 1;
        }
        return if (same) null else old;
    }

    /// What the last build changed of what those before it had made.
    fn made_changes(
        series: *SeriesState,
        arena: std.mem.Allocator,
        project: std.fs.Dir,
    ) ![]const Difference {
        var before = try series.folder.openDir("made_before", .{ .iterate = true });
        defer before.close();

        var now = try project.openDir(project_built, .{ .iterate = true });
        defer now.close();

        const differences = try tree.compare(arena, before, now);
        if (differences.len == 0) return &.{};
        try series.edits.say("   it was refused, and changed {d} files of framework/, first {s}", .{
            differences.len, differences[0].path,
        });
        const changes = try arena.dupe(Difference, differences);
        for (changes) |*change| change.path = try std.fmt.allocPrint(
            arena,
            project_built ++ "/{s} (A: before this build, which was refused)",
            .{change.path},
        );
        return changes;
    }

    /// Put a part of the project in a folder of its own, in the place of
    /// what was there.
    fn part_copy(
        series: *SeriesState,
        arena: std.mem.Allocator,
        project: std.fs.Dir,
        name: []const u8,
        part: enum { source, made },
    ) !void {
        try series.folder.deleteTree(name);
        var to = try series.folder.makeOpenPath(name, .{});
        defer to.close();

        switch (part) {
            .source => try tree.copy(arena, project, to, &.{project_built}),
            .made => {
                var made = project.openDir(project_built, .{ .iterate = true }) catch |err| {
                    return switch (err) {
                        error.FileNotFound => {}, // Nothing was made yet.
                        else => err,
                    };
                };
                defer made.close();

                try tree.copy(arena, made, to, &.{});
            },
        }
    }

    /// The differences but those of known faults, which are added to `known`.
    fn files_unknown(
        series: *const SeriesState,
        arena: std.mem.Allocator,
        files: []const Difference,
        known: *std.EnumSet(FaultKnown),
    ) ![]const Difference {
        var unknown = std.ArrayList(Difference).init(arena);
        for (files) |*file| {
            if (FaultKnown.of(file, series.killed)) |fault| {
                known.insert(fault);
            } else {
                try unknown.append(file.*);
            }
        }
        return unknown.items;
    }

    fn files_outside(
        arena: std.mem.Allocator,
        files: []const Difference,
    ) ![]const Difference {
        var outside = std.ArrayList(Difference).init(arena);
        for (files) |file| {
            const made = std.mem.startsWith(u8, file.path, project_built) and
                (file.path.len == project_built.len or file.path[project_built.len] == '/');
            if (!made) try outside.append(file);
        }
        return outside.items;
    }
};

/// Two builds side by side.
const Compared = struct {
    a: Ended,
    b: Ended,
    files: []const Difference,
    stdout: ?Difference.Text,
    stderr: ?Difference.Text,
    /// What the second build said of the application, when it is the second
    /// way.
    said: compare_app.Said = .nothing,
    /// A fault of it in a series, where the files may be the same.
    wrong: ?compare_app.Verdict.Wrong = null,

    fn make(
        arena: std.mem.Allocator,
        folder: std.fs.Dir,
        name_a: []const u8,
        name_b: []const u8,
        a: Ended,
        b: Ended,
    ) !Compared {
        var tree_a = try folder.openDir(name_a, .{ .iterate = true });
        defer tree_a.close();

        var tree_b = try folder.openDir(name_b, .{ .iterate = true });
        defer tree_b.close();

        return .{
            .a = a,
            .b = b,
            .files = try tree.compare(arena, tree_a, tree_b),
            .stdout = tree.text_difference(a.stdout, b.stdout),
            .stderr = tree.text_difference(a.stderr, b.stderr),
        };
    }

    fn same(compared: *const Compared) bool {
        if (compared.files.len > 0) return false;
        if (compared.stdout != null) return false;
        if (compared.stderr != null) return false;
        return std.meta.eql(compared.a.term, compared.b.term);
    }

    fn print(compared: *const Compared, writer: anytype) !void {
        const shown = @min(compared.files.len, files_shown_max);
        for (compared.files[0..shown]) |*difference| try difference.print(writer);
        if (compared.files.len > shown) {
            try writer.print("  and {d} more files\n", .{compared.files.len - shown});
        }
        const streams = [_]Difference{
            .{ .path = "stdout", .what = .{ .text = compared.stdout orelse undefined } },
            .{ .path = "stderr", .what = .{ .text = compared.stderr orelse undefined } },
        };
        if (compared.stdout != null) try streams[0].print(writer);
        if (compared.stderr != null) try streams[1].print(writer);
        try writer.print("  {s}exit code: {d} and {d}\n", .{
            if (compared.stdout == null and compared.stderr == null)
                "what was printed: the same    "
            else
                "",
            compared.a.code(),
            compared.b.code(),
        });
    }
};

/// Whether a build ended as its sample says it does.
fn end_expected(sample: *const Sample, ended: *const Ended) bool {
    const kind = sample.refused orelse return ended.code() == 0;
    if (ended.code() != 1) return false;
    var kinds: std.EnumSet(diagnostic.Kind) = .{};
    kinds_add(&kinds, ended.stderr);
    return kinds.contains(kind);
}

/// The kinds a build's errors are of, each written `error[<kind>]` at the
/// start of a line.
fn kinds_add(kinds: *std.EnumSet(diagnostic.Kind), stderr: []const u8) void {
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        const head = "error[";
        if (!std.mem.startsWith(u8, line, head)) continue;
        const end = std.mem.indexOfScalar(u8, line, ']') orelse continue;
        // Another list's (`command_error.zig`) is none of these.
        const kind = std.meta.stringToEnum(diagnostic.Kind, line[head.len..end]) orelse continue;
        kinds.insert(kind);
    }
}

fn fault_say(what: []const u8, ended: *const Ended) error{CommandFailed} {
    std.debug.print("test-compile: {s} ended with {d}:\n{s}{s}\n", .{
        what, ended.code(), ended.stdout, ended.stderr,
    });
    return error.CommandFailed;
}

const Command = struct {
    argv: []const []const u8,
    cwd: []const u8,
    environment: *const std.process.EnvMap,
    /// Killed after this long, if it runs still.
    kill_after_ms: ?u64 = null,
    /// Killed when this is true, if it runs still.
    kill_when: ?*const std.atomic.Value(bool) = null,

    /// How often `kill_when` is looked at.
    const poll_ms = 1;

    fn kill_now(command: *const Command, time_ms: u64) bool {
        if (command.kill_after_ms) |after| if (time_ms >= after) return true;
        return if (command.kill_when) |when| when.load(.acquire) else false;
    }

    /// How long its output may be waited for before this is asked again.
    fn wait_ms(command: *const Command, time_ms: u64) u64 {
        if (command.kill_when != null) return poll_ms;
        return (command.kill_after_ms orelse build_time_max_ms) -| time_ms;
    }
};

fn env_map_copy(arena: std.mem.Allocator, from: *const std.process.EnvMap) !std.process.EnvMap {
    var copy = std.process.EnvMap.init(arena);
    var entries = from.iterator();
    while (entries.next()) |entry| try copy.put(entry.key_ptr.*, entry.value_ptr.*);
    return copy;
}

/// Run a command to its end, in a process group of its own, which is killed
/// when it passes its time: a build starts `node`, and that one others.
fn command_run(arena: std.mem.Allocator, command: Command) !Ended {
    var child = std.process.Child.init(command.argv, arena);
    child.cwd = command.cwd;
    child.env_map = command.environment;
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    child.pgid = 0;
    try child.spawn();
    try child.waitForSpawn();
    errdefer {
        std.posix.kill(-child.id, std.posix.SIG.KILL) catch {};
        _ = child.wait() catch {};
    }

    const Streams = enum { stdout, stderr };
    var poller = std.io.poll(arena, Streams, .{
        .stdout = child.stdout.?,
        .stderr = child.stderr.?,
    });
    defer poller.deinit();

    var timer = try std.time.Timer.start();
    var killed = false;
    while (true) {
        const time_ms = timer.read() / std.time.ns_per_ms;
        if (time_ms >= build_time_max_ms) return error.BuildTookTooLong;
        if (!killed and command.kill_now(time_ms)) {
            // Then read on to the end of what it printed: that comes when
            // the last process of the group is gone, and nothing of it
            // writes in the project any more.
            try std.posix.kill(-child.id, std.posix.SIG.KILL);
            killed = true;
        }
        const wait_ms = if (killed) build_time_max_ms - time_ms else command.wait_ms(time_ms);
        if (!try poller.pollTimeout(wait_ms * std.time.ns_per_ms)) break;
        inline for (comptime std.enums.values(Streams)) |stream| {
            if (poller.fifo(stream).count > printed_max) return error.BuildPrintedTooMuch;
        }
    }
    return .{
        .stdout = try arena.dupe(u8, poller.fifo(.stdout).readableSlice(0)),
        .stderr = try arena.dupe(u8, poller.fifo(.stderr).readableSlice(0)),
        .term = try child.wait(),
    };
}
