//! The `tiger-web` CLI: the one program that is handed out. A single
//! Zig binary for project scaffolding, build, and dev.
//!
//! All tooling centralized in Zig per TB's principle: "Bash is not
//! cross platform, suffers from high accidental complexity, and is a
//! second language."
//!
//! Subcommands:
//!   new --ts <name>    Scaffold a TypeScript project
//!   build <path>       Scan annotations, generate dispatch, compile the server
//!   dev <path>         Build + server + sidecar + watch + reload
//!   start, trace, schema, benchmark
//!                      The project's server's own commands, passed on
//!                      to the server `build` left in the project
//!
//! The CLI holds no server. Every project gets its own, compiled from
//! the framework source this binary carries plus the file the scanner
//! writes for the project (docs/internal/decision-project-compile.md). `build`
//! leaves it at `tigerweb/bin/tiger-web`; `dev` builds a second one with
//! every check on and runs it as a child process.
//!
//! This file lives at the repository root because it embeds files from
//! packages/ and templates/, and a file can only embed what is at or
//! below the directory of its module's root.

const std = @import("std");
const stdx = @import("stdx");
const builtin = @import("builtin");
const assert = std.debug.assert;

const scanner = @import("src/annotation_scanner.zig");
const annotation_migrations = @import("src/annotation_migrations.zig");
const http = @import("src/framework/http.zig");
const failure_record = @import("src/framework/failure_record.zig");
const protocol = @import("src/framework/protocol.zig");
const admin = @import("src/framework/admin.zig");
const toolchain = @import("src/toolchain.zig");
const dev_machine = @import("src/dev_machine.zig");

/// The source a project's server is built from, packed by
/// `src/source_archive.zig` when this binary was built, and the id
/// that names the directory it is unpacked into.
const framework_source = @embedFile("framework_source");
const framework_source_id = @embedFile("framework_source_id");

/// The commit this binary was built from, passed on to every server it
/// builds: a server says at startup which source it is.
const git_commit: [40]u8 = @import("build_options").git_commit;

/// What the scanner writes for a project and the compiler reads.
const project_file_path = "tigerweb/project.generated.zig";

/// What the scanner writes for a project and the SDK's codegen reads:
/// every annotation, by phase. `dev` reads it for whether the project
/// has a worker (`manifest_has_worker`).
const manifest_path = "tigerweb/manifest.json";

/// The commands and their flags (`src/cli_arguments.zig`, which the
/// reference page of the command line is written from).
const arguments = @import("src/cli_arguments.zig");
const CLIArgs = arguments.CLIArgs;
const NewArgs = arguments.NewArgs;
const BuildArgs = arguments.BuildArgs;
const DevArgs = arguments.DevArgs;

const stderr = std.io.getStdErr().writer();

/// Whether to emit ANSI color codes (false when piped).
var use_color: bool = true;

fn init_color() void {
    use_color = std.posix.isatty(std.io.getStdOut().handle);
}

fn color(code: []const u8) []const u8 {
    return if (use_color) code else "";
}

pub const panic = @import("src/framework/panic.zig").panic;

pub fn main() !u8 {
    @import("src/framework/panic.zig").faults_install();
    init_color();

    var gpa_allocator = std.heap.GeneralPurposeAllocator(.{}){};
    defer switch (gpa_allocator.deinit()) {
        .ok => {},
        .leak => @panic("memory leak"),
    };

    const gpa = gpa_allocator.allocator();

    var args = try std.process.argsWithAllocator(gpa);
    defer args.deinit();

    try server_forward(gpa);

    const cli = stdx.flags(&args, CLIArgs);

    // What a command refused it has said. The process ends here, by
    // `main` returning, after every `defer` below it has run: `dev`'s
    // stop its server and sidecar.
    const result = switch (cli) {
        .new => |new_args| cmd_new(new_args),
        .build => |build_args| cmd_build(gpa, build_args),
        .dev => |dev_args| cmd_dev(gpa, dev_args),
    };
    result catch |err| switch (err) {
        error.BuildRefused,
        error.ProjectRefused,
        error.CommandFailed,
        error.ServerBuildFailed,
        => return 1,
        else => return err,
    };
    return 0;
}

// =============================================================
// tiger-web start | trace | schema | failures | replay | benchmark
// =============================================================

const server_commands = arguments.server_commands;
const server_commands_either = arguments.server_commands_either;

/// How `replay` runs a TypeScript project's handlers, from the
/// project's directory (`packages/ts/src/bin/tigerweb-replay.ts`): by
/// `node` itself, not `npx`, so that NODE_OPTIONS (`--inspect-brk`)
/// reaches the one process that runs them. The server's `replay` takes
/// any command (`--handlers`); this is the SDK this program installs.
const replay_handlers_typescript =
    "node --import tsx node_modules/tigerweb-node/src/bin/tigerweb-replay.ts";

comptime {
    for (server_commands_either) |either| {
        for (server_commands) |command| {
            if (std.mem.eql(u8, either, command)) break;
        } else unreachable;
    }
}

/// If the command is one of the server's, become the project's server.
///
/// This program holds no server, so it cannot run these itself. It
/// replaces itself with the server `build` left in the project
/// (`exec`, not a child process: nothing stays in between to pass
/// signals and exit codes through). The arguments go on unchanged, so
/// `tiger-web start ...` is one command line in a project directory
/// and on the machine the server is copied to. A command that is
/// the same from both takes the server `dev` left when `build` left none
/// (`server_for`).
///
/// Returns when the command is this program's own.
fn server_forward(gpa: std.mem.Allocator) !void {
    const argv = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, argv);

    if (argv.len < 2) return;
    for (server_commands) |command| {
        if (std.mem.eql(u8, argv[1], command)) break;
    } else return;

    const either = for (server_commands_either) |command| {
        if (std.mem.eql(u8, argv[1], command)) break true;
    } else false;
    const release_exists = path_exists(server_release_path);
    const dev_exists = path_exists(server_dev_path);
    const server_path = server_for(either, release_exists, dev_exists) orelse {
        if (either) {
            stderr.print(
                "error: no server at {s} or {s}: '{s}' is a command of this project's " ++
                    "server.\nBuild it or run it first, from the project's directory: " ++
                    "tiger-web build <handlers path>, or tiger-web dev <handlers path>\n",
                .{ server_release_path, server_dev_path, argv[1] },
            ) catch {};
        } else {
            stderr.print(
                "error: no server at {s}: '{s}' is a command of this project's server.\n" ++
                    "Build it first, from the project's directory: " ++
                    "tiger-web build <handlers path>\n",
                .{ server_release_path, argv[1] },
            ) catch {};
        }
        std.process.exit(1);
    };

    // `replay` runs the project's handlers: the SDK this program
    // installs, written again so that its replay entry is the one this
    // program carries, unless the command was given.
    const replay = std.mem.eql(u8, argv[1], "replay");
    const handlers_given = for (argv[2..]) |argument| {
        if (std.mem.startsWith(u8, argument, "--handlers")) break true;
    } else false;
    const handlers_add = replay and !handlers_given;
    if (handlers_add) ensure_package();

    const server_argv = try gpa.alloc([]const u8, argv.len + @intFromBool(handlers_add));
    defer gpa.free(server_argv);

    server_argv[0] = server_path;
    server_argv[1] = argv[1];
    // A flag before the positional arguments, where the server reads it.
    if (handlers_add) server_argv[2] = "--handlers=" ++ replay_handlers_typescript;
    const rest_at = 2 + @as(usize, @intFromBool(handlers_add));
    for (argv[2..], server_argv[rest_at..]) |argument, *target| target.* = argument;

    const err = std.process.execv(gpa, server_argv);
    stderr.print("error: could not run {s}: {}\n", .{ server_path, err }) catch {};
    std.process.exit(1);
}

/// Which of the project's servers a command is passed to: the one that
/// ships, `build`'s, when it exists; else, for a command
/// that is the same from both, the one `dev` runs; else none.
fn server_for(either: bool, release_exists: bool, dev_exists: bool) ?[]const u8 {
    if (release_exists) return server_release_path;
    if (either and dev_exists) return server_dev_path;
    return null;
}

fn path_exists(path: []const u8) bool {
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

// =============================================================
// tiger-web new
// =============================================================

fn cmd_new(args: NewArgs) !void {
    if (!args.ts) {
        stderr.print("error: specify a language: --ts\n", .{}) catch {};
        std.process.exit(1);
    }

    const name = args.name;
    const stdout = std.io.getStdOut().writer();

    // Create project directory.
    std.fs.cwd().makeDir(name) catch |err| switch (err) {
        error.PathAlreadyExists => {
            stderr.print("error: '{s}' already exists.\n", .{name}) catch {};
            std.process.exit(1);
        },
        else => return err,
    };

    // Write template files. No framework code — that lives in the "tigerweb-node" npm package.
    const templates = .{
        .{ "schema.sql", @embedFile("templates/ts/schema.sql") },
        // The first migration is the first schema: the same bytes.
        .{ "migrations/0001_initial.sql", @embedFile("templates/ts/schema.sql") },
        .{ ".tigerweb", @embedFile("templates/ts/dot-tigerweb") },
        .{ ".gitignore", @embedFile("templates/ts/dot-gitignore") },
        .{ "Dockerfile", @embedFile("templates/ts/Dockerfile") },
        .{ ".dockerignore", @embedFile("templates/ts/dot-dockerignore") },
        .{ "package.json", @embedFile("templates/ts/package.json") },
        // The lockfile, so that a new project's first `npm install`
        // installs the packages this repository's gates passed with,
        // down to esbuild, which tsx asks for as a range: exact
        // versions in package.json pin only the packages it names.
        // It names no project: npm writes the project's name into it
        // on the first install, and changes nothing else.
        .{ "package-lock.json", @embedFile("templates/ts/package-lock.json") },
        .{ "tsconfig.json", @embedFile("templates/ts/tsconfig.json") },
        .{ "src/list_items.ts", @embedFile("templates/ts/src/list_items.ts") },
        .{ "src/create_item.ts", @embedFile("templates/ts/src/create_item.ts") },
    };

    const dir = try std.fs.cwd().openDir(name, .{});
    dir.makeDir("src") catch {};
    dir.makeDir(annotation_migrations.migrations_dir) catch {};
    // tigerweb/ directory is created by `tiger-web build` for generated output only.

    inline for (templates) |t| {
        const path = t[0];
        const content = t[1];
        if (std.mem.indexOfScalar(u8, path, '/')) |_| {
            // Has subdirectory — already created above.
        }
        const file = try dir.createFile(path, .{});
        defer file.close();

        try file.writeAll(content);
    }

    try stdout.print(
        \\
        \\  Created {s}/
        \\
        \\  Next steps:
        \\    cd {s}
        \\    npm install
        \\    tiger-web dev src/
        \\
        \\
    , .{ name, name });
}

// =============================================================
// tiger-web build
// =============================================================

/// The server a user ships: optimized, cheap assertions on.
const server_release_path = "tigerweb/bin/tiger-web";
/// The server `dev` runs: Debug, so the expensive checks are on too and
/// a rebuild takes seconds. Kept apart so that `dev` never replaces
/// the one that ships.
const server_dev_path = "tigerweb/dev/bin/tiger-web";

fn cmd_build(gpa: std.mem.Allocator, args: BuildArgs) !void {
    const stdout = std.io.getStdOut().writer();
    try project_generate(gpa, args.path, .{
        .registry_check = args.check,
        .development = false,
    });
    try server_compile(gpa, .ReleaseSafe, args.cpu);
    try stdout.print("Build complete: {s}\n", .{server_release_path});
}

/// Scan the handlers and write the project's generated files: the
/// registry, the manifest, the Zig file the server is compiled with,
/// the copy of the handlers that runs and the client file
/// (`src/annotation_client.zig`), and
/// whatever the project's build hook makes of them.
fn project_generate(
    gpa: std.mem.Allocator,
    path: []const u8,
    options: struct { registry_check: bool, development: bool },
) !void {
    // Ensure the tigerweb-node package is extracted to node_modules/tigerweb-node/.
    // The binary bundles the package — no npm install needed.
    ensure_package();

    // Arena for scanner (allocates freely, freed after scan completes).
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const allocator = arena.allocator();

    // Read and parse .tigerweb file.
    const dot_tigerweb = read_dot_tigerweb(allocator) orelse return error.ProjectRefused;
    const build_hook = dot_tigerweb.values.get(.build) orelse {
        stderr.print("error: .tigerweb file missing 'build' hook\n", .{}) catch {};
        return error.ProjectRefused;
    };
    const body_max = parse_body_max(dot_tigerweb) orelse return error.ProjectRefused;

    // Ensure tigerweb/ directory exists for generated output.
    std.fs.cwd().makeDir("tigerweb") catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    // Step 1: Run the annotation scanner (linked in-process — no subprocess).
    try scanner.scan(allocator, .{
        .scan_dir = path,
        .manifest_path = manifest_path,
        .registry_path = "tigerweb/operations.json",
        .registry_check = options.registry_check,
        .project_zig_path = project_file_path,
        .body_max = body_max.value,
        .client = .{ .development = options.development },
        .schema_dir = ".",
    });

    // Step 2: Run the user's build hook (from .tigerweb file).
    try run_cmd(allocator, &.{ "sh", "-c", build_hook });

    // Step 3: the copy of the handlers the scan made, put in place of
    // the one that ran, now that the module importing it is written.
    try scanner.client_swap(allocator, .{ .development = options.development });
}

/// Compile the project's server from the generated project file. The
/// first build on a machine downloads the compiler and compiles SQLite;
/// after that only what changed is compiled. On a compile error the
/// compiler has printed it and the previous server, if any, is still
/// in place.
fn server_compile(
    gpa: std.mem.Allocator,
    optimize: toolchain.Optimize,
    cpu: toolchain.Cpu,
) !void {
    var arena_instance = std.heap.ArenaAllocator.init(gpa);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();

    var cache = try toolchain.cache_open(arena);
    defer cache.dir.close();

    const zig_exe = try toolchain.compiler_ensure(arena, cache.dir, cache.path);
    const source_path = try toolchain.source_ensure(
        arena,
        cache.dir,
        cache.path,
        framework_source,
        framework_source_id,
    );
    const prefix = switch (optimize) {
        .ReleaseSafe => "tigerweb",
        .Debug => "tigerweb/dev",
    };
    try std.fs.cwd().makePath(prefix);
    try toolchain.server_build(arena, .{
        .zig_exe = zig_exe,
        .source_path = source_path,
        .cache_dir_path = cache.path,
        .project_file = try std.fs.cwd().realpathAlloc(arena, project_file_path),
        .prefix = try std.fs.cwd().realpathAlloc(arena, prefix),
        .optimize = optimize,
        .cpu = cpu,
        .git_commit = &git_commit,
    });
}

// =============================================================
// tiger-web dev
// =============================================================

fn cmd_dev(gpa: std.mem.Allocator, args: DevArgs) !void {
    const path = args.path;
    const stdout = std.io.getStdOut().writer();

    // Deadline: if --timeout=N, exit after N seconds (for CI/testing).
    const deadline: ?i128 = if (args.timeout > 0)
        std.time.nanoTimestamp() + @as(i128, args.timeout) * std.time.ns_per_s
    else
        null;

    if (dev_refused(gpa)) std.process.exit(1);
    const hooks = try read_dev_hooks(gpa);
    defer gpa.free(hooks.dot_tigerweb.content);

    try project_generate(gpa, path, .{ .registry_check = false, .development = true });
    // Watched from before the first compile, which takes the longest: a
    // file saved during it is a change the loop below then finds.
    var watcher = try FileWatcher.init(gpa, path);
    try stdout.print("{s}[server]{s}  building...\n", .{ color("\x1b[36m"), color("\x1b[0m") });
    try server_compile(gpa, .Debug, .baseline);

    // Handlers reach the signal's flag, not the server: installed
    // before it exists, so there is no moment at which a Ctrl-C leaves
    // it running. (A Ctrl-C at a terminal reaches the server too: it
    // kills the processes it started and dies.)
    install_signal_handlers();

    var dev = DevProcesses{
        .gpa = gpa,
        .db_name = hooks.db_name,
        .start_hook = hooks.start_hook,
        .port = args.port,
        .workers_run = try manifest_has_worker(gpa),
        .server = null,
        .starting = null,
        .running_said = false,
    };
    defer dev.stop();

    try dev.start_or_wait(null);
    try dev_watch_loop(gpa, path, deadline, &dev, &watcher);
}

/// Whether `dev` cannot work on this machine or in this folder
/// (`dev_machine.zig`), said on standard error. A check that fails is not
/// a refusal: `dev` goes on, and says what it then meets.
fn dev_refused(gpa: std.mem.Allocator) bool {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const refusal = (dev_machine.check(arena) catch return false) orelse return false;
    const project_path = std.fs.cwd().realpathAlloc(arena, ".") catch ".";
    dev_machine.write(stderr, refusal, project_path) catch {};
    return true;
}

/// Hooks read from .tigerweb — the three fields cmd_dev needs, parsed once.
const DevHooks = struct {
    dot_tigerweb: DotTigerweb, // owned by caller; holds the backing storage
    start_hook: []const u8,
    db_name: []const u8,
};

fn read_dev_hooks(gpa: std.mem.Allocator) !DevHooks {
    // The same reader as the build's (`project_generate`, which `dev`
    // runs next and which reads `body_max`).
    const dot_tigerweb = read_dot_tigerweb(gpa) orelse std.process.exit(1);
    const start_hook = dot_tigerweb.values.get(.start) orelse {
        gpa.free(dot_tigerweb.content);
        stderr.print("error: .tigerweb file missing 'start' hook\n", .{}) catch {};
        std.process.exit(1);
    };
    const db_name = dot_tigerweb.values.get(.db) orelse "tiger_web.db";
    return .{ .dot_tigerweb = dot_tigerweb, .start_hook = start_hook, .db_name = db_name };
}

/// The worker processes `dev` has the server start for a project with a
/// worker (`--workers`): two, so that one run past its deadline does not
/// hold up every other while the server waits out its grace, and fewer
/// than a server's default, as a developer's machine runs a run or two
/// at once.
const dev_worker_processes = 2;

comptime {
    assert(dev_worker_processes >= 1);
    assert(dev_worker_processes <= protocol.worker_processes_max);
}

/// How long `dev` waits for the server to answer a command on its admin
/// socket. The server reads the socket once a tick (10 ms); only a
/// server that is not running its loop takes longer.
const admin_answer_timeout_s = 5;

/// How long the handlers may take to be ready before `dev` says that
/// they are not. They take a fifth of a second to a second; ten times
/// that is a cold disk at worst, or a module that waits for something.
const handlers_slow_s = 10;

/// How often `dev` asks whether they are, while they are starting: a
/// person does not notice it, and the server reads its admin socket
/// once a tick (10 ms).
const handlers_poll_ms = 50;

/// Whether the server's handlers are ready. A server that does not
/// answer has not said that they are; one that exited is
/// `DevProcesses.server_check`'s to find.
fn sidecars_status(port: u16) admin.SidecarsStatus {
    var answer_buffer: [64]u8 = undefined;
    const answer = admin.request(
        port,
        admin.sidecars_status_line,
        &answer_buffer,
        admin_answer_timeout_s,
    ) catch return .starting;
    return std.meta.stringToEnum(admin.SidecarsStatus, answer) orelse .starting;
}

/// The project's server, which `dev` runs as production runs one
/// (`start ... -- <command>`): the server starts the sidecar and, for a
/// project with a worker, its worker processes, each of which runs one
/// worker's run at a time (`TIGERWEB_ROLE=worker`); it kills the one it
/// gives up on and starts each that exits again. Only the parent of a
/// process can signal it with no risk of reaching another that took its
/// pid. `dev` asks the server to replace them all when a handler changed
/// (`sidecars_restart`).
const DevProcesses = struct {
    gpa: std.mem.Allocator,
    db_name: []const u8,
    start_hook: []const u8,
    /// 0 until the first server has started and said which port it
    /// got. Later servers are started on that same port, so the address
    /// printed at the start stays true across rebuilds.
    port: u16,
    /// The project has a worker (`manifest_has_worker`), as of the last
    /// scan: the server starts its worker processes (it reads the same
    /// fact from its build, `App.has_workers`).
    workers_run: bool,
    server: ?ServerChild,
    /// The handlers are starting: their process has not told the server
    /// that it is ready, so every page is the failure page. Null once it
    /// has (`ready_check`).
    starting: ?Starting,
    /// The address was printed as one that serves pages.
    running_said: bool,

    const Starting = struct {
        since_ns: i128,
        /// What a saved file had restarted, said once it serves; null at
        /// the start of `dev`. The first server that serves is said to be
        /// running, whichever it is: the start's may have been refused
        /// (`start_or_wait`).
        reloaded: ?Reloaded,
        /// Said once each, however long it lasts.
        failed_said: bool = false,
        slow_said: bool = false,
    };

    fn start(dev: *DevProcesses) !void {
        assert(dev.server == null);
        dev.server = try ServerChild.spawn(dev.gpa, .{
            .port = dev.port,
            .db_name = dev.db_name,
            .start_hook = dev.start_hook,
        });
        dev.port = dev.server.?.port;
    }

    /// `start`, and `ready_check` says when the handlers are ready, and
    /// what was reloaded. A server that refused to start has said why (a
    /// migration that failed, or was changed after it was applied): what
    /// to do about it is most often in a file, so `dev` goes on with no
    /// server and tries again at the next save.
    fn start_or_wait(dev: *DevProcesses, reloaded: ?Reloaded) !void {
        dev.starting = null;
        dev.start() catch |err| switch (err) {
            error.ServerExitedBeforeReady => {
                stderr.print("{s}[server]{s}  did not start, for what is said above. " ++
                    "Waiting for the next save\n", .{
                    color("\x1b[31m"), color("\x1b[0m"),
                }) catch {};
                assert(dev.server == null);
                return;
            },
            else => return err,
        };
        dev.starting = .{ .since_ns = std.time.nanoTimestamp(), .reloaded = reloaded };
    }

    /// A server that stopped on its own has found something wrong, and
    /// the reason is on stderr above. It is not restarted: `dev` ends;
    /// but for an assertion (`failure_record.assertion_stop_exit_code`,
    /// piece 9.5): its record says where it is, and the server starts
    /// again at the next save (`dev_reload` with no server).
    fn server_check(dev: *DevProcesses) !void {
        if (dev.server == null) return; // `start_or_wait`.
        const exit_code = dev.server.?.check_exited() orelse return;
        dev.server.?.remove_leftovers();
        dev.server = null;
        dev.starting = null;
        if (exit_code == failure_record.assertion_stop_exit_code) {
            assertion_say(dev.gpa, dev.db_name);
            stderr.print("{s}[server]{s}  stopped at an assertion. Waiting for the next " ++
                "save\n", .{ color("\x1b[31m"), color("\x1b[0m") }) catch {};
            return;
        }
        stderr.print("{s}[server]{s}  exited (code {d})\n", .{
            color("\x1b[31m"), color("\x1b[0m"), exit_code,
        }) catch {};
        return error.ServerExited;
    }

    /// Have the server replace its sidecar and its worker processes: a
    /// handler changed, and every process that runs handlers takes the
    /// new code. What they held ends as at any process's end: a request
    /// waiting on one gets the failure page, nothing applied; a run in
    /// a worker process ends `no_answer` and its failure operation runs,
    /// in the new sidecar (`docs/guide/workers.md`); nothing is run
    /// again. The server answers once it has asked the kills and the
    /// supervisor will start the new processes; they serve once they
    /// have loaded the handlers and paired.
    fn sidecars_restart(dev: *DevProcesses) !void {
        const server = &dev.server.?;
        var answer_buffer: [256]u8 = undefined;
        const answer = admin.request(
            server.port,
            admin.sidecars_restart_line,
            &answer_buffer,
            admin_answer_timeout_s,
        ) catch |err| {
            stderr.print("error: the server on port {d} did not take the restart of its " ++
                "sidecars ({s})\n", .{ server.port, @errorName(err) }) catch {};
            return err;
        };
        if (!std.mem.startsWith(u8, answer, admin.sidecars_restart_answer)) {
            stderr.print("error: the server refused the restart of its sidecars: {s}\n", .{
                answer,
            }) catch {};
            return error.SidecarsRestartRefused;
        }
    }

    /// While the handlers are starting, ask the server whether they are
    /// ready, and say so once: that `dev` is running, or what was
    /// reloaded. Say as well when they failed to start or are slow:
    /// nothing here waits, so a fix saved meanwhile is taken, and
    /// handlers that start late are still told of.
    fn ready_check(dev: *DevProcesses, path: []const u8) !void {
        const starting = if (dev.starting) |*starting| starting else return;
        const stdout = std.io.getStdOut().writer();
        switch (sidecars_status(dev.server.?.port)) {
            .ready => {
                const reloaded = starting.reloaded;
                dev.starting = null;
                if (dev.running_said) return dev.reloaded_print(reloaded.?);
                dev.running_said = true;
                try stdout.print(
                    \\
                    \\  {s}Tiger Web running on http://localhost:{d}{s}
                    \\  Watching {s} for changes...
                    \\
                    \\
                , .{ color("\x1b[1m"), dev.port, color("\x1b[0m"), path });
            },
            .failed => {
                if (starting.failed_said) return;
                starting.failed_said = true;
                try stdout.print(
                    \\{s}[sidecar]{s} your handlers did not start: the process that runs them ended,
                    \\          and what it said is above. Until they start, every page of
                    \\          http://localhost:{d} is "Something went wrong". Save a fix in {s}.
                    \\
                , .{ color("\x1b[31m"), color("\x1b[0m"), dev.port, path });
            },
            .starting => {
                const waited_ns = std.time.nanoTimestamp() - starting.since_ns;
                if (waited_ns < handlers_slow_s * std.time.ns_per_s) return;
                if (starting.slow_said) return;
                starting.slow_said = true;
                try stdout.print(
                    \\{s}[sidecar]{s} your handlers are not ready after {d} s. Until they are, every page
                    \\          of http://localhost:{d} is "Something went wrong". Code that runs as
                    \\          a handler file loads (outside its functions) can hold them up.
                    \\
                , .{ color("\x1b[33m"), color("\x1b[0m"), handlers_slow_s, dev.port });
            },
        }
    }

    fn reloaded_print(dev: *const DevProcesses, reloaded: Reloaded) !void {
        try std.io.getStdOut().writer().print("{s}[watch]{s}   {s}\n", .{
            color("\x1b[33m"),
            color("\x1b[0m"),
            switch (reloaded) {
                .sidecar => if (dev.workers_run)
                    "sidecar and worker processes restarted"
                else
                    "sidecar restarted",
                .server_and_sidecar => if (dev.workers_run)
                    "server rebuilt, server, sidecar and worker processes restarted"
                else
                    "server rebuilt, server and sidecar restarted",
            },
        });
    }

    /// The server: as it stops it kills the processes it started.
    /// Idempotent.
    fn stop(dev: *DevProcesses) void {
        if (dev.server) |*server| server.stop();
        dev.server = null;
    }
};

/// Whether the project has a worker: an annotation of phase `worker` in
/// the manifest the last scan wrote. `dev` starts no worker process for
/// a project with none, as a supervised server starts none for it
/// (`App.has_workers`, compiled from the same scan).
fn manifest_has_worker(gpa: std.mem.Allocator) !bool {
    const size_max = 16 * 1024 * 1024;
    const content = try std.fs.cwd().readFileAlloc(gpa, manifest_path, size_max);
    defer gpa.free(content);

    // Only the phases are read; the scanner wrote and checked the rest.
    const Manifest = struct { annotations: []const struct { phase: []const u8 } };
    const parsed = std.json.parseFromSlice(Manifest, gpa, content, .{
        .ignore_unknown_fields = true,
    }) catch |err| {
        stderr.print("error: {s}: not a manifest the scanner wrote: {}\n", .{
            manifest_path,
            err,
        }) catch {};
        return error.ManifestInvalid;
    };
    defer parsed.deinit();

    for (parsed.value.annotations) |annotation| {
        if (std.mem.eql(u8, annotation.phase, @tagName(scanner.Phase.worker))) return true;
    }
    return false;
}

/// The project's server, running as a child process.
const ServerChild = struct {
    child: std.process.Child,
    port: u16,
    shm_name_buf: [32]u8,
    shm_name_len: u8,
    sock_path_buf: [64]u8,
    sock_path_len: u8,

    const Options = struct {
        /// 0 lets the server pick one.
        port: u16,
        db_name: []const u8,
        /// The `.tigerweb` `start` line: a shell command, which the
        /// server runs with `sh -c` for each process it starts, given
        /// `SHM`, `SOCK` and `TIGERWEB_ROLE` in its environment.
        start_hook: []const u8,
    };

    /// Start the server and wait until it is ready: listening, its
    /// shared memory created and its admin socket open, its sidecar
    /// processes started. What the server and its sidecars write to
    /// stdout after the line that says it is ready goes on to this
    /// process's stdout (`output_forward`).
    fn spawn(gpa: std.mem.Allocator, options: Options) !ServerChild {
        const port = options.port;
        var server = ServerChild{
            .child = undefined,
            .port = 0,
            .shm_name_buf = undefined,
            .shm_name_len = 0,
            .sock_path_buf = undefined,
            .sock_path_len = 0,
        };
        // Named for this process, so two `dev` sessions never share one.
        const sock = std.fmt.bufPrint(
            &server.sock_path_buf,
            "/tmp/tigerweb-dev-{d}.sock",
            .{std.c.getpid()},
        ) catch unreachable;
        server.sock_path_len = @intCast(sock.len);

        var port_buf: [16]u8 = undefined;
        var db_buf: [256]u8 = undefined;
        var sidecar_buf: [96]u8 = undefined;
        const argv = [_][]const u8{
            server_dev_path,
            "start",
            std.fmt.bufPrint(&port_buf, "--port={d}", .{port}) catch unreachable,
            std.fmt.bufPrint(&db_buf, "--db={s}", .{options.db_name}) catch
                return error.DbNameTooLong,
            std.fmt.bufPrint(&sidecar_buf, "--sidecar={s}", .{sock}) catch unreachable,
            // A project with no worker gets none, whatever this says.
            std.fmt.comptimePrint("--workers={d}", .{dev_worker_processes}),
            "--log-quiet",
            // On the developer's machine, every CALL answered is kept
            // with its answer, a failure's too, for replay; in a ring
            // larger than a server's default, as successes share it
            // (`failure_record.slots_development`).
            "--failures-calls",
            std.fmt.comptimePrint("--failures={d}", .{failure_record.slots_development}),
            // A failure's page shows its record: what the handler threw
            // and the commands to read and replay it. Only here: a
            // server started any other way says only the reference.
            "--failures-on-page",
            // The processes the server starts: the `start` hook, through
            // a shell, as the line is one.
            "--",
            "sh",
            "-c",
            options.start_hook,
        };
        server.child = std.process.Child.init(&argv, gpa);
        server.child.stdin_behavior = .Ignore;
        server.child.stdout_behavior = .Pipe;
        server.child.stderr_behavior = .Inherit;
        try server.child.spawn();
        errdefer _ = server.child.kill() catch {};

        server.port = try read_ready_port(server.child.stdout.?);
        if (port != 0) assert(server.port == port);

        // Its sidecars write to its stdout, which is this pipe: drained
        // for as long as anyone writes to it, or they would stop when it
        // fills. The thread owns the pipe from here (the Child would
        // close it at the wait), and ends at its end of file.
        const output = server.child.stdout.?;
        server.child.stdout = null;
        const thread = std.Thread.spawn(.{}, output_forward, .{output}) catch |err| {
            output.close();
            return err;
        };
        thread.detach();

        // The server's shared memory is named after its port
        // (`wire_sidecar` in framework/server.zig).
        const shm = std.fmt.bufPrint(&server.shm_name_buf, "tiger-{d}", .{server.port}) catch
            unreachable;
        server.shm_name_len = @intCast(shm.len);
        return server;
    }

    /// Copy what the server and the processes it started write to
    /// stdout on to this process's, until the last of them closes it.
    fn output_forward(output: std.fs.File) void {
        defer output.close();

        const stdout = std.io.getStdOut();
        var buffer: [4096]u8 = undefined;
        while (true) {
            const count = output.read(&buffer) catch return;
            if (count == 0) return;
            stdout.writeAll(buffer[0..count]) catch return;
        }
    }

    /// The first line the server writes to stdout is its port, written
    /// when it is ready (`emit_readiness_signal` in main.zig). End of
    /// file first means it exited; why is on stderr, which it shares
    /// with this process. No timeout: one of the two always happens.
    fn read_ready_port(stdout: std.fs.File) !u16 {
        var line_buf: [16]u8 = undefined;
        var line_len: usize = 0;
        while (line_len < line_buf.len) {
            const read = try stdout.read(line_buf[line_len..][0..1]);
            if (read == 0) {
                return error.ServerExitedBeforeReady;
            }
            if (line_buf[line_len] == '\n') {
                const port = try std.fmt.parseInt(u16, line_buf[0..line_len], 10);
                if (port == 0) return error.ServerReadyLineInvalid;
                return port;
            }
            line_len += 1;
        }
        return error.ServerReadyLineInvalid;
    }

    fn shm_name(server: *const ServerChild) []const u8 {
        return server.shm_name_buf[0..server.shm_name_len];
    }

    fn sock_path(server: *const ServerChild) []const u8 {
        return server.sock_path_buf[0..server.sock_path_len];
    }

    /// Non-blocking: the exit code if the server has exited on its own.
    fn check_exited(server: *ServerChild) ?u32 {
        const result = std.posix.waitpid(server.child.id, std.c.W.NOHANG);
        if (result.pid == 0) return null;
        return if (std.c.W.IFEXITED(result.status))
            std.c.W.EXITSTATUS(result.status)
        else
            128 + @as(u32, std.c.W.TERMSIG(result.status));
    }

    /// Stop the server and remove what it leaves behind when stopped by
    /// a signal: its two shared memory regions and the sidecar socket.
    /// The signal is SIGTERM: the server kills the processes it started,
    /// then dies by it (main.zig, `stop_signal_check`).
    fn stop(server: *ServerChild) void {
        _ = server.child.kill() catch {};
        server.remove_leftovers();
    }

    fn remove_leftovers(server: *const ServerChild) void {
        var name_buf: [48]u8 = undefined;
        const requests = std.fmt.bufPrintZ(&name_buf, "/{s}", .{server.shm_name()}) catch
            unreachable;
        _ = std.c.shm_unlink(requests.ptr);
        const workers = std.fmt.bufPrintZ(&name_buf, "/{s}-workers", .{server.shm_name()}) catch
            unreachable;
        _ = std.c.shm_unlink(workers.ptr);
        std.fs.cwd().deleteFile(server.sock_path()) catch {};
    }
};

fn dev_watch_loop(
    gpa: std.mem.Allocator,
    path: []const u8,
    deadline: ?i128,
    dev: *DevProcesses,
    watcher: *FileWatcher,
) !void {
    const stdout = std.io.getStdOut().writer();

    while (true) {
        if (shutdown_requested.load(.acquire)) {
            try stdout.print(
                "\n{s}[dev]{s}     shutting down...\n",
                .{ color("\x1b[36m"), color("\x1b[0m") },
            );
            return;
        }

        try dev.server_check();
        try dev.ready_check(path);

        // Poll in 1s slices so we re-check signals, child liveness,
        // and the optional deadline between waits; in short ones while
        // the handlers are starting.
        const slice_ms: i32 = if (dev.starting == null) 1000 else handlers_poll_ms;
        const poll_ms: i32 = if (deadline) |dl| blk: {
            const remaining_ns = dl - std.time.nanoTimestamp();
            if (remaining_ns <= 0) {
                try stdout.print(
                    "{s}[dev]{s}     timeout reached, shutting down\n",
                    .{ color("\x1b[36m"), color("\x1b[0m") },
                );
                return;
            }
            const remaining_ms_clamped =
                @min(@divFloor(remaining_ns, std.time.ns_per_ms), slice_ms);
            const remaining_ms: i32 = @intCast(remaining_ms_clamped);
            break :blk remaining_ms;
        } else slice_ms;

        if (!watcher.wait(poll_ms)) continue;

        // The wait can be a second long: a server that died during it
        // is not reloaded into.
        try dev.server_check();

        try stdout.print(
            "{s}[watch]{s}   change detected, rebuilding...\n",
            .{ color("\x1b[33m"), color("\x1b[0m") },
        );
        dev_reload(gpa, path, dev) catch |err| switch (err) {
            error.ServerBuildFailed, error.ScanFailed => {
                try stdout.print("{s}[watch]{s}   build failed — {s}\n", .{
                    color("\x1b[33m"),
                    color("\x1b[0m"),
                    if (dev.server == null)
                        "no server is running"
                    else
                        "still running the previous build",
                });
                continue;
            },
            else => return err,
        };
    }
}

const Reloaded = enum { sidecar, server_and_sidecar };

/// The newest assertion's record in `<db>.failures`, said: its action,
/// its reference and its text, which says where the assertion is. A file
/// that cannot be read says nothing more than the server's log above.
fn assertion_say(gpa: std.mem.Allocator, db_name: []const u8) void {
    const path = std.fmt.allocPrintZ(gpa, "{s}.failures", .{db_name}) catch return;
    defer gpa.free(path);

    const file = std.fs.cwd().openFileZ(path, .{}) catch return;
    defer file.close();

    const source: failure_record.Target = .{ .file = file.handle };
    const file_header = failure_record.file_header_read(source) orelse return;
    var header: failure_record.SlotHeader = undefined;
    _ = failure_record.newest_of_cause(
        source,
        file_header.slot_count,
        .sidecar_assertion,
        &header,
    ) orelse return;
    stderr.print("{s}[server]{s}  assertion failed: {}\n" ++
        "           tiger-web failures {s} {x:0>32}\n", .{
        color("\x1b[31m"),
        color("\x1b[0m"),
        std.zig.fmtEscapes(header.text()),
        db_name,
        header.reference,
    }) catch {};
}

/// A source file changed. Rescan, and sort the change by what it did
/// to the project file the server is compiled with:
///
/// - the same bytes: only handler bodies changed, which live in the
///   sidecar. Restart the sidecar.
/// - different bytes: an operation, status, route or prefetch query
///   changed, which are compiled into the server. Compile it, then
///   restart both. The file ends with the build's digest, which also
///   covers the manifest: a change the server does not read (a bound
///   function's name, a handler's file) recompiles it too, so the
///   server and the table are always of one build.
///
/// The scanner is deterministic, so "the same bytes" is the whole test.
/// If the scan or the compile fails, nothing is restarted: the server
/// and the sidecar that are running still agree with each other.
///
/// `schema.sql` and the migrations are in the project file by their
/// digests, so a change to one is the second kind: the new server applies
/// the migration as it starts, or refuses to start (`start_or_wait`).
///
/// What was restarted is said once it serves (`DevProcesses.ready_check`).
fn dev_reload(gpa: std.mem.Allocator, path: []const u8, dev: *DevProcesses) !void {
    const size_max = 16 * 1024 * 1024;
    const before = try std.fs.cwd().readFileAlloc(gpa, project_file_path, size_max);
    defer gpa.free(before);

    project_generate(gpa, path, .{
        .registry_check = false,
        .development = true,
    }) catch return error.ScanFailed;
    // Read now, taken when the processes are restarted: a compile that
    // fails leaves the processes, and what they were started for, as
    // they are.
    const workers_run = try manifest_has_worker(gpa);

    const after = try std.fs.cwd().readFileAlloc(gpa, project_file_path, size_max);
    defer gpa.free(after);

    if (std.mem.eql(u8, before, after) and dev.server != null) {
        // The project file ends with the digest of the manifest too: the
        // same bytes are the same annotations, a worker's among them.
        assert(workers_run == dev.workers_run);
        try dev.sidecars_restart();
        dev.starting = .{ .since_ns = std.time.nanoTimestamp(), .reloaded = .sidecar };
        return;
    }

    try server_compile(gpa, .Debug, .baseline);
    dev.stop();
    dev.workers_run = workers_run;
    try dev.start_or_wait(.server_and_sidecar);
}

// =============================================================
// .tigerweb file parsing
// =============================================================

/// The keys of a .tigerweb file: the one list. The file is read into a
/// value per key (`DotTigerweb.values`), so a key the code reads is
/// named by this enum and cannot be missing from it, and a key the
/// file has that is not here stops the command that reads it: a
/// misspelt key would otherwise do nothing and tell nobody.
const DotTigerwebKey = enum { build, start, db, body_max };

/// "build, start, db, body_max", for the message about an unknown key.
const dot_tigerweb_keys_text = keys: {
    var text: []const u8 = "";
    for (std.meta.fieldNames(DotTigerwebKey), 0..) |name, index| {
        text = text ++ (if (index == 0) "" else ", ") ++ name;
    }
    break :keys text;
};

/// A .tigerweb file, read and checked. The values are slices of
/// `content`, which the caller frees.
const DotTigerweb = struct {
    content: []const u8,
    values: std.EnumArray(DotTigerwebKey, ?[]const u8),
};

/// Read .tigerweb file from cwd. Returns null and prints error on failure.
fn read_dot_tigerweb(allocator: std.mem.Allocator) ?DotTigerweb {
    const content = std.fs.cwd().readFileAlloc(allocator, ".tigerweb", 4096) catch {
        stderr.print(
            "error: no .tigerweb file — run 'tiger-web new' or create one with:\n" ++
                "  build = <your build command>\n" ++
                "  start = exec <your sidecar command, the process itself: no npx>\n",
            .{},
        ) catch {};
        return null;
    };
    const values = dot_tigerweb_parse(content) orelse {
        allocator.free(content);
        return null;
    };
    return .{ .content = content, .values = values };
}

/// The lines of a .tigerweb file. A line is blank, a comment (`#` in
/// its first column), or `key = value`: the key in the first column,
/// one of `DotTigerwebKey`, at most once in the file, and a value that
/// is not empty. Spaces around `=` and at the end of the line are not
/// part of the key or the value; a `\r` before the newline is dropped.
/// Anything else prints the file, the line and what is wrong with it,
/// and returns null.
fn dot_tigerweb_parse(content: []const u8) ?std.EnumArray(DotTigerwebKey, ?[]const u8) {
    var values = std.EnumArray(DotTigerwebKey, ?[]const u8).initFill(null);
    var lines_given = std.EnumArray(DotTigerwebKey, u32).initFill(0);
    var line_number: u32 = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line_raw| {
        line_number += 1;
        const line = std.mem.trimRight(u8, line_raw, " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '#') continue;

        const equals = std.mem.indexOfScalar(u8, line, '=') orelse {
            dot_tigerweb_line_refuse(line_number, "the line is not `key = value`: `{s}`", .{line});
            return null;
        };
        const key_text = std.mem.trimRight(u8, line[0..equals], " \t");
        const value = std.mem.trimLeft(u8, line[equals + 1 ..], " \t");
        if (key_text.len == 0 or line[0] == ' ' or line[0] == '\t') {
            dot_tigerweb_line_refuse(
                line_number,
                "the line is not `key = value` with the key in the first column: `{s}`",
                .{line},
            );
            return null;
        }
        const key = std.meta.stringToEnum(DotTigerwebKey, key_text) orelse {
            if (dot_tigerweb_key_near(key_text)) |near| {
                dot_tigerweb_line_refuse(
                    line_number,
                    "unknown key `{s}`; did you mean `{s}`? The keys are: " ++
                        dot_tigerweb_keys_text,
                    .{ key_text, @tagName(near) },
                );
            } else {
                dot_tigerweb_line_refuse(
                    line_number,
                    "unknown key `{s}`. The keys are: " ++ dot_tigerweb_keys_text,
                    .{key_text},
                );
            }
            return null;
        };
        if (values.get(key) != null) {
            dot_tigerweb_line_refuse(line_number, "`{s}` is given twice, first on line {d}", .{
                key_text,
                lines_given.get(key),
            });
            return null;
        }
        if (value.len == 0) {
            dot_tigerweb_line_refuse(line_number, "`{s}` has no value", .{key_text});
            return null;
        }
        values.set(key, value);
        lines_given.set(key, line_number);
    }
    return values;
}

fn dot_tigerweb_line_refuse(line_number: u32, comptime format: []const u8, args: anytype) void {
    assert(line_number > 0);
    stderr.print("error: .tigerweb:{d}: " ++ format ++ "\n", .{line_number} ++ args) catch {};
}

/// The one key `key_text` is a misspelling of: the key at the least
/// edit distance (insert, delete or replace a character), if that is at
/// most 2 and no other key is as near. Null otherwise.
fn dot_tigerweb_key_near(key_text: []const u8) ?DotTigerwebKey {
    // Longer than any key by more than the distance asked for: not near.
    const key_length_max = 8 + 2;
    comptime for (std.meta.fieldNames(DotTigerwebKey)) |name| {
        assert(name.len + 2 <= key_length_max);
    };
    if (key_text.len > key_length_max) return null;

    var near: ?DotTigerwebKey = null;
    var near_distance: usize = 2 + 1;
    var near_tied = false;
    for (std.enums.values(DotTigerwebKey)) |key| {
        const distance = edit_distance(key_length_max, key_text, @tagName(key));
        if (distance < near_distance) {
            near = key;
            near_distance = distance;
            near_tied = false;
        } else if (distance == near_distance) {
            near_tied = true;
        }
    }
    if (near_tied) return null;
    return near;
}

/// Levenshtein distance of two strings of at most `length_max` bytes,
/// one row at a time.
fn edit_distance(comptime length_max: usize, a: []const u8, b: []const u8) usize {
    assert(a.len <= length_max);
    assert(b.len <= length_max);
    var row: [length_max + 1]usize = undefined;
    for (row[0 .. b.len + 1], 0..) |*cell, index| cell.* = index;
    for (a, 0..) |a_byte, a_index| {
        var diagonal = row[0];
        row[0] = a_index + 1;
        for (b, 0..) |b_byte, b_index| {
            const above = row[b_index + 1];
            const replace = diagonal + @intFromBool(a_byte != b_byte);
            row[b_index + 1] = @min(replace, @min(above, row[b_index]) + 1);
            diagonal = above;
        }
    }
    return row[b.len];
}

/// `body_max` in .tigerweb, as given to the scanner: null when the line
/// is absent (the framework's default). Prints the error and returns
/// null when the value is not a number of bytes in the range.
fn parse_body_max(dot_tigerweb: DotTigerweb) ?struct { value: ?u32 } {
    const text = dot_tigerweb.values.get(.body_max) orelse return .{ .value = null };
    const range_text = std.fmt.comptimePrint(
        "it is a number of bytes from {d} to {d} (the most bytes of a request's " ++
            "body, and of the body a route returns; the default is {d})",
        .{ http.body_max_floor, http.body_max_ceiling, http.body_max },
    );
    const value = std.fmt.parseInt(u32, text, 10) catch {
        stderr.print("error: .tigerweb: body_max = {s} is not a number; " ++ range_text ++ "\n", .{
            text,
        }) catch {};
        return null;
    };
    if (value < http.body_max_floor or value > http.body_max_ceiling) {
        stderr.print("error: .tigerweb: body_max = {d} is out of range; " ++ range_text ++ "\n", .{
            value,
        }) catch {};
        return null;
    }
    return .{ .value = value };
}

// =============================================================
// Package extraction — binary bundles the TS package
// =============================================================

/// Comptime platform name for selecting the correct native addon binary.
/// Matches the NativePlatform enum in build.zig and TB's target_no_glibc_version().
fn native_platform() []const u8 {
    return @tagName(builtin.cpu.arch) ++ "-" ++ switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "macos",
        else => @compileError("unsupported OS for native addon"),
    };
}

/// Embedded package files — extracted to node_modules/tigerweb-node/ on first run.
/// The binary IS the distribution: no npm install, no registry, no version skew.
/// The native addon is selected at comptime based on the build target.
/// Every file under packages/ts/src/ that the sidecar or codegen loads
/// must be listed: `zig build tidy` fails for one that is not.
const package_files = .{
    .{ "node_modules/tigerweb-node/package.json", @embedFile("packages/ts/package.json") },
    .{ "node_modules/tigerweb-node/src/index.ts", @embedFile("packages/ts/src/index.ts") },
    .{ "node_modules/tigerweb-node/src/types.ts", @embedFile("packages/ts/src/types.ts") },
    .{ "node_modules/tigerweb-node/src/serde.ts", @embedFile("packages/ts/src/serde.ts") },
    .{ "node_modules/tigerweb-node/src/rows.ts", @embedFile("packages/ts/src/rows.ts") },
    .{ "node_modules/tigerweb-node/src/routing.ts", @embedFile("packages/ts/src/routing.ts") },
    .{ "node_modules/tigerweb-node/src/worker.ts", @embedFile("packages/ts/src/worker.ts") },
    .{
        "node_modules/tigerweb-node/src/worker_slot.ts",
        @embedFile("packages/ts/src/worker_slot.ts"),
    },
    .{
        "node_modules/tigerweb-node/src/worker_host.ts",
        @embedFile("packages/ts/src/worker_host.ts"),
    },
    .{
        "node_modules/tigerweb-node/src/action.ts",
        @embedFile("packages/ts/src/action.ts"),
    },
    .{
        "node_modules/tigerweb-node/src/route_request.ts",
        @embedFile("packages/ts/src/route_request.ts"),
    },
    .{
        "node_modules/tigerweb-node/src/prefetch_capture.ts",
        @embedFile("packages/ts/src/prefetch_capture.ts"),
    },
    .{
        "node_modules/tigerweb-node/src/synchronous.ts",
        @embedFile("packages/ts/src/synchronous.ts"),
    },
    .{ "node_modules/tigerweb-node/src/answer.ts", @embedFile("packages/ts/src/answer.ts") },
    .{ "node_modules/tigerweb-node/src/failure.ts", @embedFile("packages/ts/src/failure.ts") },
    .{ "node_modules/tigerweb-node/src/items.ts", @embedFile("packages/ts/src/items.ts") },
    .{ "node_modules/tigerweb-node/src/random.ts", @embedFile("packages/ts/src/random.ts") },
    .{ "node_modules/tigerweb-node/src/ambient.ts", @embedFile("packages/ts/src/ambient.ts") },
    .{ "node_modules/tigerweb-node/src/assert.ts", @embedFile("packages/ts/src/assert.ts") },
    .{ "node_modules/tigerweb-node/src/sidecar.ts", @embedFile("packages/ts/src/sidecar.ts") },
    .{ "node_modules/tigerweb-node/src/dispatch.ts", @embedFile("packages/ts/src/dispatch.ts") },
    .{ "node_modules/tigerweb-node/src/replay.ts", @embedFile("packages/ts/src/replay.ts") },
    .{
        "node_modules/tigerweb-node/src/load_failure.ts",
        @embedFile("packages/ts/src/load_failure.ts"),
    },
    .{
        "node_modules/tigerweb-node/src/fingerprint.ts",
        @embedFile("packages/ts/src/fingerprint.ts"),
    },
    .{
        "node_modules/tigerweb-node/src/shm_client.ts",
        @embedFile("packages/ts/src/shm_client.ts"),
    },
    .{
        "node_modules/tigerweb-node/src/shm_layout.ts",
        @embedFile("packages/ts/src/shm_layout.ts"),
    },
    .{ "node_modules/tigerweb-node/src/codegen.ts", @embedFile("packages/ts/src/codegen.ts") },
    .{
        "node_modules/tigerweb-node/src/protocol_generated.ts",
        @embedFile("packages/ts/src/protocol_generated.ts"),
    },
    .{
        "node_modules/tigerweb-node/src/bin/tigerweb-sidecar.ts",
        @embedFile("packages/ts/src/bin/tigerweb-sidecar.ts"),
    },
    .{
        "node_modules/tigerweb-node/src/bin/tigerweb-replay.ts",
        @embedFile("packages/ts/src/bin/tigerweb-replay.ts"),
    },
    .{
        "node_modules/tigerweb-node/src/bin/tigerweb-codegen.ts",
        @embedFile("packages/ts/src/bin/tigerweb-codegen.ts"),
    },
    .{
        "node_modules/tigerweb-node/native/shm.node",
        @embedFile("packages/ts/native/dist/" ++ native_platform() ++ "/shm.node"),
    },
};

/// Extract the embedded package to node_modules/tigerweb-node/ if missing or stale.
/// Called at the start of cmd_build — before codegen needs the package.
fn ensure_package() void {
    const cwd = std.fs.cwd();

    // Check if package already exists and is current version.
    if (cwd.access("node_modules/tigerweb-node/package.json", .{})) |_| {
        // Package exists. Check if it matches the embedded version.
        // For now: always overwrite. The extraction is fast (<1ms for ~100KB)
        // and guarantees the package matches the binary. No stale risk.
    } else |_| {}

    // Create directory structure.
    cwd.makePath("node_modules/tigerweb-node/src/bin") catch {};
    cwd.makePath("node_modules/tigerweb-node/native") catch {};

    // Write all embedded files, each to a file of its own renamed over
    // the old one: a running sidecar (`dev`'s, beside a `replay`) has
    // the native addon mapped, and a file truncated and written in
    // place under a mapping kills it (SIGBUS). A rename leaves the
    // mapped file whole until its last user is gone.
    inline for (package_files) |entry| {
        const path = entry[0];
        const content = entry[1];
        var atomic = cwd.atomicFile(path, .{}) catch |err| {
            stderr.print("error: failed to write {s}: {}\n", .{ path, err }) catch {};
            return;
        };
        defer atomic.deinit();

        atomic.file.writeAll(content) catch |err| {
            stderr.print("error: failed to write {s}: {}\n", .{ path, err }) catch {};
            return;
        };
        atomic.finish() catch |err| {
            stderr.print("error: failed to write {s}: {}\n", .{ path, err }) catch {};
            return;
        };
    }

    // Make bin entry points executable (npm does this on install, we extract manually).
    const bins = [_][]const u8{
        "node_modules/tigerweb-node/src/bin/tigerweb-codegen.ts",
        "node_modules/tigerweb-node/src/bin/tigerweb-sidecar.ts",
    };
    for (bins) |bin_path| {
        const f = cwd.openFile(bin_path, .{}) catch continue;
        defer f.close();

        f.chmod(0o755) catch {};
    }

    // Create bin symlinks (npm creates these on install, we extract manually).
    cwd.makePath("node_modules/.bin") catch {};
    cwd.deleteFile("node_modules/.bin/tigerweb-codegen") catch {};
    cwd.deleteFile("node_modules/.bin/tigerweb-sidecar") catch {};
    cwd.symLink(
        "../tigerweb-node/src/bin/tigerweb-codegen.ts",
        "node_modules/.bin/tigerweb-codegen",
        .{},
    ) catch {};
    cwd.symLink(
        "../tigerweb-node/src/bin/tigerweb-sidecar.ts",
        "node_modules/.bin/tigerweb-sidecar",
        .{},
    ) catch {};
}

// =============================================================
// Process helpers
// =============================================================

/// Run a command, wait for exit. One that fails is said and returned:
/// `dev` runs the build hook with its server and sidecar up.
fn run_cmd(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    var child = std.process.Child.init(argv, allocator);
    child.stderr_behavior = .Inherit;
    child.stdout_behavior = .Inherit;
    try child.spawn();
    const term = try child.wait();
    const code: u32 = switch (term) {
        .Exited => |code| code,
        else => 1,
    };
    if (code != 0) {
        stderr.print("command failed (exit {d})\n", .{code}) catch {};
        return error.CommandFailed;
    }
}

// =============================================================
// Signal handling — clean shutdown on Ctrl-C
//
// Uses std.atomic.Value(bool) from a signal handler. On Linux/x86/ARM,
// atomic store is a single aligned write instruction — async-signal-safe
// by hardware guarantee. The POSIX sig_atomic_t concern applies to C's
// volatile semantics, not to hardware atomic instructions. Zig's
// @atomicStore compiles to an atomic instruction, which is safe.
// =============================================================

var shutdown_requested = std.atomic.Value(bool).init(false);

fn install_signal_handlers() void {
    const act = std.posix.Sigaction{
        .handler = .{ .handler = signal_handler },
        .mask = std.posix.empty_sigset,
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
}

fn signal_handler(_: c_int) callconv(.C) void {
    shutdown_requested.store(true, .release);
}

// =============================================================
// File watcher — inotify (Linux) or stat polling (macOS)
// =============================================================

/// What the watcher asks the kernel to tell it of a directory: every
/// way a file in it comes, goes or changes. A file written in place
/// (`MODIFY`), made or removed (`CREATE`, `DELETE`), and renamed into
/// or out of it (`MOVED_TO`, `MOVED_FROM`): an editor that saves by
/// writing a temporary file and renaming it over the old one, `mv`, and
/// `git checkout` make only the last two.
const watch_mask: u32 = if (builtin.os.tag == .linux)
    std.os.linux.IN.MODIFY | std.os.linux.IN.CREATE | std.os.linux.IN.DELETE |
        std.os.linux.IN.MOVED_TO | std.os.linux.IN.MOVED_FROM
else
    0;

/// The project's own files (`src/annotation_files.zig`): the build
/// compiles them in, so a change to one is a change.
const watch_assets = "assets";
/// The project's tables (`src/annotation_migrations.zig`), as well.
const watch_migrations = annotation_migrations.migrations_dir;
const watch_schema = annotation_migrations.schema_name;

const FileWatcher = struct {
    inotify_fd: if (builtin.os.tag == .linux) i32 else void,
    /// The project's directory itself: watched for `assets`,
    /// `migrations` and `schema.sql` being made, renamed or removed, and
    /// for nothing else (the server writes its database and its logs
    /// there). `schema.sql` has a watch of its own for a save in place.
    project_watch: i32,
    gpa: std.mem.Allocator,
    path: []const u8,
    last_mtime: i128,

    fn init(gpa: std.mem.Allocator, path: []const u8) !FileWatcher {
        if (builtin.os.tag == .linux) {
            const fd = try std.posix.inotify_init1(0); // blocking
            const project_watch = try std.posix.inotify_add_watch(
                fd,
                ".",
                std.os.linux.IN.CREATE | std.os.linux.IN.DELETE |
                    std.os.linux.IN.MOVED_TO | std.os.linux.IN.MOVED_FROM,
            );
            var watcher: FileWatcher = .{
                .inotify_fd = fd,
                .project_watch = project_watch,
                .gpa = gpa,
                .path = path,
                .last_mtime = 0,
            };
            try watcher.watch_trees(true);
            return watcher;
        } else {
            // macOS: no inotify. Use stat polling (walks subdirs naturally).
            return .{
                .inotify_fd = {},
                .project_watch = 0,
                .gpa = gpa,
                .path = path,
                .last_mtime = project_mtime(path) catch 0,
            };
        }
    }

    /// Watch every directory of the source tree and of `assets/` as
    /// they are now. Asked again whenever a directory comes or goes: a
    /// watch of a directory already watched is the same watch.
    fn watch_trees(self: *FileWatcher, first: bool) !void {
        if (builtin.os.tag != .linux) return;
        add_watches_recursive(self.inotify_fd, self.gpa, self.path) catch |err| {
            // The source directory is there when `dev` starts.
            if (first) return err;
        };
        for ([_][]const u8{ watch_assets, watch_migrations }) |tree| {
            add_watches_recursive(self.inotify_fd, self.gpa, tree) catch |err| switch (err) {
                error.FileNotFound => {},
                else => if (first) return err,
            };
        }
        const modified = std.os.linux.IN.MODIFY;
        _ = std.posix.inotify_add_watch(self.inotify_fd, watch_schema, modified) catch |err| {
            switch (err) {
                error.FileNotFound => {},
                else => if (first) return err,
            }
        };
    }

    /// Wait for a file change. Returns true if a change was detected,
    /// false if the timeout expired without a change.
    fn wait(self: *FileWatcher, timeout_ms: i32) bool {
        if (builtin.os.tag == .linux) {
            // Poll the inotify fd with a timeout.
            var fds = [_]std.posix.pollfd{.{
                .fd = self.inotify_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const n = std.posix.poll(&fds, timeout_ms) catch return false;
            if (n == 0) return false; // timeout
            var changed = self.drain_and_update_watches();
            // Brief pause to coalesce rapid saves (editor write + rename),
            // then drain what arrived during it: one save is one change,
            // not two rebuilds.
            std.time.sleep(200 * std.time.ns_per_ms);
            if (std.posix.poll(&fds, 0) catch 0 > 0) {
                if (self.drain_and_update_watches()) changed = true;
            }
            return changed;
        } else {
            // macOS: poll every second, up to timeout.
            const iterations: u32 = if (timeout_ms < 0) std.math.maxInt(u32) else blk: {
                const t: u32 = @intCast(timeout_ms);
                break :blk @intCast(@divTrunc(t, 1000) + 1);
            };
            for (0..iterations) |_| {
                std.time.sleep(1 * std.time.ns_per_s);
                const new_mtime = project_mtime(self.path) catch continue;
                if (new_mtime != self.last_mtime) {
                    self.last_mtime = new_mtime;
                    return true;
                }
            }
            return false;
        }
    }

    /// Drain inotify events: whether any is a change to what is
    /// watched. An event of a directory (made, removed, renamed, in
    /// either tree or `assets` itself) has the trees watched again.
    fn drain_and_update_watches(self: *FileWatcher) bool {
        if (builtin.os.tag != .linux) return false;
        var changed = false;
        var directories = false;
        var buf: [4096]u8 align(@alignOf(std.os.linux.inotify_event)) = undefined;
        while (true) {
            const len = std.posix.read(self.inotify_fd, &buf) catch break;
            if (len == 0) break;

            var offset: usize = 0;
            while (offset < len) {
                const event: *const std.os.linux.inotify_event = @alignCast(@ptrCast(&buf[offset]));
                offset += @sizeOf(std.os.linux.inotify_event) + event.len;
                if (event.wd == self.project_watch) {
                    // Of the project's directory, only what the build
                    // reads there.
                    const name = event.getName() orelse continue;
                    const watched = std.mem.eql(u8, name, watch_assets) or
                        std.mem.eql(u8, name, watch_migrations) or
                        std.mem.eql(u8, name, watch_schema);
                    if (!watched) continue;
                    directories = true;
                    changed = true;
                    continue;
                }
                changed = true;
                if (event.mask & std.os.linux.IN.ISDIR != 0) directories = true;
            }

            // Non-blocking: check if more events available.
            var poll_fds = [_]std.posix.pollfd{.{
                .fd = self.inotify_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = std.posix.poll(&poll_fds, 0) catch break;
            if (ready == 0) break;
        }
        if (directories) self.watch_trees(false) catch {};
        return changed;
    }
};

/// Recursively add inotify watches on a directory and all subdirectories.
fn add_watches_recursive(fd: i32, gpa: std.mem.Allocator, root: []const u8) !void {
    // Watch the root directory itself.
    const root_z = try gpa.dupeZ(u8, root);
    defer gpa.free(root_z);

    _ = try std.posix.inotify_add_watch(fd, root_z, watch_mask);

    // Walk subdirectories.
    var dir = std.fs.cwd().openDir(root, .{ .iterate = true }) catch return;
    defer dir.close();

    var walker = dir.walk(gpa) catch return;
    defer walker.deinit();

    while (walker.next() catch null) |entry| {
        if (entry.kind != .directory) continue;
        const sub_path = std.fmt.allocPrintZ(gpa, "{s}/{s}", .{ root, entry.path }) catch continue;
        defer gpa.free(sub_path);

        _ = std.posix.inotify_add_watch(fd, sub_path, watch_mask) catch continue;
    }
}

/// Get the most recent mtime of any source file in a directory (recursive).
fn get_dir_mtime(path: []const u8) !i128 {
    var dir = try std.fs.cwd().openDir(path, .{ .iterate = true });
    defer dir.close();

    var walker = try dir.walk(std.heap.page_allocator);
    defer walker.deinit();

    var max_mtime: i128 = 0;
    while (try walker.next()) |entry| {
        if (entry.kind != .file) continue;
        const stat = dir.statFile(entry.path) catch continue;
        const mtime = stat.mtime;
        if (mtime > max_mtime) max_mtime = mtime;
    }
    return max_mtime;
}

/// The latest change of the source tree and of the project's tables.
fn project_mtime(path: []const u8) !i128 {
    const migrations_mtime = get_dir_mtime(watch_migrations) catch 0;
    return @max(try get_dir_mtime(path), migrations_mtime, get_file_mtime(watch_schema));
}

/// Get mtime of a single file (0 if not found).
fn get_file_mtime(path: []const u8) i128 {
    const file = std.fs.cwd().openFile(path, .{}) catch return 0;
    defer file.close();

    const stat = file.stat() catch return 0;
    return stat.mtime;
}
