//! The `kissly` CLI: the one program that is handed out. A single
//! Zig binary for project scaffolding, build, and dev.
//!
//! All tooling centralized in Zig per TB's principle: "Bash is not
//! cross platform, suffers from high accidental complexity, and is a
//! second language."
//!
//! Subcommands:
//!   new --ts <name>    Scaffold a project, in TypeScript or another of
//!                      `NewArgs.languages` (src/cli_arguments.zig)
//!   build              Scan annotations, generate dispatch, compile the server
//!   dev                Build + server + sidecar + watch + reload
//!   check [<test> ...] Build, then try the handlers in the simulated server
//!   start, trace, reset, benchmark
//!                      The project's server's own commands, passed on
//!                      to the server `build` left in the project
//!
//! The CLI holds no server. Every project gets its own, compiled from
//! the framework source this binary carries plus the file the scanner
//! writes for the project (docs/internal/decision-project-compile.md). `build`
//! leaves it at `framework/bin/server`; `dev` builds a second one with
//! every check on and runs it as a child process.
//!
//! This file lives at the repository root because it embeds files from
//! packages/, templates/ and docs/guide/, and a file can only embed what
//! is at or below the directory of its module's root.

const std = @import("std");
const stdx = @import("stdx");
const builtin = @import("builtin");
const start_error = @import("src/dte/start_error.zig");
const write_places = @import("src/dte/write_places.zig");
const command_error = @import("src/command_error.zig");
const assert = std.debug.assert;

const scanner = @import("src/annotation_scanner.zig");
const annotation_migrations = @import("src/annotation_migrations.zig");
const client_closure = @import("src/client_closure.zig");
const first_start = @import("src/dte/first_start.zig");
const http = @import("src/dte/http.zig");
const failure_record = @import("src/dte/failure_record.zig");
const protocol = @import("src/dte/protocol.zig");
const admin = @import("src/dte/admin.zig");
const server_dev_files = @import("src/dte/server_dev_files.zig");
const secrets = @import("src/dte/secrets.zig");
const start_address = @import("src/start_address.zig");
const terminal = @import("src/terminal.zig");
const toolchain = @import("src/toolchain.zig");
const data_folder = @import("src/data_folder.zig");
const pack_start = @import("src/pack_start.zig");
const working = @import("src/working.zig");
const dev_machine = @import("src/dev_machine.zig");
const build_lock = @import("src/build_lock.zig");
const compile_record = @import("src/compile_record.zig");
const compile_record_feed = @import("src/compile_record_feed.zig");
const compile_way = @import("src/compile_way.zig");
const check_folders = @import("src/check_folders.zig");
const check_none = @import("src/check_none.zig");
const check_units = @import("src/check_units.zig");
const repl = @import("src/repl_command.zig");
const check_pages_install = @import("src/check_pages_install.zig");
const build_memory = @import("src/build_memory.zig");
const BuildLock = build_lock.BuildLock;
const product = @import("src/product.zig");
const project_guide = @import("src/project_guide.zig");
const project_root = @import("src/project_root.zig");
const project_settings = @import("src/project_settings.zig");
const project_tools = @import("src/project_tools.zig");
const benchmark = @import("src/benchmark_command.zig");
const benchmark_round = @import("src/benchmark_round.zig");

/// The source a project's server is built from, packed by
/// `src/source_archive.zig` when this binary was built, and the id
/// that names the directory it is unpacked into.
const framework_source = @embedFile("framework_source");
const framework_source_id = @embedFile("framework_source_id");

/// The commit this binary was built from, passed on to every server it
/// builds: a server says at startup which source it is.
const git_commit: [40]u8 = @import("build_options").git_commit.?;

/// What the scanner writes for a project and the compiler reads.
const project_file_path = "framework/project.generated.zig";
/// Where the build puts the files of `assets/` as they are served.
const assets_path = "framework/assets";
/// Where a build's files are, those above among them: what `dev`, `check`
/// and the server that ships are made of. A `benchmark`'s are in a folder
/// of its own (`build_lock.benchmark_take`).
const build_dir = "framework";

/// What the scanner writes for a project and the SDK's codegen reads:
/// every annotation, by phase. `dev` reads it for whether the project
/// has a worker (`manifest_has_worker`).
const manifest_path = "framework/manifest.json";

/// The project's actions, and what they import: always here.
const actions_dir = "src";

/// The project's plugins, each a folder in it: there when it has one.
const plugins_dir = "plugins";

/// The number each action has in the write-ahead log. The one file the
/// build writes that is the project's to commit, so it is not in
/// `framework/`, which is generated and ignored whole.
const registry_path = "operations.json";
/// Where it was until 2026-12-27.
const registry_path_old = "framework/operations.json";

/// Where the framework's TypeScript package is written, out of this
/// program: `package.json` names it (`"kissly":
/// "file:framework/node"`), so npm links it into node_modules and does
/// not take it away.
const package_dir = "framework/node";

/// The version of this program, which a project's `.framework` names. The
/// package it carries is of the same version.
pub const version = "0.1.0";

/// The most read of a file the scan just wrote: the manifest, and the
/// project file. What they hold is copied from the project's source, of
/// which the scan reads at most 64 MiB (`client_closure.bytes_max`), a
/// name or a query as often as four times. A project at every limit of
/// its size writes 10 MiB of each. (It was 16 MiB for either, which
/// 1,000 actions of long queries pass.)
const generated_size_max = 4 * client_closure.bytes_max;

/// The client file the scanner writes (`table_path_default` in
/// `src/annotation_client.zig`), and the most of it read: a handler file
/// is at most 1 MiB, and this is every page's code of a project.
const client_file_path = "framework/project.generated.js";
const client_file_size_max = 64 * 1024 * 1024;

/// The commands and their flags (`src/cli_arguments.zig`, which the
/// reference page of the command line is written from).
const arguments = @import("src/cli_arguments.zig");
const arguments_gone = @import("src/arguments_gone.zig");
const server_arguments = @import("src/server_arguments.zig");
const CLIArgs = arguments.CLIArgs;
const NewArgs = arguments.NewArgs;
const BuildArgs = arguments.BuildArgs;
const DevArgs = arguments.DevArgs;

const stderr = std.io.getStdErr().writer();

/// Print to stdout in one write, up to 4,096 bytes: under `dev` the
/// server and the handlers write to the same terminal, and a line written
/// piece by piece came out with theirs inside it (`http://localhost:`,
/// a sidecar's line, and then the port).
fn stdout_say(comptime format: []const u8, args: anytype) !void {
    var buffered = std.io.bufferedWriter(std.io.getStdOut().writer());
    try buffered.writer().print(format, args);
    try buffered.flush();
}

pub const panic = stdx.panic_bounded.panic;

pub fn main() !u8 {
    stdx.panic_bounded.faults_install();
    descriptors_open();
    // At a terminal what is below runs in a process of its own.
    terminal.show(std.os.argv);

    var gpa_allocator = std.heap.GeneralPurposeAllocator(.{}){};
    defer switch (gpa_allocator.deinit()) {
        .ok => {},
        .leak => @panic("memory leak"),
    };

    const gpa = gpa_allocator.allocator();

    var args = try std.process.argsWithAllocator(gpa);
    defer args.deinit();

    // This program, started by itself after a build: no command.
    if (compile_record_feed.feed_asked(gpa, std.os.argv[1..])) return 0;
    // Before a command is looked for: one that is gone is told what is
    // typed now.
    if (arguments_gone.find(std.os.argv[1..])) |refusal| {
        try refusal.write(stderr);
        return 1;
    }
    try command_check(gpa);
    project_enter();
    try server_forward(gpa);
    if (try check_arguments(gpa)) |check| {
        defer gpa.free(check.tests);

        return main_result(cmd_check(gpa, check.tests, check.keep));
    }
    if (repl_arguments()) |start| return main_result(cmd_repl(gpa, start));
    if (benchmark_arguments()) |words| return cmd_benchmark(gpa, words);

    const cli = stdx.flags(&args, CLIArgs);

    // What a command refused it has said. The process ends here, by
    // `main` returning, after every `defer` below it has run: `dev`'s
    // stop its server and sidecar.
    const result = switch (cli) {
        .new => |new_args| cmd_new(new_args),
        .build => |build_args| cmd_build(gpa, build_args),
        .dev => |dev_args| cmd_dev(gpa, dev_args),
        // `check_arguments` read it, or `flags` printed its help.
        .check => unreachable,
        // As `check`: `repl_arguments`.
        .repl => unreachable,
        // As `check`: `benchmark_arguments`.
        .benchmark => unreachable,
    };
    return main_result(result);
}

fn main_result(result: anyerror!void) !u8 {
    result catch |err| switch (err) {
        error.BuildRefused,
        error.ProjectRefused,
        error.CommandFailed,
        error.ServerBuildFailed,
        => return 1,
        // As the program that plays the tests ends then (`check_main.zig`).
        error.NothingChecked => return 2,
        // As the program that plays `repl` ends then (`src/repl.zig`).
        error.ReplRefused => return 2,
        else => return err,
    };
    return 0;
}

/// Whoever started the command had closed standard input (`<&-`).
var standard_input_closed: bool = false;

/// Have standard input, output and error open: one that whoever started
/// the command closed (`kissly check >&-`) is opened on `/dev/null`.
/// Otherwise the next file this program opens takes its number, and what
/// is printed is written into that file: the project's lock, a test's
/// folder. From `/dev/null` nothing is read, and `repl`, which reads its
/// steps there, refuses a standard input that was closed.
fn descriptors_open() void {
    assert(!standard_input_closed);
    // Bounded: three descriptors. Each is opened at the lowest number
    // that is free, which is its own when those below it are open.
    for ([_]std.posix.fd_t{ 0, 1, 2 }) |descriptor| {
        const result = std.posix.system.fcntl(descriptor, std.posix.F.GETFD, @as(usize, 0));
        switch (std.posix.errno(result)) {
            .SUCCESS => continue,
            .BADF => {},
            else => unreachable,
        }
        if (descriptor == 0) standard_input_closed = true;
        const opened = std.posix.open("/dev/null", .{ .ACCMODE = .RDWR }, 0) catch return;
        assert(opened == descriptor);
    }
}

/// Every command but `new` is a project's: it works from the project's
/// folder, wherever in it the command was typed. Outside a project, what
/// needs one says so (`settings_read`, `server_forward`).
fn project_enter() void {
    const argv = std.os.argv;
    assert(argv.len >= 2); // `command_check`.
    if (std.mem.eql(u8, std.mem.span(argv[1]), "new")) return;
    _ = project_root.enter();
}

/// Whether the project's actions are Zig: a `.zig` file is in src/. With
/// TypeScript beside it the scan refuses the project
/// (`annotation_placement.zig`). A folder that cannot be read is the
/// scan's to say. Of a project that has no action of its own yet, its
/// plugins' language is the one it has.
fn actions_zig(gpa: std.mem.Allocator) bool {
    if (actions_of(gpa, actions_dir, ".zig")) return true;
    if (actions_of(gpa, actions_dir, ".ts") or actions_rust(gpa)) return false;
    return actions_of(gpa, plugins_dir, ".zig");
}

/// Whether the project has actions in Rust: a `.rs` file is in src/.
fn actions_rust(gpa: std.mem.Allocator) bool {
    return actions_of(gpa, actions_dir, ".rs");
}

/// Whether the project's actions are compiled into a program of their own,
/// which the server starts beside itself: those of Zig and of Rust. The
/// table of languages is these questions, one for each; a command asks
/// the one it means.
fn actions_program(gpa: std.mem.Allocator) bool {
    return actions_zig(gpa) or actions_rust(gpa);
}

/// A folder of plugins in a Rust project: one that holds an action was
/// refused by the scan, and one that holds none is not read. Said once:
/// `dev` builds at each save.
fn plugins_unread_say() void {
    const said = struct {
        var once: bool = false;
    };
    if (said.once or !directory_exists(plugins_dir)) return;
    said.once = true;
    stdout_say("note: {s}/ is not read: only an application in Zig can have plugins so far. " ++
        "What it is to do goes in {s}/\n", .{ plugins_dir, actions_dir }) catch {};
}

fn actions_of(gpa: std.mem.Allocator, folder: []const u8, ending: []const u8) bool {
    var dir = std.fs.cwd().openDir(folder, .{ .iterate = true }) catch return false;
    defer dir.close();

    var walker = dir.walk(gpa) catch return false;
    defer walker.deinit();

    while (walker.next() catch return false) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.basename, ending)) return true;
    }
    return false;
}

/// What is asked before a command is read: `help`, a command that does
/// not exist, and one of the server's asked how it is used, which this
/// program knows with no server built.
fn command_check(gpa: std.mem.Allocator) !void {
    const argv = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, argv);

    const stdout = std.io.getStdOut();
    const commands_own = comptime std.meta.fieldNames(CLIArgs);
    if (argv.len < 2) {
        try stderr.writeAll(CLIArgs.help);
        try place_write();
        std.process.exit(1);
    }
    const name = argv[1];
    if (std.mem.eql(u8, name, "help")) {
        try stdout.writeAll(CLIArgs.help);
        std.process.exit(0);
    }
    if (std.mem.eql(u8, name, "--version")) {
        try stdout.writer().print("kissly {s} ({s})\n", .{ version, git_commit[0..12] });
        // As TigerBeetle's `version --verbose`: `release.zig` reads the text
        // in the program itself too, which may be another machine's.
        const verbose = argv.len > 2 and std.mem.eql(u8, argv[2], "--verbose");
        if (verbose) try stdout.writeAll("build.mode=" ++ @tagName(builtin.mode) ++ "\n");
        std.process.exit(0);
    }
    if (std.mem.startsWith(u8, name, "-")) return;
    for (commands_own) |command| if (std.mem.eql(u8, name, command)) return;
    inline for (@typeInfo(server_arguments.Command).@"union".fields) |command| {
        if (std.mem.eql(u8, name, command.name)) {
            for (argv[2..]) |argument| {
                const asked = std.mem.eql(u8, argument, "--help") or
                    std.mem.eql(u8, argument, "-h");
                if (!asked) continue;
                try stdout.writeAll(command.type.help);
                std.process.exit(0);
            }
            return;
        }
    }
    // As `stdx.flags` says it, of both programs' commands.
    const commands = commands_own ++ server_commands;
    if (stdx.near(commands, name)) |near| {
        try command_error.write(stderr, .command_unknown, "`{s}` is not a command\n" ++
            "  = help: write `kissly {s}`\n", .{ name, near });
        std.process.exit(1);
    }
    try command_error.write(stderr, .command_unknown, "`{s}` is not a command\n" ++
        "  = help: the commands are " ++ comptime commands_text() ++ "; `kissly --help` says " ++
        "what each does\n", .{name});
    std.process.exit(1);
}

fn commands_text() []const u8 {
    var text: []const u8 = "";
    for (std.meta.fieldNames(CLIArgs) ++ server_commands, 0..) |command, index| {
        text = text ++ (if (index == 0) "" else ", ") ++ command;
    }
    return text;
}

/// Under the help, when nothing was typed: where the person is, and in no
/// project the one line there is to begin with.
fn place_write() !void {
    if (!project_root.enter()) {
        return stderr.writeAll("\nYou are not in a project. Begin: kissly new --ts my-app\n");
    }
    var folder_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const folder = std.posix.getcwd(&folder_buffer) catch ".";
    try stderr.print("\nThis project: {s}, kissly {s}\n", .{ folder, version });
}

// =============================================================
// The commands of the project's server
// =============================================================

const server_commands = arguments.server_commands;
const server_commands_either = arguments.server_commands_either;

/// How `replay` runs a TypeScript project's handlers, from the
/// project's directory (`packages/ts/src/bin/framework-replay.ts`): by
/// `node` itself, not `npx`, so that NODE_OPTIONS (`--inspect-brk`)
/// reaches the one process that runs them. The server's `replay` takes
/// any command (`--handlers`); this is the SDK this program installs.
/// `exec`, so that it is the process `replay` started, and ends with it.
const replay_handlers_typescript =
    "exec node --enable-source-maps " ++ package_dir ++ "/js/bin/framework-replay.js";

/// The same under `check`, and for `replay` of a record it left: a promise
/// a handler left that fails is a failure of its action, and so of the
/// test (`left_fails_variable`, packages/ts/src/replay.ts). A live server
/// has answered by then, and only says it.
const check_handlers_typescript =
    "export FRAMEWORK_LEFT_PROMISE_FAILS=1; " ++ replay_handlers_typescript;

/// The same of a project of Zig: the program of its actions, the one
/// `build_lock.copy_actions` copied, which is in the variable's folder.
/// It ends with the CALL's answer whatever an action left: an action in
/// Zig leaves no promise behind.
const replay_handlers_zig =
    "exec \"$" ++ build_lock.copy_variable ++ "/" ++ build_lock.actions_name ++ "\" replay";

/// The copy `check` and `repl` run, as the processes that load it are told.
const check_copy_export = "export " ++ build_lock.copy_variable ++ "=" ++
    build_lock.check_copy_path ++ "; ";

/// How `check` runs a TypeScript project's workers on their own code
/// (`packages/ts/src/bin/framework-worker-run.ts`), from the project's
/// directory, in a process `check` holds (`src/check_worker_code.zig`).
const check_workers_typescript =
    "exec node --enable-source-maps " ++ package_dir ++ "/js/bin/framework-worker-run.js";

/// The same of a project of Zig: the program of its actions, as `replay`
/// runs it (`packages/zig/src/worker_run.zig`).
const check_workers_zig =
    "exec \"$" ++ build_lock.copy_variable ++ "/" ++ build_lock.actions_name ++ "\" worker-run";

comptime {
    @setEvalBranchQuota(100_000);
    // The node the SDK says it needs is the one that is asked for.
    const package = @embedFile("packages/ts/package.json");
    const engines = std.fmt.comptimePrint("\"node\": \">={d}\"", .{project_tools.node_major_min});
    assert(std.mem.indexOf(u8, package, engines) != null);
    // One version: this program's, its package's, and the one `new` has
    // a project expect.
    assert(std.mem.indexOf(u8, package, "\"version\": \"" ++ version ++ "\"") != null);
    for (.{
        @embedFile("templates/ts/dot-framework"),
        @embedFile("templates/zig/dot-framework"),
        @embedFile("templates/rust/dot-framework"),
    }) |settings| {
        assert(std.mem.indexOf(u8, settings, "\nversion = " ++ version ++ "\n") != null);
    }
}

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
/// `kissly start ...` is one command line in a project directory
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
    const replay = std.mem.eql(u8, argv[1], "replay");
    const release_exists = path_exists(server_release_path);
    const dev_exists = path_exists(server_dev_path);
    const replay_built = if (replay) replay_build(gpa, argv) else null;
    const server_path = if (replay_built) |built|
        built.program
    else if (check_record(argv))
        check_program_path
    else
        server_for(either, release_exists, dev_exists) orelse {
            if (!path_exists(project_root.settings_name)) {
                no_project_write();
            } else if (either) {
                command_error.write(stderr, .server_missing, "the project has no server yet\n" ++
                    "  --> {s}\n" ++
                    "  = why: `{s}` is a command of the project's own server, which the build " ++
                    "makes\n" ++
                    "  = help: `kissly build` makes it, and `kissly dev` makes one and " ++
                    "runs it\n", .{ server_release_path, argv[1] }) catch {};
            } else {
                command_error.write(stderr, .server_missing, "the project has no server yet\n" ++
                    "  --> {s}\n" ++
                    "  = why: `{s}` is a command of the project's own server, which the build " ++
                    "makes\n" ++
                    "  = help: `kissly build` makes it\n", .{
                    server_release_path, argv[1],
                }) catch {};
            }
            std.process.exit(1);
        };

    start_stale_refuse(gpa, argv);

    // `replay` runs the project's handlers: the SDK this program
    // installs, unless the command was given.
    const handlers_given = for (argv[2..]) |argument| {
        if (std.mem.startsWith(u8, argument, "--handlers")) break true;
    } else false;
    const handlers_add = replay and !handlers_given;
    var handlers_buffer: [512]u8 = undefined;
    const handlers = if (handlers_add)
        try replay_handlers(&replay_built.?, check_record(argv), &handlers_buffer)
    else
        "";

    const server_argv = try gpa.alloc([]const u8, argv.len + @intFromBool(handlers_add));
    defer gpa.free(server_argv);

    // The name that was typed, which the server says in the commands it
    // gives (`start_command.zig`).
    server_argv[0] = argv[0];
    server_argv[1] = argv[1];
    // A flag before the positional arguments, where the server reads it.
    if (handlers_add) server_argv[2] = handlers;
    const rest_at = 2 + @as(usize, @intFromBool(handlers_add));
    for (argv[2..], server_argv[rest_at..]) |argument, *target| target.* = argument;

    const err = server_exec(gpa, server_path, server_argv);
    command_error.write(stderr, .program_failed, "the project's server could not be run\n" ++
        "  --> {s}\n" ++
        "  = cause: {s}\n" ++
        "  = help: `kissly build` makes it again\n", .{ server_path, @errorName(err) }) catch {};
    std.process.exit(1);
}

/// Become `program`, under the name `argv[0]`. Returns only when that
/// failed, and why.
fn server_exec(gpa: std.mem.Allocator, program: []const u8, argv: []const []const u8) anyerror {
    assert(argv.len >= 2);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const argv_z = arena.allocSentinel(?[*:0]const u8, argv.len, null) catch |err| return err;
    for (argv, argv_z) |argument, *target| {
        target.* = arena.dupeZ(u8, argument) catch |err| return err;
    }
    const program_z = arena.dupeZ(u8, program) catch |err| return err;
    return std.posix.execveZ(program_z, argv_z, std.c.environ);
}

/// Build the project's source as it is now, for `replay`, and take a copy
/// of the build to play: somebody edits a fix and gives the failure to it
/// again, and handlers of an older build would answer that nothing
/// changed; and `dev` may build another while this one plays, which
/// starts a process for each CALL of `--all` (`build_lock.zig`). One
/// build, and one copy, for the whole run. Exits 2, replay's "refused",
/// when the build refuses.
fn replay_build(gpa: std.mem.Allocator, argv: []const [:0]const u8) ReplayBuild {
    return replay_build_try(gpa, check_record(argv)) catch |err| {
        switch (err) {
            // Said by who refused it.
            error.BuildRefused,
            error.ProjectRefused,
            error.CommandFailed,
            error.ServerBuildFailed,
            => {},
            else => command_error.write(stderr, .build_failed, "the project could not be built\n" ++
                "  = cause: {s}\n" ++
                "  = help: `kissly build` builds it alone, and says more\n", .{
                @errorName(err),
            }) catch {},
        }
        std.process.exit(2);
    };
}

const ReplayBuild = struct {
    /// The program that reads the record: it must know the actions the
    /// handlers have.
    program: []const u8,
    /// The copy's folder.
    copy: []const u8,
    /// The project's actions are Zig.
    zig: bool,
};

fn replay_build_try(gpa: std.mem.Allocator, of_check: bool) !ReplayBuild {
    var built: std.Thread.ResetEvent = .{};
    const note = try std.Thread.spawn(.{}, replay_build_note, .{&built});
    defer {
        built.set();
        note.join();
    }

    // `NODE_OPTIONS=--inspect-brk` is for the process that runs the
    // handlers: the build's own would wait for the debugger first.
    const node_options = std.posix.getenv(node_options_variable);
    const node_options_given = if (node_options) |given| try gpa.dupeZ(u8, given) else null;
    defer if (node_options_given) |given| gpa.free(given);

    if (unsetenv(node_options_variable) != 0) return error.EnvironmentNotChanged;
    defer if (node_options_given) |given| {
        // It copies the value. It fails when memory is out.
        if (setenv(node_options_variable, given, 1) != 0) @panic("setenv: out of memory");
    };

    // A folder no other `replay` has. Taken before the build's lock, as a
    // `check` does: a wait for the last of them holds up no `dev`.
    try project_there();
    const replay = try command_folder_take(null);
    // Held until this process becomes the program (`exec` closes it), so
    // that no other build puts another in its place first.
    const lock = try project_generate_quiet(gpa, null, client_development(gpa), null);
    errdefer lock.release();

    const zig = actions_program(gpa);
    const program = try replay_program(gpa, of_check, zig);
    if (zig) {
        // Beside the program, as every build puts it.
        try build_lock.copy_actions(std.fs.path.dirname(program).?, replay.path);
    } else {
        if (!try build_lock.copy(gpa, replay.path)) unreachable; // Just built.
    }
    try replay.lock.keep();
    return .{ .program = program, .copy = replay.path, .zig = zig };
}

fn replay_program(gpa: std.mem.Allocator, of_check: bool, zig: bool) ![]const u8 {
    if (of_check) {
        try server_compile(gpa, .check, .Debug, .baseline);
        return check_program_path;
    }
    // The server that ships is only used: when it is another build's,
    // `dev`'s is compiled, in seconds, and `start` keeps the one it had.
    // Of Zig the digest does not say it: what an action does is compiled
    // into the program beside the server, and is in no scan.
    if (!zig and server_current(gpa)) return server_release_path;
    try server_compile(gpa, .server, .Debug, .baseline);
    return server_dev_path;
}

/// The flag that gives `replay` its handlers' command, run from the copy.
fn replay_handlers(built: *const ReplayBuild, record_checks: bool, buffer: []u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "--handlers=export {s}={s}; {s}", .{
        build_lock.copy_variable,
        built.copy,
        if (built.zig)
            replay_handlers_zig
        else if (record_checks)
            check_handlers_typescript
        else
            replay_handlers_typescript,
    });
}

const node_options_variable = "NODE_OPTIONS";
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Say what takes long, when it does.
fn replay_build_note(built: *std.Thread.ResetEvent) void {
    built.timedWait(replay_build_silent_ns) catch |err| switch (err) {
        error.Timeout => stderr.writeAll("note: building the project first, to replay your " ++
            "source as it is now\n") catch {},
    };
}

/// How long the build before a replay takes before it is said: most take
/// less, and a line each time would tell nobody anything.
const replay_build_silent_ns = std.time.ns_per_s;

/// End here when `start` would run a server whose handlers it refuses:
/// said now, and not by every page.
fn start_stale_refuse(gpa: std.mem.Allocator, argv: []const [:0]const u8) void {
    if (!std.mem.eql(u8, argv[1], "start")) return;
    if (!server_stale(gpa)) return;

    command_error.write(stderr, .server_stale, "{s} is not the build of the files beside " ++
        "it\n" ++
        "  = why: `kissly dev` ran here since, or a handler was changed and checked, or " ++
        "replayed: the server would refuse the handlers, and every page would fail\n" ++
        "  = help: run `kissly build` again\n", .{server_release_path}) catch {};
    std.process.exit(1);
}

/// Whether the server that ships was built from another scan than the
/// one whose tables are in `framework/` now. `build` leaves its scan's
/// digest beside the server; a server without it (built by an older
/// program, or copied alone) is not said to be stale, as nothing is
/// known: at READY the server refuses other tables itself.
fn server_stale(gpa: std.mem.Allocator) bool {
    const built = server_digest(gpa) orelse return false;
    const now = manifest_digest() orelse return false;
    return !std.mem.eql(u8, &built, &now);
}

/// Whether the server that ships is there and is known to be of the
/// tables in `framework/`. Not the opposite of `server_stale`: of a server
/// without a digest neither is known.
fn server_current(gpa: std.mem.Allocator) bool {
    if (!path_exists(server_release_path)) return false;
    const built = server_digest(gpa) orelse return false;
    const now = manifest_digest() orelse return false;
    return std.mem.eql(u8, &built, &now);
}

fn server_digest(gpa: std.mem.Allocator) ?[build_digest_len]u8 {
    const cwd = std.fs.cwd();
    const built = cwd.readFileAlloc(gpa, server_digest_path, build_digest_len) catch return null;
    defer gpa.free(built);

    if (built.len != build_digest_len) return null;
    return built[0..build_digest_len].*;
}

/// The build digest in the manifest the last scan wrote, or null when no
/// manifest is there that begins as the scanner writes one.
fn manifest_digest() ?[build_digest_len]u8 {
    const before = "{\n  \"build_digest\": \"";
    var buffer: [before.len + build_digest_len]u8 = undefined;
    const text = std.fs.cwd().readFile(manifest_path, &buffer) catch return null;
    if (text.len != buffer.len) return null;
    if (!std.mem.startsWith(u8, text, before)) return null;
    return buffer[before.len..].*;
}

/// Which of the project's servers a command is passed to: the one that
/// ships, `build`'s, when it exists; else, for a command
/// that is the same from both, the one `dev` runs; else none.
fn server_for(either: bool, release_exists: bool, dev_exists: bool) ?[]const u8 {
    if (release_exists) return server_release_path;
    if (either and dev_exists) return server_dev_path;
    return null;
}

/// Whether a command reads the record of a written test's run: the
/// program that wrote it reads it, as a project that was only checked
/// has no server (`check_main.zig`).
fn check_record(argv: []const [:0]const u8) bool {
    assert(argv.len >= 2);
    if (!std.mem.eql(u8, argv[1], "replay") and !std.mem.eql(u8, argv[1], "failures")) return false;
    for (argv[2..]) |argument| {
        if (std.mem.startsWith(u8, argument, "--data=" ++ check_runs_path ++ "/")) break;
    } else return false;
    return path_exists(check_program_path);
}

fn path_exists(path: []const u8) bool {
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

// =============================================================
// kissly new
// =============================================================

/// The new project's folder, in one that is there or is made.
fn project_folder_make(name: []const u8) !void {
    if (std.fs.path.dirname(name)) |parent| std.fs.cwd().makePath(parent) catch |err| {
        command_error.write(stderr, .folder_unmade, "the folder {s} could not be made\n" ++
            "  = saved: nothing was made\n" ++
            "  = cause: {s}\n" ++
            "  = help: give a name in a folder that you may write in\n", .{
            parent, folder_error(err),
        }) catch {};
        return error.CommandFailed;
    };
    std.fs.cwd().makeDir(name) catch |err| switch (err) {
        error.PathAlreadyExists => {
            command_error.write(stderr, .project_exists, "{s} is there already\n" ++
                "  = saved: nothing was changed\n" ++
                "  = why: a new project is made in a new folder, never over what is in one\n" ++
                "  = help: take another name, or delete the folder first\n", .{name}) catch {};
            std.process.exit(1);
        },
        else => {
            command_error.write(stderr, .folder_unmade, "the folder {s} could not be made\n" ++
                "  = saved: nothing was made\n" ++
                "  = cause: {s}\n" ++
                "  = help: give a name in a folder that you may write in\n", .{
                name, folder_error(err),
            }) catch {};
            return error.CommandFailed;
        },
    };
}

/// The files of a new project, by its language. No framework code: an
/// action of TypeScript has it from the "kissly" package, and one of Zig
/// from this program.
const templates_ts = .{
    // For the agent that builds the project. From here on it is the
    // project's, as `src/` is: no build reads, writes or adds it.
    .{ "AGENTS.md", @embedFile("templates/ts/AGENTS.md") },
    .{ "schema.sql", @embedFile("templates/ts/schema.sql") },
    // The first migration is the first schema: the same bytes.
    .{ "migrations/0001_initial.sql", @embedFile("templates/ts/schema.sql") },
    .{ ".framework", @embedFile("templates/ts/dot-framework") },
    .{ ".gitignore", @embedFile("templates/ts/dot-gitignore") },
    .{ "Dockerfile", @embedFile("templates/ts/Dockerfile") },
    .{ ".dockerignore", @embedFile("templates/ts/dot-dockerignore") },
    .{ "package.json", @embedFile("templates/ts/package.json") },
    // The lockfile, so that a new project's first `npm install`
    // installs the packages this repository's gates passed with,
    // down to esbuild, which tsx asks for as a range: exact
    // versions in package.json pin only the packages it names.
    .{ "package-lock.json", @embedFile("templates/ts/package-lock.json") },
    .{ "tsconfig.json", @embedFile("templates/ts/tsconfig.json") },
    .{ "src/list_items.ts", @embedFile("templates/ts/src/list_items.ts") },
    .{ "src/create_item.ts", @embedFile("templates/ts/src/create_item.ts") },
};
const templates_zig = .{
    .{ "AGENTS.md", @embedFile("templates/zig/AGENTS.md") },
    .{ "schema.sql", @embedFile("templates/zig/schema.sql") },
    .{ "migrations/0001_initial.sql", @embedFile("templates/zig/schema.sql") },
    .{ ".framework", @embedFile("templates/zig/dot-framework") },
    .{ ".gitignore", @embedFile("templates/zig/dot-gitignore") },
    .{ "Dockerfile", @embedFile("templates/zig/Dockerfile") },
    .{ ".dockerignore", @embedFile("templates/zig/dot-dockerignore") },
    .{ "src/list_items.zig", @embedFile("templates/zig/src/list_items.zig") },
    .{ "src/create_item.zig", @embedFile("templates/zig/src/create_item.zig") },
};
const templates_rust = .{
    .{ "AGENTS.md", @embedFile("templates/rust/AGENTS.md") },
    .{ "schema.sql", @embedFile("templates/rust/schema.sql") },
    .{ "migrations/0001_initial.sql", @embedFile("templates/rust/schema.sql") },
    .{ ".framework", @embedFile("templates/rust/dot-framework") },
    .{ ".gitignore", @embedFile("templates/rust/dot-gitignore") },
    .{ "Dockerfile", @embedFile("templates/rust/Dockerfile") },
    .{ ".dockerignore", @embedFile("templates/rust/dot-dockerignore") },
    .{ "src/list_items.rs", @embedFile("templates/rust/src/list_items.rs") },
    .{ "src/create_item.rs", @embedFile("templates/rust/src/create_item.rs") },
};

/// By the flag of each language (`NewArgs.languages`).
const templates = .{ .ts = templates_ts, .zig = templates_zig, .rust = templates_rust };

fn cmd_new(args: NewArgs) !void {
    const name = args.name;
    var languages_given: u32 = 0;
    inline for (NewArgs.languages) |language| {
        languages_given += @intFromBool(@field(args, language.flag));
    }
    if (languages_given != 1) {
        command_error.write(stderr, .language_missing, "`new` needs the one language that " ++
            "the project is written in\n" ++
            "  = help: write `kissly new --ts {s}`, or with another of " ++
            NewArgs.languages_named ++ ": `kissly new --help` says what each is\n", .{
            name,
        }) catch {};
        std.process.exit(1);
    }

    const stdout = std.io.getStdOut().writer();

    try project_folder_make(name);

    const dir = try std.fs.cwd().openDir(name, .{});
    dir.makeDir("src") catch {};
    dir.makeDir(annotation_migrations.migrations_dir) catch {};
    // Of framework/, only the guide: the rest is generated by `kissly build`.

    var guide: ?[]const u8 = null;
    inline for (NewArgs.languages) |language| {
        if (@field(args, language.flag)) {
            try templates_write(dir, name, @field(templates, language.flag));
            guide = language.guide;
        }
    }
    try ensure_guide(dir);

    try stdout.print(
        \\
        \\  Created {s}/
        \\
        \\  Next steps:
        \\    cd {s}
        \\    kissly dev
        \\
        \\  How careful your agent should be is not chosen yet. It will ask you.
        \\
        \\  The guide: {s}/{s}/start.md{s}{s}
        \\
        \\
    , .{
        name,
        name,
        name,
        project_guide.guide_dir,
        if (guide != null) ", then " else "",
        guide orelse "",
    });
    working.person_say("  " ++ simple_hint ++ "\n");
}

/// For a person who just made a project, or waits for its first build
/// (owner, 2027-01-02). An agent has no use for it, so no pipe is told.
const simple_hint = "K.I.S.S. Keep it super simple.";

fn templates_write(dir: std.fs.Dir, name: []const u8, comptime files: anytype) !void {
    var name_buffer: [std.fs.max_name_bytes + 16]u8 = undefined;
    inline for (files) |t| {
        const path = t[0];
        // The project's name, which npm wants in both (`npm_name`).
        const named = comptime std.mem.startsWith(u8, path, "package");
        const content = if (named) try std.mem.replaceOwned(
            u8,
            std.heap.page_allocator, // Two files, once, by a program that ends.
            t[1],
            "\"name\": \"project\"",
            try std.fmt.bufPrint(&name_buffer, "\"name\": \"{s}\"", .{npm_name(name)}),
        ) else t[1];
        if (std.mem.indexOfScalar(u8, path, '/')) |_| {
            // Has subdirectory — already created above.
        }
        const file = try dir.createFile(path, .{});
        defer file.close();

        try file.writeAll(content);
    }
}

/// The name a new project's package.json and its lockfile are given: its
/// folder's, or "project" where npm would refuse that. With none, npm wrote
/// the folder's into the lockfile at the first install, and each clone in a
/// folder of another name changed a committed file by building.
fn npm_name(path: []const u8) []const u8 {
    const name = std.fs.path.basename(path);
    const taken = for ([_][]const u8{ "node_modules", "kissly" }) |other| {
        if (std.mem.eql(u8, name, other)) break true;
    } else false;
    if (taken or name.len == 0 or name.len > 214) return "project"; // 214: npm's own.
    if (!std.ascii.isAlphanumeric(name[0])) return "project";
    for (name) |char| switch (char) {
        'a'...'z', '0'...'9', '-', '_', '.' => {},
        else => return "project",
    };
    return name;
}

/// Why a folder could not be made, in words where they are known.
fn folder_error(err: anyerror) []const u8 {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => "you may not write there",
        error.NotDir => "a part of its path is a file",
        error.NoSpaceLeft => "the disk is full",
        error.ReadOnlyFileSystem => "it is on a file system that is read only",
        else => @errorName(err),
    };
}

// =============================================================
// kissly build
// =============================================================

/// The server a user ships: optimized, cheap assertions on.
const server_release_path = "framework/bin/server";
/// The digest of the scan it was compiled from (`server_stale`).
const server_digest_path = "framework/bin/build_digest";
/// 128 bits as the manifest writes them: 32 hex digits.
const build_digest_len = 32;
/// The server `dev` runs: Debug, so the expensive checks are on too and
/// a rebuild takes seconds. Kept apart so that `dev` never replaces
/// the one that ships.
const server_dev_path = "framework/dev/bin/server";

fn cmd_build(gpa: std.mem.Allocator, args: BuildArgs) !void {
    const stdout = std.io.getStdOut().writer();
    const lock = try project_generate(gpa, .{
        .registry_check = args.locked,
        .development = false,
    });
    defer lock.release();

    if (generate_only()) return;
    try server_compile(gpa, .server, .ReleaseSafe, args.cpu);
    const digest = manifest_digest() orelse return error.ManifestInvalid;
    try std.fs.cwd().writeFile(.{ .sub_path = server_digest_path, .data = &digest });
    if (!actions_program(gpa)) {
        stderr.writeAll("note: the build does not check types: `npx tsc --noEmit` does\n") catch {};
    }
    // Last: whoever reads only the end reads this.
    try stdout.print("built {s} ({})\n", .{ server_release_path, try manifest_counts(gpa) });
}

/// Whether the command ends once the project's files are written: for
/// `zig build test-compile`, which compares them and compiles nothing.
fn generate_only() bool {
    const value = std.posix.getenv(product.env_generate_only) orelse return false;
    return std.mem.eql(u8, value, "1");
}

/// What makes a project's files from its source. The scanner is in this
/// program. The application is `packages/compiler`, a project of Kissly
/// that the scanner builds; with it the two files it can make are its own
/// (`src/compile_way.zig`).
const CompileWith = enum { scanner, app };

/// The one `zig build test-compile` asks for, or the scanner. What it
/// cannot be given ends the process: a comparison of the scanner with
/// itself must not pass for one with the application.
fn compile_with(gpa: std.mem.Allocator) ?compile_way.Way {
    const value = std.posix.getenv(product.env_compile_with) orelse return null;
    const with = std.meta.stringToEnum(CompileWith, value) orelse {
        command_error.write(stderr, .compile_with_unknown, product.env_compile_with ++
            " names no way to make a project's files\n" ++
            "  = help: set it to `scanner` or `app`, or leave it unset\n", .{}) catch {};
        std.process.exit(2);
    };
    if (with == .scanner) return null;
    const port = std.fmt.parseInt(
        u16,
        std.posix.getenv(product.env_compile_app) orelse "",
        10,
    ) catch 0;
    const said_path = std.posix.getenv(product.env_compile_said) orelse "";
    if (port == 0 or said_path.len == 0) {
        command_error.write(stderr, .compile_with_unbuilt, "the application is not there\n" ++
            "  = why: " ++ product.env_compile_with ++ " is `app`, and " ++
            product.env_compile_app ++ " is no port it listens on, or " ++
            product.env_compile_said ++ " names no file to say in what it did\n" ++
            "  = help: leave all three unset: the scanner makes the same files\n", .{}) catch {};
        std.process.exit(2);
    }
    return compile_way.Way.init(gpa, port, said_path);
}

/// Scan the handlers and write the project's generated files: the
/// registry, the manifest, the Zig file the server is compiled with,
/// the copy of the handlers that runs and the client file
/// (`src/annotation_client.zig`), and the module that binds the handlers
/// (`packages/ts/src/codegen.ts`). First the framework's package and the
/// project's own are put in place, so that a fresh clone needs no
/// command before this one. No other command writes them until the lock
/// returned is released: the caller holds it until nothing reads them
/// that must have these.
fn project_generate(
    gpa: std.mem.Allocator,
    options: struct {
        registry_check: bool,
        development: bool,
        /// `dev` itself: `annotation_client.Options`.
        build_learned: bool = false,
        /// As the scanner's (`ScanOptions`); its folder is made.
        audit_path: ?[]const u8 = null,
        /// Set, a wait for another command's lock ends: `Interrupted`.
        stop: ?*const std.atomic.Value(bool) = null,
        /// The build's lock, when the caller holds it already.
        held: ?BuildLock = null,
        /// The folder every generated file is written in.
        into: []const u8 = build_dir,
    },
) !BuildLock {
    // Arena for scanner (allocates freely, freed after scan completes).
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const allocator = arena.allocator();

    // What the project's folder says, before anything is written in it.
    const settings = settings_read(allocator) orelse return error.ProjectRefused;
    const body_max = parse_body_max(&settings) orelse return error.ProjectRefused;
    // The server reads it, each time it starts: refused here first.
    _ = settings.failures_max(stderr) catch return error.ProjectRefused;
    if (!version_expected(&settings)) return error.ProjectRefused;
    if (!actions_dir_there()) return error.ProjectRefused;
    if (registry_misplaced()) return error.ProjectRefused;

    const lock = options.held orelse try build_lock_take(build_lock.build_path, options.stop);
    errdefer if (options.held == null) lock.release();

    try ensure_guide(std.fs.cwd());
    // Zig actions need no Node.js, and no package of npm's.
    const zig = actions_zig(gpa);
    const rust = actions_rust(gpa);
    if (!zig and !rust) try packages_ready(gpa);
    // Asked first, as node is: cargo's own words come minutes later.
    if (rust) if (try project_tools.rust_check(allocator)) |missing| return tools_refused(missing);
    if (options.audit_path) |audit_path| {
        try std.fs.cwd().makePath(std.fs.path.dirname(audit_path).?);
    }

    const generated = try Generated.init(allocator, options.into, .{
        .development = options.development,
        .build_learned = options.build_learned,
        .zig = zig,
    });
    var way = compile_with(gpa);
    defer if (way) |*app| app.deinit();

    // Only where the application was built to keep a record, which is in no
    // project of anybody's but ours.
    var recorder = if (way == null and std.mem.eql(u8, options.into, build_dir))
        compile_record.Recorder.init(allocator)
    else
        null;

    var watched: working.Watched = undefined;
    watched.start(.{ .doing = "reading src/", .did = "read src/" });
    defer watched.stop();

    // Step 1: Run the annotation scanner (linked in-process — no subprocess).
    scanner.scan(allocator, .{
        .scan_dir = actions_dir ++ "/",
        .plugins_dir = plugins_dir,
        .zig = if (zig) .process else .server,
        .actions_zig_path = if (zig) generated.actions_table else null,
        .actions_rust_path = if (rust) generated.actions_rust else null,
        .manifest_path = generated.manifest,
        .registry_path = registry_path,
        .registry_check = options.registry_check,
        .project_zig_path = generated.project_file,
        .body_max = body_max.value,
        .client = generated.client,
        .schema_dir = ".",
        .audit_path = options.audit_path,
        .texts_maker = if (way) |*app|
            app.maker()
        else if (recorder) |*recording|
            recording.maker()
        else
            null,
    }) catch |err| switch (err) {
        // The scan says itself what it cannot read: this is a write.
        error.AccessDenied, error.PermissionDenied, error.NoSpaceLeft, error.ReadOnlyFileSystem => {
            return generated_refused(err);
        },
        else => return err,
    };

    if (rust) plugins_unread_say();

    // Step 2: the module that binds the handlers. Zig's is the table the
    // scan wrote.
    if (!zig and !rust) try codegen_run(allocator, &generated);

    // Step 3: the copy of the handlers the scan made, put in place of
    // the one that ran, now that the module importing it is written.
    try scanner.client_swap(allocator, generated.client);
    watched.end();
    // The build is as it is without.
    if (recorder) |*recording| if (recording.finish()) compile_record_feed.feed_start(gpa);
    return lock;
}

/// The files one build writes, all in one folder: what the module and the
/// project file name, they name beside themselves.
const Generated = struct {
    manifest: []const u8,
    project_file: []const u8,
    handlers: []const u8,
    operations: []const u8,
    /// Of a project of Zig alone: the table its program is compiled with.
    actions_table: []const u8,
    /// Of a project with Rust: the package its program is compiled from.
    actions_rust: []const u8,
    client: ClientOptions,

    const ClientOptions = @typeInfo(@FieldType(scanner.ScanOptions, "client")).optional.child;

    fn init(
        arena: std.mem.Allocator,
        into: []const u8,
        options: struct { development: bool, build_learned: bool, zig: bool },
    ) !Generated {
        assert(!std.fs.path.isAbsolute(into));
        assert(std.mem.startsWith(u8, into, build_dir));
        const join = std.fs.path.join;
        const generated: Generated = .{
            .manifest = try join(arena, &.{ into, "manifest.json" }),
            .project_file = try join(arena, &.{ into, "project.generated.zig" }),
            .handlers = try join(arena, &.{ into, "handlers.generated.ts" }),
            .operations = try join(arena, &.{ into, "operations.ts" }),
            .actions_table = try join(arena, &.{ into, "actions.generated.zig" }),
            .actions_rust = try join(arena, &.{ into, "rust" }),
            .client = .{
                .run_dir = try join(arena, &.{ into, "run" }),
                .table_path = try join(arena, &.{ into, "project.generated.js" }),
                .development = options.development,
                .build_learned = options.build_learned,
                .zig = options.zig,
            },
        };
        if (std.mem.eql(u8, into, build_dir)) {
            // Pair: where the other commands look for them.
            assert(std.mem.eql(u8, generated.manifest, manifest_path));
            assert(std.mem.eql(u8, generated.project_file, project_file_path));
            assert(std.mem.eql(u8, generated.client.table_path, client_file_path));
            assert(std.mem.eql(u8, generated.client.run_dir, build_lock.run_path));
        }
        return generated;
    }
};

/// A lock in `framework/` (`build_lock.zig`), which is made when it is
/// not there.
fn build_lock_take(path: []const u8, stop: ?*const std.atomic.Value(bool)) !BuildLock {
    std.fs.cwd().makeDir("framework") catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const lock = lock: {
        // Asked first, for a file system that cannot be written: the
        // open of the lock does not name that error.
        std.fs.cwd().access("framework", .{ .mode = .read_write }) catch |err| break :lock err;
        break :lock BuildLock.take(path, stop);
    } catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied, error.NoSpaceLeft, error.ReadOnlyFileSystem => {
            return generated_refused(err);
        },
        else => return err,
    };
    return lock orelse error.Interrupted;
}

/// A folder of a command's own, refused as a lock is (`build_lock_take`):
/// a `replay`'s, or a `benchmark`'s, whose wait `stop` ends.
fn command_folder_take(stop: ?*const std.atomic.Value(bool)) !build_lock.Folder {
    std.fs.cwd().makeDir("framework") catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const folder = folder: {
        std.fs.cwd().access("framework", .{ .mode = .read_write }) catch |err| break :folder err;
        const flag = stop orelse break :folder build_lock.replay_take();
        const taken = build_lock.benchmark_take(flag) catch |err| break :folder err;
        break :folder taken orelse return error.Interrupted;
    };
    return folder catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied, error.NoSpaceLeft, error.ReadOnlyFileSystem => {
            return generated_refused(err);
        },
        else => return err,
    };
}

fn generated_refused(err: anyerror) error{ProjectRefused} {
    command_error.write(stderr, .folder_not_writable, "the build cannot write in framework/, or " ++
        "operations.json\n" ++
        "  = cause: {s}\n" ++
        "  = help: framework/ may belong to another user, from a build as root or in a " ++
        "container: `ls -ld framework` says whose it is\n", .{folder_error(err)}) catch {};
    return error.ProjectRefused;
}

/// Have what runs the handlers in the project: Node, the framework's
/// package, written out of this program each time, and the packages of
/// package.json, which npm installs when they are not
/// (`project_tools.zig`).
fn packages_ready(gpa: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    if (try project_tools.check(arena)) |missing| return tools_refused(missing);
    try ensure_package();
    if (!try project_tools.install_needed(arena)) return;

    // The project's packages may run code as they are installed: without
    // the server's secrets, as the project's own.
    var watched: working.Watched = undefined;
    watched.start_said(.{
        .doing = "installing the project's packages with npm",
        .did = "installed the project's packages",
    }, null);
    defer watched.stop();

    var environment = try secrets.project_environment(arena);
    // The bucket's key is the server's.
    environment.remove(pack_start.env_key_id);
    environment.remove(pack_start.env_secret);
    if (try project_tools.install(arena, &environment)) |missing| return tools_refused(missing);
    watched.end();
}

fn tools_refused(missing: project_tools.Missing) error{ProjectRefused} {
    project_tools.write(stderr, missing) catch {};
    return error.ProjectRefused;
}

/// The program that writes `framework/handlers.generated.ts` and
/// `framework/operations.ts` from the scan's manifest: the SDK's own, by
/// `node` itself, which makes its JavaScript first. What it refuses it has
/// said.
fn codegen_run(allocator: std.mem.Allocator, generated: *const Generated) !void {
    var environment = try secrets.project_environment(allocator);
    defer environment.deinit();

    // The bucket's key is the server's.
    environment.remove(pack_start.env_key_id);
    environment.remove(pack_start.env_secret);

    // The copy, which the SDK writes the JavaScript of beside it.
    const run_next = try scanner.client_next_path(allocator, generated.client.run_dir);
    var child = std.process.Child.init(&.{
        "node",             package_dir ++ "/src/bin/framework-build.mjs",
        generated.manifest, generated.handlers,
        registry_path,      generated.operations,
        run_next,
    }, allocator);
    child.env_map = &environment;
    child.stderr_behavior = .Inherit;
    child.stdout_behavior = .Inherit;
    const term = try child.spawnAndWait();
    if (term == .Exited and term.Exited == 0) return;
    return error.CommandFailed;
}

/// Whether the project has the folder its actions are in, said on
/// standard error when it has not.
fn actions_dir_there() bool {
    if (directory_exists(actions_dir)) return true;
    const title = "the project has no src/\n" ++
        "  = why: a project's actions are in src/, which every command reads\n";
    if (directory_exists("handlers")) {
        command_error.write(stderr, .src_missing, title ++
            "  = help: it has a handlers/, as projects had before: `git mv handlers src`, and " ++
            "`src` for `handlers` in tsconfig.json\n", .{}) catch {};
    } else {
        command_error.write(stderr, .src_missing, title ++
            "  = help: make it, with an action in it: `kissly new --ts another` makes a " ++
            "project that has two\n", .{}) catch {};
    }
    return false;
}

fn directory_exists(path: []const u8) bool {
    const stat = std.fs.cwd().statFile(path) catch return false;
    return stat.kind == .directory;
}

/// Whether the numbers of the project's actions are where they were
/// before, and not where they are read: said, as a build that did not
/// find them would give the actions new ones, and the log's entries
/// would be other actions'.
fn registry_misplaced() bool {
    if (path_exists(registry_path)) return false;
    if (!path_exists(registry_path_old)) return false;
    command_error.write(stderr, .registry_moved, "the numbers of the project's actions are " ++
        "in " ++ registry_path_old ++ ", and are read from " ++ registry_path ++ " in the " ++
        "project's folder\n" ++
        "  = why: they are in the saved data, so they are committed, and everything in " ++
        "framework/ is generated and ignored\n" ++
        "  = help: `git mv " ++ registry_path_old ++ " " ++ registry_path ++ "`, and " ++
        "`/framework/` alone in .gitignore\n", .{}) catch {};
    return true;
}

/// Said once, before the first build of a kind on a machine (`toolchain.Kind`),
/// for who waits and for an agent that says how long its command may take. On
/// rented machines it took 4 to 7 minutes (2026-12-28), on a fast one 1 to 2.
/// That it goes on is said after it, as of any build (`working.zig`).
const first_build_said = "note: the first build on this machine compiles everything: " ++
    "1 to 7 minutes\n";

/// Compile the project's server from the generated project file. The
/// first build on a machine downloads the compiler and compiles SQLite;
/// after that only what changed is compiled. On a compile error the
/// compiler has printed it and the previous server, if any, is still
/// in place.
fn server_compile(
    gpa: std.mem.Allocator,
    program: toolchain.Program,
    optimize: toolchain.Optimize,
    cpu: toolchain.Cpu,
) !void {
    const prefix = switch (program) {
        .server => switch (optimize) {
            .ReleaseSafe => build_dir,
            .Debug => "framework/dev",
        },
        .check => check_dir,
    };
    const kind = toolchain.Kind{ .program = program, .optimize = optimize, .cpu = cpu };
    return server_compile_into(gpa, kind, project_file_path, prefix);
}

/// `project_file` is the one the scan wrote, and the program goes into
/// `prefix`/bin.
fn server_compile_into(
    gpa: std.mem.Allocator,
    kind: toolchain.Kind,
    project_file: []const u8,
    prefix: []const u8,
) !void {
    var arena_instance = std.heap.ArenaAllocator.init(gpa);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();

    var cache = try toolchain.cache_open(arena);
    defer cache.dir.close();

    const succeeded = toolchain.succeeded(cache.dir, framework_source_id, kind);
    if (build_memory.read(arena)) |free| {
        const answer = build_memory.answer(free, succeeded);
        build_memory.write(stderr, free, answer) catch {};
        if (answer == .too_little) return error.ServerBuildFailed;
    }
    if (!succeeded) stderr.writeAll(first_build_said) catch {};
    // Nothing was ever built in it: the project is new.
    if (server_for(true, path_exists(server_release_path), path_exists(server_dev_path)) == null) {
        working.aside(simple_hint);
    }

    const zig_exe = try toolchain.compiler_ensure(arena, cache.dir, cache.path);
    const source_path = try toolchain.source_ensure(
        arena,
        cache.dir,
        cache.path,
        framework_source,
        framework_source_id,
    );
    try std.fs.cwd().makePath(prefix);
    const actions: ?[]const u8 = if (actions_zig(gpa))
        try std.fs.cwd().realpathAlloc(arena, std.fs.path.dirname(project_file).?)
    else
        null;
    var watched: working.Watched = undefined;
    watched.start(switch (kind.program) {
        .server => .{ .doing = "compiling the server", .did = "compiled the server" },
        .check => .{
            .doing = "compiling the server that the tests run on",
            .did = "compiled the server that the tests run on",
        },
    });
    defer watched.stop();

    try toolchain.server_build(arena, .{
        .zig_exe = zig_exe,
        .source_path = source_path,
        .cache_dir_path = cache.path,
        .project_file = try std.fs.cwd().realpathAlloc(arena, project_file),
        .actions = actions,
        .actions_rust = if (actions_rust(gpa)) try std.fs.cwd().realpathAlloc(
            arena,
            try std.fs.path.join(arena, &.{ std.fs.path.dirname(project_file).?, "rust" }),
        ) else null,
        .prefix = try std.fs.cwd().realpathAlloc(arena, prefix),
        .kind = kind,
        .git_commit = &git_commit,
        .release = version,
    });
    watched.end();
    toolchain.succeeded_write(cache.dir, framework_source_id, kind);
}

// =============================================================
// kissly check
// =============================================================

/// Where `check` keeps its program, and the files of its runs.
const check_dir = "framework/check";
const check_program_path = check_dir ++ "/bin/server-check";
const check_runs_path = check_dir ++ "/runs";
/// What the build read of the project's rules, for the program that plays
/// the tests: it writes the list an auditor reads.
const check_facts_path = check_dir ++ "/facts.json";

/// `check`'s arguments, when that is the command: the tests to play,
/// each a name that ends in `.test`; none given, all of the project's. By
/// hand: `stdx.flags` reads no list. Null for another command, and when
/// its help is asked, which `flags` prints.
fn check_arguments(gpa: std.mem.Allocator) !?CheckArguments {
    const argv = std.os.argv;
    if (argv.len < 2 or !std.mem.eql(u8, std.mem.span(argv[1]), "check")) return null;
    var tests: std.ArrayListUnmanaged([:0]const u8) = .empty;
    errdefer tests.deinit(gpa);

    var keep: ?[:0]const u8 = null;
    for (argv[2..]) |argument_z| {
        const argument = std.mem.span(argument_z);
        if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) {
            tests.deinit(gpa);
            return null;
        }
        if (std.mem.startsWith(u8, argument, check_keep_flag) and keep == null) {
            keep = argument;
            continue;
        }
        if (std.mem.endsWith(u8, argument, ".test") and argument[0] != '-') {
            try tests.append(gpa, argument);
            continue;
        }
        // `--kep=...`, `--keep tests/kept/0001_january.sql`: a slip of the one
        // flag there is.
        const name = argument[0 .. std.mem.indexOfScalar(u8, argument, '=') orelse argument.len];
        if (stdx.near(&.{"--keep"}, name) != null) {
            command_error.write(stderr, .argument_unknown, "`check` does not take `{s}`\n" ++
                "  = help: write `--keep=<file>`, once, and the test\n", .{argument}) catch {};
            std.process.exit(1);
        }
        command_error.write(stderr, .argument_unknown, "`check` does not take `{s}`\n" ++
            "  = help: it takes tests, or nothing: `kissly check tests/home.test`, " ++
            "`kissly check`. The project's actions are in src/\n", .{argument}) catch {};
        std.process.exit(1);
    }
    if (keep != null and tests.items.len != 1) {
        // Before the build: said at once.
        command_error.write(stderr, .keep_one_test, "`--keep` takes one test\n" ++
            "  = why: the rows it writes are those one test leaves, on a database of its " ++
            "own\n" ++
            "  = help: name the test whose rows are kept: `kissly check " ++
            "--keep=tests/kept/0001_january.sql tests/ann_books.test`\n", .{}) catch {};
        std.process.exit(1);
    }
    return .{ .tests = try tests.toOwnedSlice(gpa), .keep = keep };
}

const CheckArguments = struct {
    tests: []const [:0]const u8,
    /// `--keep=<file>`, whole: given on to the program that plays the test.
    keep: ?[:0]const u8,
};

const check_keep_flag = "--keep=";

/// Build the project's simulated server and become it (`exec`), so that
/// its exit code is this command's.
fn cmd_check(
    gpa: std.mem.Allocator,
    tests: []const [:0]const u8,
    keep: ?[:0]const u8,
) !void {
    // Its folder is one `check`'s at a time. Taken before the build's lock,
    // so that a `check` that waits holds up no `dev`.
    try project_there();
    const check_lock = try build_lock_take(build_lock.check_path, null);
    const zig = actions_zig(gpa);
    // The actions are a program of their own: Zig's, or Rust's.
    const program = actions_program(gpa);
    if (zig) try compiler_give(gpa);
    // A test that opens a page runs the page's own script: only then is
    // anything of it written, installed or started.
    const pages = try pages_ready(gpa, tests);
    const nothing_written = compiled: {
        // Held to here and no longer: `dev` builds while the tests play,
        // which run a copy.
        const development = client_development(gpa);
        // What the browser's engine reports of a page, it reports in
        // development: a test of a page is given them.
        const lock = try project_generate_quiet(
            gpa,
            check_facts_path,
            development or pages,
            null,
        );
        defer lock.release();

        // After what is wrong with the project itself, such as no action.
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();

        if (tests.len == 0 and check_none.none(arena_state.allocator())) {
            const misspelt = try check_none.left_out_say(arena_state.allocator(), stderr);
            if (misspelt == 0) try check_none.none_write(stderr);
            break :compiled true;
        }
        try server_compile(gpa, .check, .Debug, .baseline);
        try check_build_copy(gpa, program);
        // The project's files as the command before left them: a server
        // `build` made is refused a client that is not its own.
        if (pages and !development) _ = try project_generate_quiet(gpa, null, false, lock);
        break :compiled false;
    };
    if (nothing_written) {
        // The build's lock is let go: they may take minutes. Refused
        // however they end: no written test is a refusal already.
        _ = check_units.run_say(gpa, true, units_language(gpa));
        check_units.verdict_say(.refused);
        return error.NothingChecked;
    }
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(gpa);

    try argv.appendSlice(gpa, &.{
        check_program_path,
        check_handlers_flag(program),
        "--runs=" ++ check_runs_path,
        "--facts=" ++ check_facts_path,
    });
    try argv.append(gpa, if (program)
        "--workers=" ++ check_copy_export ++ check_workers_zig
    else
        "--workers=" ++ check_copy_export ++ check_workers_typescript);
    if (pages) try argv.append(gpa, "--pages=" ++ check_pages_install.command);
    if (keep) |flag| try argv.append(gpa, flag);
    try argv.append(gpa, "--");
    for (tests) |name| try argv.append(gpa, name);
    try check_lock.keep();
    const err = std.process.execv(gpa, argv.items);
    command_error.write(stderr, .program_failed, "the program that runs the tests could not be " ++
        "run\n" ++
        "  --> {s}\n" ++
        "  = cause: {s}\n" ++
        "  = help: `kissly check` builds it again\n", .{
        check_program_path, @errorName(err),
    }) catch {};
    return error.CommandFailed;
}

/// Have `zig`, in the command of a project's own tests (`unit_tests`), be the
/// compiler its actions are compiled with, and what it keeps in the same
/// cache: none has to be installed, and no folder of its own is left in the
/// project.
fn compiler_give(gpa: std.mem.Allocator) !void {
    var arena_instance = std.heap.ArenaAllocator.init(gpa);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    var cache = try toolchain.cache_open(arena);
    defer cache.dir.close();

    const compiler = try toolchain.compiler_ensure(arena, cache.dir, cache.path);
    const path = try std.fmt.allocPrintZ(arena, "{s}:{s}", .{
        std.fs.path.dirname(compiler).?,
        std.posix.getenv("PATH") orelse "/usr/bin:/bin",
    });
    const kept = try std.fmt.allocPrintZ(arena, "{s}/zig-cache", .{cache.path});
    if (setenv("PATH", path, 1) != 0) return error.OutOfMemory;
    // One that the developer chose stays.
    if (setenv("ZIG_LOCAL_CACHE_DIR", kept, 0) != 0) return error.OutOfMemory;
}

/// The language a project's unit tests are written in, for the example
/// of their command.
fn units_language(gpa: std.mem.Allocator) check_units.Language {
    if (actions_zig(gpa)) return .zig;
    if (actions_rust(gpa)) return .rust;
    return .typescript;
}

/// The flag that gives the program of `check` and `repl` its handlers'
/// command, run from the copy.
fn check_handlers_flag(program: bool) []const u8 {
    return if (program)
        "--handlers=" ++ check_copy_export ++ replay_handlers_zig
    else
        "--handlers=" ++ check_copy_export ++ check_handlers_typescript;
}

/// The copy of the build just made, which `check` and `repl` run.
fn check_build_copy(gpa: std.mem.Allocator, program: bool) !void {
    const to = build_lock.check_copy_path;
    if (program) return build_lock.copy_actions(check_dir ++ "/bin", to);
    if (!try build_lock.copy(gpa, to)) unreachable; // Just built.
}

// =============================================================
// kissly benchmark
// =============================================================

/// What was typed after `benchmark`, when that is the command and its
/// help is not asked for, which `flags` prints. By hand, as
/// `check_arguments`: the program after `--` is any number of words.
fn benchmark_arguments() ?[]const [*:0]const u8 {
    const argv = std.os.argv;
    if (argv.len < 2 or !std.mem.eql(u8, std.mem.span(argv[1]), "benchmark")) return null;
    for (argv[2..]) |argument_z| {
        const argument = std.mem.span(argument_z);
        if (std.mem.eql(u8, argument, "--")) break;
        if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return null;
    }
    return argv[2..];
}

/// `kissly benchmark` (`src/benchmark_command.zig`): this folder's
/// server is built as `kissly build` builds it, the earlier commit's
/// beside it, and the rounds are run. What it ends with is the command's
/// exit: 2 for anything refused, the build of this folder too.
fn cmd_benchmark(gpa: std.mem.Allocator, words_z: []const [*:0]const u8) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const words = try arena.alloc([]const u8, words_z.len);
    for (words, words_z) |*word, word_z| word.* = std.mem.span(word_z);
    const asked = switch (try benchmark.arguments_read(stderr, words)) {
        .arguments => |read| read,
        .refused => return benchmark.exit_refused,
        .help => unreachable, // `benchmark_arguments`.
    };
    project_there() catch return benchmark.exit_refused;
    const commit: ?benchmark.Commit = if (asked.against) |named|
        try benchmark.commit_read(arena, stderr, named) orelse return benchmark.exit_refused
    else
        null;
    if (dev_machine.io_uring_check()) |refusal| {
        try dev_machine.write(stderr, refusal, ".");
        return benchmark.exit_refused;
    }

    // Before a server is started: there is no moment at which a Ctrl-C
    // leaves one running, or a copy on the disk.
    install_signal_handlers();
    command_error.stop = &shutdown_requested;
    benchmark_round.temporary_check(arena) catch return benchmark.exit_refused;
    const build = benchmark_folder_take() catch |err| {
        if (benchmark.stopped_said(&shutdown_requested)) return benchmark.exit_refused;
        _ = try main_result(err);
        return benchmark.exit_refused;
    };
    defer build_lock.benchmark_give(&build);

    // What is timed, as it is before the build reads it: a commit made
    // while the rounds run is another version.
    const head = try benchmark.head_read(arena);
    const changed = try benchmark.uncommitted(arena);
    benchmark_build(gpa, build.path) catch |err| {
        if (benchmark.stopped_said(&shutdown_requested)) return benchmark.exit_refused;
        _ = try main_result(err);
        return benchmark.exit_refused;
    };
    // Its lock is held until the command ends.
    const earlier: ?BenchmarkEarlier = if (commit) |*found|
        try benchmark_earlier(arena, found) orelse {
            _ = benchmark.stopped_said(&shutdown_requested);
            return benchmark.exit_refused;
        }
    else
        null;
    defer if (earlier) |*built| built.lock.close();

    const plan: benchmark.Plan = .{
        .arguments = asked,
        .project = try std.fs.cwd().realpathAlloc(arena, "."),
        .commit = commit,
        .earlier = if (earlier) |*built| built.folder else null,
        .build = build.path,
        .head = head,
        .changed = changed,
        .release = version,
        .stop = &shutdown_requested,
    };
    var out = std.io.bufferedWriter(std.io.getStdOut().writer());
    const exit = try benchmark.run(arena, out.writer(), &plan);
    try out.flush();
    return exit;
}

/// The folder of this run's build, which is given back when it ends.
fn benchmark_folder_take() !build_lock.Folder {
    return command_folder_take(&shutdown_requested) catch |err| switch (err) {
        error.PathAlreadyExists => {
            command_error.write(stderr, .folder_unmade, "the benchmark's build needs a folder " ++
                "of its own in " ++ build_lock.benchmark_dir ++ "/, and what is there is not " ++
                "one it made\n" ++
                "  = saved: nothing was started\n" ++
                "  = help: move what is in " ++ build_lock.benchmark_dir ++ "/ out of " ++
                "framework/, which is the build's\n", .{}) catch {};
            return error.ProjectRefused;
        },
        else => return err,
    };
}

/// This folder's server, as `cmd_build` builds the one that ships, with
/// nothing said of a build that passed: whole in `into`, so that no file
/// is written that a `dev` of this folder serves or loads again, before,
/// during or after. A file saved from here on is in no round either.
fn benchmark_build(gpa: std.mem.Allocator, into: []const u8) !void {
    assert(std.mem.startsWith(u8, into, build_lock.benchmark_dir ++ "/"));
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const lock = try project_generate(gpa, .{
        .registry_check = false,
        .development = false,
        .stop = &shutdown_requested,
        .into = into,
    });
    // The compiler reads `into` alone: a `dev` builds beside it.
    lock.release();
    const generated = try Generated.init(arena_state.allocator(), into, .{
        .development = false,
        .build_learned = false,
        .zig = actions_zig(gpa),
    });
    const kind: toolchain.Kind = .{
        .program = .server,
        .optimize = .ReleaseSafe,
        .cpu = .baseline,
    };
    try server_compile_into(gpa, kind, generated.project_file, into);
}

const BenchmarkEarlier = struct {
    folder: []const u8,
    /// Held shared: no other run builds in the folder or deletes it.
    lock: benchmark.EarlierLock,
};

/// The application as it was at the commit, built with this program, in
/// a folder of the user's cache that is kept: the next benchmark against
/// that commit builds nothing. Null when it does not build, which is
/// said, or at Ctrl-C.
fn benchmark_earlier(
    arena: std.mem.Allocator,
    commit: *const benchmark.Commit,
) !?BenchmarkEarlier {
    var cache = try toolchain.cache_open(arena);
    defer cache.dir.close();

    const project = try std.fs.cwd().realpathAlloc(arena, ".");
    // Named for the commit, the project it is of and this program's
    // source: both versions are built with today's Kissly.
    const folder = try std.fmt.allocPrint(arena, "{s}/benchmark/{s}-{x}-{s}", .{
        cache.path,
        commit.id,
        std.hash.Wyhash.hash(0, project),
        std.mem.trim(u8, framework_source_id, "\n "),
    });
    const mark = try std.fmt.allocPrint(arena, "{s}/" ++ benchmark.earlier_mark, .{folder});
    const lock = try benchmark.EarlierLock.open(arena, folder);
    errdefer lock.close();

    // Twice at the most: not there and built, then there. A third time
    // only when another run's trim deleted it between the two, before its
    // lock was had again; the trim deletes those used last of all last.
    for (0..3) |_| {
        lock.take(.shared, commit, &shutdown_requested) catch |err| switch (err) {
            error.Refused, error.Interrupted => return null,
            else => return err,
        };
        if (path_exists(mark)) {
            // Written again: its time says when it was last used.
            try std.fs.cwd().writeFile(.{ .sub_path = mark, .data = "built\n" });
            // The older builds go whether this one is built or found: the
            // folder holds `earlier_builds_max` at the most, this one
            // among them, and those that other runs use.
            try benchmark.earlier_builds_trim(arena, std.fs.path.dirname(folder).?, folder);
            return .{ .folder = folder, .lock = lock };
        }
        lock.take(.exclusive, commit, &shutdown_requested) catch |err| switch (err) {
            error.Refused, error.Interrupted => return null,
            else => return err,
        };
        // Another run built it while this one waited.
        if (path_exists(mark)) continue;
        if (!try benchmark_earlier_build(arena, commit, folder)) return null;
        try std.fs.cwd().writeFile(.{ .sub_path = mark, .data = "built\n" });
    }
    return error.EarlierBuildDeleted;
}

/// Make the build in `folder`, whose lock the caller has alone. A folder
/// whose build did not end has no mark, and is made again. False when it
/// does not build, which is said.
fn benchmark_earlier_build(
    arena: std.mem.Allocator,
    commit: *const benchmark.Commit,
    folder: []const u8,
) !bool {
    var watched: working.Watched = undefined;
    watched.start_said(.{
        .doing = try std.fmt.allocPrint(
            arena,
            "building the application as it was at {s}, once",
            .{commit.short()},
        ),
        .did = "built the earlier application",
    }, null);
    defer watched.stop();

    std.fs.cwd().deleteTree(folder) catch {};
    const exported = try benchmark.commit_export(arena, commit, folder);
    var cause: []const u8 = exported.said;
    if (exported.passed) {
        var program_buffer: [std.fs.max_path_bytes]u8 = undefined;
        // This program, also when another Kissly was installed in its place
        // since it started: the folder is named for this one's source, and
        // Linux names a replaced file by its path with " (deleted)" behind
        // it, which cannot be run. `/proc/self/exe` is the file itself.
        const program = if (builtin.os.tag == .linux)
            "/proc/self/exe"
        else
            try std.fs.selfExePath(&program_buffer);
        const built = try std.process.Child.run(.{
            .allocator = arena,
            .argv = &.{ program, "build" },
            .cwd = folder,
            .max_output_bytes = 16 * 1024 * 1024,
        });
        if (built.term == .Exited and built.term.Exited == 0) {
            watched.end();
            return true;
        }
        cause = benchmark.build_error_first(built.stderr);
    }
    command_error.write(stderr, .benchmark_earlier_build, "the application at {s} does not " ++
        "build with this Kissly\n" ++
        "  = saved: nothing was measured\n" ++
        "  = cause: {s}\n" ++
        "  = help: take a later commit for --against\n", .{ commit.short(), cause }) catch {};
    return false;
}

// =============================================================
// kissly repl
// =============================================================

/// Where `repl`'s database, log and record are: among `check`'s runs,
/// so that `replay` and `failures` of one are given the program that
/// wrote it (`check_record`). The next `repl` empties it, and the next
/// `check` that plays a test empties the folder of the runs, this in it.
const repl_data_path = check_runs_path ++ "/repl";

/// What `repl` begins from, when that is the command: `empty`, or a
/// test's file. Null for another command, and when its help is asked,
/// which `flags` prints. By hand, as `check_arguments`: what is refused
/// here ends as a refused `repl` does, with 2.
fn repl_arguments() ?[:0]const u8 {
    const argv = std.os.argv;
    if (argv.len < 2 or !std.mem.eql(u8, std.mem.span(argv[1]), "repl")) return null;
    for (argv[2..]) |argument_z| {
        const argument = std.mem.span(argument_z);
        if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return null;
    }
    const help = "name what to begin from, and send the steps: `kissly repl empty " ++
        "< steps.txt`, the database as the migrations make it, or `kissly repl " ++
        "tests/<name>.test < steps.txt`, a test's start with its steps played";
    if (argv.len == 2) {
        command_error.write(stderr, .repl_start, "`repl` is not told what to begin from\n" ++
            "  = help: " ++ help ++ "\n", .{}) catch {};
        std.process.exit(2);
    }
    const start = std.mem.span(argv[2]);
    const known = repl.start_known(start);
    if (!known or argv.len > 3) {
        command_error.write(stderr, .repl_start, "`repl` does not take `{s}`\n" ++
            "  = help: " ++ help ++ "\n", .{
            if (known) std.mem.span(argv[3]) else start,
        }) catch {};
        std.process.exit(2);
    }
    // Before the build: said at once.
    if (std.posix.isatty(std.io.getStdIn().handle)) {
        repl.terminal_refuse(stderr) catch {};
        std.process.exit(2);
    }
    return start;
}

/// Read standard input to its end when it is not a file, and put what
/// was read in its place: a file with no name, which the program that
/// plays the run reads as it would have read the pipe. So `repl`
/// waits for whoever sends its steps before it takes the project's lock,
/// and holds the lock only while it builds and plays.
///
/// At most one byte over `repl`'s text is read: with that byte the
/// run is refused for its size, by the program that would refuse it
/// of a file (`src/repl.zig`), and the rest of the pipe is not waited for.
fn repl_input_take() !void {
    const stdin = std.io.getStdIn();
    if (standard_input_closed) return repl_input_refused("standard input is closed");
    // Open: `descriptors_open`.
    const stat = stdin.stat() catch |err| return repl_input_refused(@errorName(err));
    // A file is all there already, and `/dev/null` ends at once.
    if (stat.kind == .file or stat.kind == .character_device) return;
    if (stat.kind == .directory) return repl_input_refused("standard input is a folder");

    const size_max = repl.text_size_max + 1;
    var buffer: [16 * 1024]u8 = undefined;
    const held = repl_input_file() catch |err| return repl_input_unkept(err);
    defer held.close();

    var size: usize = 0;
    // Bounded: `size_max` bytes, and each turn reads one at least.
    while (size < size_max) {
        const count = stdin.read(buffer[0..@min(buffer.len, size_max - size)]) catch |err| {
            return repl_input_refused(@errorName(err));
        };
        if (count == 0) break;
        held.writeAll(buffer[0..count]) catch |err| return repl_input_unkept(err);
        size += count;
    }
    assert(size <= size_max);
    try held.seekTo(0);
    try std.posix.dup2(held.handle, stdin.handle);
}

/// Standard input cannot be read: said, and no step is played.
fn repl_input_refused(cause: []const u8) error{ReplRefused} {
    command_error.write(stderr, .repl_failed, "the steps could not be read\n" ++
        "  = cause: {s}\n" ++
        "  = help: send the steps through a pipe or from a file: `kissly repl empty < steps`\n", .{
        cause,
    }) catch {};
    return error.ReplRefused;
}

/// What was read of a pipe cannot be kept in `framework/` until it is
/// played: said as the build says it of its own files, and refused as
/// `repl` refuses.
fn repl_input_unkept(err: anyerror) anyerror {
    switch (err) {
        error.AccessDenied,
        error.NoSpaceLeft,
        error.ReadOnlyFileSystem,
        error.DiskQuota,
        error.FileTooBig,
        error.InputOutput,
        => generated_refused(err) catch {},
        else => return err,
    }
    return error.ReplRefused;
}

/// A file of the project's `framework/` that has no name any more: it is
/// gone with the last program that holds it open.
fn repl_input_file() !std.fs.File {
    std.fs.cwd().makeDir("framework") catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var name_buffer: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buffer, "framework/.repl-input-{x:0>16}", .{
        std.crypto.random.int(u64),
    }) catch unreachable;
    const file = try std.fs.cwd().createFile(name, .{ .read = true, .exclusive = true });
    errdefer file.close();

    try std.fs.cwd().deleteFile(name);
    return file;
}

/// Build the project's simulated server, as `check` does, and become it
/// (`exec`) as `repl`: its exit code is this command's.
fn cmd_repl(gpa: std.mem.Allocator, start: [:0]const u8) !void {
    project_there() catch return error.ReplRefused;
    // Before the lock: a pipe that is slow, or never ends, holds up no
    // `check` and no other `repl`.
    try repl_input_take();
    // The program and its folder are `check`'s: one of the two at a time.
    const check_lock = try build_lock_take(build_lock.check_path, null);
    const program = actions_program(gpa);
    {
        const development = client_development(gpa);
        const lock = project_generate_quiet(gpa, check_facts_path, development, null) catch |err| {
            return switch (err) {
                // Said by the build.
                error.BuildRefused, error.ProjectRefused => error.ReplRefused,
                else => err,
            };
        };
        defer lock.release();

        server_compile(gpa, .check, .Debug, .baseline) catch |err| return switch (err) {
            error.ServerBuildFailed => error.ReplRefused,
            else => err,
        };
        try check_build_copy(gpa, program);
    }
    const argv = [_][]const u8{
        check_program_path,
        "repl",
        check_handlers_flag(program),
        "--data=" ++ repl_data_path,
        "--",
        start,
    };
    try check_lock.keep();
    const err = std.process.execv(gpa, &argv);
    command_error.write(stderr, .program_failed, "the program that plays the steps could not " ++
        "be run\n" ++
        "  --> {s}\n" ++
        "  = cause: {s}\n" ++
        "  = help: `kissly repl` builds it again\n", .{
        check_program_path, @errorName(err),
    }) catch {};
    return error.ReplRefused;
}

/// The program of the pages, written to `framework/pages/` in a project
/// with a test that opens a page (`src/check_pages_install.zig`). The
/// lockfile is what jsdom and what it runs on are installed from: the
/// same bytes for every project of this `kissly`.
const pages_lock = @embedFile("packages/pages/package-lock.json");
const pages_files = [_]check_pages_install.File{
    .{
        .path = check_pages_install.dir ++ "/package.json",
        .content = @embedFile("packages/pages/package.json"),
    },
    .{ .path = check_pages_install.dir ++ "/package-lock.json", .content = pages_lock },
    .{
        .path = check_pages_install.dir ++ "/src/pages.mjs",
        .content = @embedFile("packages/pages/src/pages.mjs"),
    },
    .{
        .path = check_pages_install.dir ++ "/src/page_code.mjs",
        .content = @embedFile("packages/pages/src/page_code.mjs"),
    },
    .{
        .path = check_pages_install.dir ++ "/src/response.mjs",
        .content = @embedFile("packages/pages/src/response.mjs"),
    },
    .{
        .path = check_pages_install.dir ++ "/src/lacks.mjs",
        .content = @embedFile("packages/pages/src/lacks.mjs"),
    },
    .{
        .path = check_pages_install.dir ++ "/src/lacks_names.json",
        .content = @embedFile("packages/pages/src/lacks_names.json"),
    },
};

/// Whether a test this command plays opens a page; and if one does, what
/// runs a page is in the project when this returns.
fn pages_ready(gpa: std.mem.Allocator, tests: []const [:0]const u8) !bool {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const named = try arena.alloc([]const u8, tests.len);
    for (tests, named) |name, *path| path.* = name;
    if (!try check_pages_install.wanted(arena, named)) return false;
    // A package may run code as it is installed: none of these does, and
    // none is given the server's secrets.
    var environment = try secrets.project_environment(arena);
    const refused = check_pages_install.ready(
        arena,
        &pages_files,
        pages_lock,
        &environment,
    ) catch |err| {
        command_error.write(stderr, .folder_not_writable, "what runs a page under `check` could " ++
            "not be written\n" ++
            "  --> " ++ check_pages_install.dir ++ "\n" ++
            "  = cause: {s}\n" ++
            "  = help: framework/ may belong to another user, from a build as root or in a " ++
            "container: `ls -ld framework` says whose it is\n", .{folder_error(err)}) catch {};
        return error.ProjectRefused;
    } orelse return true;
    check_pages_install.write(stderr, refused) catch {};
    return error.ProjectRefused;
}

/// Generate the project's files for a command that is not the build: what
/// a build says of a project it accepts is not said, as `check` and
/// `replay` are run again and again, and their output is their own. What
/// it refuses is said, on standard error, and so is a project of no
/// action, which has nothing to run.
fn project_generate_quiet(
    gpa: std.mem.Allocator,
    audit_path: ?[]const u8,
    development: bool,
    held: ?BuildLock,
) !BuildLock {
    const stdout = try std.posix.dup(std.posix.STDOUT_FILENO);
    defer std.posix.close(stdout);

    const nowhere = try std.fs.openFileAbsolute("/dev/null", .{ .mode = .write_only });
    defer nowhere.close();

    try std.posix.dup2(nowhere.handle, std.posix.STDOUT_FILENO);
    defer std.posix.dup2(stdout, std.posix.STDOUT_FILENO) catch unreachable;

    const lock = try project_generate(gpa, .{
        .registry_check = false,
        .development = development,
        .audit_path = audit_path,
        .held = held,
    });
    // Written with a copy of handlers, and of no handler there is none.
    if (path_exists(build_lock.run_path ++ "/" ++ write_places.file_name)) return lock;
    if (held == null) lock.release();
    command_error.write(stderr, .actions_missing, "there is no action in " ++ actions_dir ++
        "/\n" ++
        "  = why: a test and a recorded call each run the project's actions\n" ++
        "  = help: write one: framework/guide/start.md\n", .{}) catch {};
    return error.ProjectRefused;
}

/// Whether the client file now in the project is `dev`'s. `check` and
/// `replay` generate the project's files again, and leave them as the command
/// before it made them: a `dev` that runs beside it has its sidecar load
/// them, and a server `build` made is refused files that are not its own.
fn client_development(gpa: std.mem.Allocator) bool {
    const text = std.fs.cwd().readFileAlloc(
        gpa,
        client_file_path,
        client_file_size_max,
    ) catch return false;
    defer gpa.free(text);

    return std.mem.indexOf(u8, text, "\nconst development = true\n") != null;
}

// =============================================================
// kissly dev
// =============================================================

/// `dev --timeout`. By a clock nobody sets: with the time of day, a clock
/// corrected meanwhile ended `dev` early, or long after.
const DevTimeout = struct {
    timer: std.time.Timer,
    after_ns: u64,
};

fn cmd_dev(gpa: std.mem.Allocator, args: DevArgs) !void {
    const stdout = std.io.getStdOut().writer();

    // If --timeout=N, exit after N seconds (for CI/testing).
    var timeout: ?DevTimeout = if (args.timeout > 0) .{
        .timer = try std.time.Timer.start(),
        .after_ns = @as(u64, args.timeout) * std.time.ns_per_s,
    } else null;

    // The server refuses it too, but only after the build.
    const address = switch (start_address.read(args.address, args.port, true)) {
        .address => |address| address,
        .refused => |refusal| {
            start_address.refusal_write(stderr, refusal) catch {};
            return error.CommandFailed;
        },
    };
    if (dev_refused(gpa)) std.process.exit(1);
    const settings = settings_read(gpa) orelse return error.ProjectRefused;
    defer gpa.free(settings.content);

    // Before anything is changed: the first start applies the migrations.
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();

        dev_machine.site_data_warn(arena.allocator(), stderr, settings.data()) catch {};
    }

    var watcher: FileWatcher = undefined;
    var build: server_dev_files.Build = undefined;
    {
        const lock = try project_generate(gpa, .{
            .registry_check = false,
            .development = true,
            .build_learned = true,
        });
        defer lock.release();

        if (generate_only()) return;
        // Watched from before the first compile, which takes the longest:
        // a file saved during it is a change the loop below then finds.
        watcher = try FileWatcher.init(gpa, actions_dir);
        // Before what takes the longest: with nothing said it looks stuck.
        try stdout.writeAll("building\n");
        try server_compile(gpa, .server, .Debug, .baseline);
        build = dev_build() orelse return error.BuildUnreadable;
        try stdout.print("built: {}\n", .{try manifest_counts(gpa)});
    }

    // Handlers reach the signal's flag, not the server: installed
    // before it exists, so there is no moment at which a Ctrl-C leaves
    // it running. (A Ctrl-C at a terminal reaches the server too: it
    // kills the processes it started and dies.)
    install_signal_handlers();

    var dev = DevProcesses{
        .gpa = gpa,
        .data = settings.data(),
        .failures_none = (settings.failures_max(stderr) catch null) == 0,
        .run = args.run,
        .port = args.port,
        .address = address,
        .address_given = args.address,
        .build = build,
        .server = null,
        .starting = null,
        .running_said = false,
    };
    defer dev.stop();

    dev_run(gpa, if (timeout) |*set| set else null, &dev, &watcher) catch |err| {
        // Ending: a Ctrl-C at a terminal, and a service manager's stop,
        // reach the server and a compiler too. What fails because they
        // ended is no error of anyone's.
        if (!shutdown_requested.load(.acquire)) return err;
    };
    if (shutdown_requested.load(.acquire)) {
        try stdout.print("\n[dev]     shutting down...\n", .{});
    }
}

fn dev_run(
    gpa: std.mem.Allocator,
    timeout: ?*DevTimeout,
    dev: *DevProcesses,
    watcher: *FileWatcher,
) !void {
    try dev.start_or_wait(false);
    try dev_watch_loop(gpa, timeout, dev, watcher);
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
/// they are not: as long as the server holds who asks for a page
/// (`first_start.zig`, which says why the number).
const handlers_slow_s: u64 = first_start.first_start_development_max_ms / std.time.ms_per_s;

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
/// (`start`): the server starts the sidecar and, for a
/// project with a worker, its worker processes, each of which runs one
/// worker's run at a time (`FRAMEWORK_ROLE=worker`); it kills the one it
/// gives up on and starts each that exits again. Only the parent of a
/// process can signal it with no risk of reaching another that took its
/// pid. `dev` asks the server to replace them all when a handler changed
/// (`sidecars_restart`).
const DevProcesses = struct {
    gpa: std.mem.Allocator,
    data: []const u8,
    /// `.framework` says that no failure is kept.
    failures_none: bool,
    /// `--run`, given on to every server it starts: the server reads and
    /// refuses it (`start_runs.zig`).
    run: ?[]const u8,
    /// 0 until the first server has started and said which port it
    /// got. Later servers are started on that same port, so the address
    /// printed at the start stays true across rebuilds.
    port: u16,
    /// Where the server listens: its port is `port`, once that is known.
    address: std.net.Address,
    /// `--address` as given, for each server that is started.
    address_given: ?[]const u8,
    /// The build that runs (`dev_build`): its server, and its handlers.
    /// Kept here, not read from the files at a change: `check` may have
    /// written them again since.
    build: server_dev_files.Build,
    server: ?ServerChild,
    /// The handlers are starting: their process has not told the server
    /// that it is ready. A server that was just started holds who asks for
    /// a page until it is, or has failed (`first_start.zig`); after a
    /// reload of the handlers alone, every page is the failure page. Null
    /// once it is ready (`ready_check`).
    starting: ?Starting,
    /// The address was printed as one that serves pages.
    running_said: bool,

    const Starting = struct {
        /// Since it was started. By a clock nobody sets, as `DevTimeout`.
        timer: std.time.Timer,
        /// For a file that was saved, which is said once it serves; and
        /// not at the start of `dev`. The first server that serves is said
        /// to listen, whichever it is: the start's may have been refused
        /// (`start_or_wait`).
        rebuilt: bool,
        /// Said once each, however long it lasts.
        failed_said: bool = false,
        slow_said: bool = false,
        assets_kept: bool = false,
    };

    /// Keep the files of `assets/` of the build that is starting: until
    /// another serves, pages name them. Once it serves, when those of the
    /// build before are named no more; or, when a file is saved sooner,
    /// before the next build puts its own in their place.
    fn assets_keep(dev: *DevProcesses) void {
        const starting = if (dev.starting) |*starting| starting else return;
        if (starting.assets_kept) return;
        starting.assets_kept = true;
        server_dev_files.served_keep(dev.gpa, assets_path) catch |err| {
            stderr.print("[dev]     the files of assets/ could not be kept for the next " ++
                "build ({s}): while it is made, pages may lack them\n", .{
                @errorName(err),
            }) catch {};
        };
    }

    fn start(dev: *DevProcesses) !void {
        assert(dev.server == null);
        dev.server = try ServerChild.spawn(dev.gpa, .{
            .port = dev.port,
            .address = dev.address_given,
            .data = dev.data,
            .failures_none = dev.failures_none,
            .run = dev.run,
        });
        dev.port = dev.server.?.port;
        dev.address.setPort(dev.port);
    }

    /// `start`, and `ready_check` says when the handlers are ready, and
    /// what was reloaded. A server that refused to start has said why (a
    /// migration that failed, or was changed after it was applied): what
    /// to do about it is most often in a file, so `dev` goes on with no
    /// server and tries again at the next save.
    fn start_or_wait(dev: *DevProcesses, rebuilt: bool) !void {
        dev.starting = null;
        dev.start() catch |err| switch (err) {
            error.ServerExitedBeforeReady => {
                assert(dev.server == null);
                if (shutdown_requested.load(.acquire)) return;
                stderr.print("[server]  did not start, for what is said above. " ++
                    "Waiting for the next save of a file of the project\n", .{}) catch {};
                return;
            },
            else => return err,
        };
        dev.starting = .{ .timer = try std.time.Timer.start(), .rebuilt = rebuilt };
    }

    /// A server that stopped on its own has found something wrong, and
    /// the reason is on stderr above. It is not restarted: `dev` ends,
    /// with that said and no more (`error.CommandFailed`). One that a
    /// person or a service manager stopped (SIGTERM, SIGINT: `stopped`)
    /// has found nothing wrong: `dev` ends as if it had been told itself,
    /// which it is, a moment later, when both are told. Neither is for an
    /// assertion (`failure_record.assertion_stop_exit_code`,
    /// piece 9.5): its record says where it is, and the server starts
    /// again at the next save (`dev_reload` with no server).
    fn server_check(dev: *DevProcesses) !void {
        if (dev.server == null) return; // `start_or_wait`.
        const ended = dev.server.?.check_exited() orelse return;
        dev.server.?.remove_leftovers();
        dev.server = null;
        dev.starting = null;
        const exit_code = switch (ended) {
            .exit_code => |code| code,
            .signal => |signal| {
                if (signal == std.posix.SIG.TERM or signal == std.posix.SIG.INT) {
                    shutdown_requested.store(true, .release);
                    return;
                }
                stderr.print("[server]  ended by signal {d}, for what is said above, so dev " ++
                    "ends. Everything answered as saved is saved\n", .{signal}) catch {};
                return error.CommandFailed;
            },
        };
        if (exit_code == failure_record.assertion_stop_exit_code) {
            assertion_say(dev.gpa, dev.data);
            stderr.print("[server]  stopped at an assertion. Waiting for the next " ++
                "save\n", .{}) catch {};
            return;
        }
        stderr.print("[server]  exited (code {d}), for what is said above, so dev ends. " ++
            "Everything answered as saved is saved\n", .{exit_code}) catch {};
        return error.CommandFailed;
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
            command_error.write(stderr, .restart_failed, "the server on port {d} did not take " ++
                "the new build\n" ++
                "  = cause: {s}\n" ++
                "  = why: `dev` asks it to start the handlers again, and got no answer\n" ++
                "  = help: end `kissly dev` (Ctrl-C), and start it again\n", .{
                server.port, @errorName(err),
            }) catch {};
            return err;
        };
        if (!std.mem.startsWith(u8, answer, admin.sidecars_restart_answer)) {
            command_error.write(stderr, .restart_failed, "the server did not take the new " ++
                "build\n" ++
                "  = cause: {s}\n" ++
                "  = help: end `kissly dev` (Ctrl-C), and start it again\n", .{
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
    fn ready_check(dev: *DevProcesses) !void {
        const starting = if (dev.starting) |*starting| starting else return;
        switch (sidecars_status(dev.server.?.port)) {
            .ready => {
                const rebuilt = starting.rebuilt;
                dev.assets_keep();
                dev.starting = null;
                if (dev.running_said) {
                    assert(rebuilt);
                    return stdout_say("rebuilt\n", .{});
                }
                dev.running_said = true;
                try stdout_say(
                    \\
                    \\  listening on {}
                    \\  {}
                    \\  watching {s}
                    \\
                    \\
                , .{
                    dev.url(),
                    start_address.DevReached{ .address = dev.address },
                    if (directory_exists(plugins_dir)) "src/ and plugins/" else "src/",
                });
            },
            .failed => {
                if (starting.failed_said) return;
                starting.failed_said = true;
                try stdout_say(
                    \\[sidecar] your handlers did not start: the process that runs them ended,
                    \\          and what it said is above. Until they start, every page of
                    \\          {} is "Something went wrong". Save a fix in {s}.
                    \\
                , .{
                    dev.url(),
                    if (directory_exists(plugins_dir)) "src/ or plugins/" else "src/",
                });
            },
            .starting => {
                if (starting.timer.read() < handlers_slow_s * std.time.ns_per_s) return;
                if (starting.slow_said) return;
                starting.slow_said = true;
                try stdout_say(
                    \\[sidecar] your handlers are not ready after {d} s. Until they are, every page
                    \\          of {} is "Something went wrong". Code that runs as
                    \\          a handler file loads (outside its functions) can hold them up.
                    \\
                , .{ handlers_slow_s, dev.url() });
            },
        }
    }

    fn url(dev: *const DevProcesses) start_address.DevUrl {
        return .{ .address = dev.address };
    }

    /// The server: as it stops it kills the processes it started.
    /// Idempotent.
    fn stop(dev: *DevProcesses) void {
        if (dev.server) |*server| server.stop();
        dev.server = null;
    }
};

/// What the last scan found in src/, as it is said after a build: the
/// actions, and the workers and crons when there are some.
const Counts = struct {
    actions: u32 = 0,
    workers: u32 = 0,
    crons: u32 = 0,

    pub fn format(counts: Counts, comptime _: []const u8, _: anytype, writer: anytype) !void {
        try one_write(writer, "", counts.actions, "action");
        if (counts.workers > 0) try one_write(writer, ", ", counts.workers, "worker");
        if (counts.crons > 0) try one_write(writer, ", ", counts.crons, "cron");
    }

    fn one_write(writer: anytype, before: []const u8, count: u32, word: []const u8) !void {
        const plural = if (count == 1) "" else "s";
        try writer.print("{s}{d} {s}{s}", .{ before, count, word, plural });
    }
};

fn manifest_counts(gpa: std.mem.Allocator) !Counts {
    const content = try std.fs.cwd().readFileAlloc(gpa, manifest_path, generated_size_max);
    defer gpa.free(content);

    // Only the phases are read; the scanner wrote and checked the rest.
    const Manifest = struct { annotations: []const struct { phase: scanner.Phase } };
    const parsed = std.json.parseFromSlice(Manifest, gpa, content, .{
        .ignore_unknown_fields = true,
    }) catch |err| {
        command_error.write(stderr, .manifest_damaged, "{s} is not what the build wrote\n" ++
            "  = cause: {s}\n" ++
            "  = help: run `kissly build` again: it writes the file anew\n", .{
            manifest_path, @errorName(err),
        }) catch {};
        return error.ManifestInvalid;
    };
    defer parsed.deinit();

    // An action has one `[handle]`, and so has a cron, beside its own
    // phase. A worker has its own alone.
    var counts: Counts = .{};
    var handles: u32 = 0;
    for (parsed.value.annotations) |annotation| switch (annotation.phase) {
        .execute => handles += 1,
        .worker => counts.workers += 1,
        .cron => counts.crons += 1,
        .translate, .prefetch, .render => {},
    };
    assert(handles >= counts.crons);
    counts.actions = handles - counts.crons;
    return counts;
}

/// The project's server, running as a child process.
const ServerChild = struct {
    child: std.process.Child,
    port: u16,
    /// The data's folder, as the server was given it: the caller's.
    data: []const u8,
    shm_name_buf: [32]u8,
    shm_name_len: u8,

    const Options = struct {
        /// 0 lets the server pick one.
        port: u16,
        /// Null: this machine's own (`--development`).
        address: ?[]const u8,
        data: []const u8,
        failures_none: bool,
        /// `dev --run`, as it was given: the server's to read.
        run: ?[]const u8,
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
            .data = options.data,
            .shm_name_buf = undefined,
            .shm_name_len = 0,
        };
        var port_buf: [16]u8 = undefined;
        var data_buf: [256]u8 = undefined;
        var address_buf: [128]u8 = undefined;
        const argv = [_][]const u8{
            server_dev_path,
            "start",
            std.fmt.bufPrint(&address_buf, "--address={s}", .{
                options.address orelse "127.0.0.1",
            }) catch return error.AddressTooLong,
            std.fmt.bufPrint(&port_buf, "--port={d}", .{port}) catch unreachable,
            std.fmt.bufPrint(&data_buf, "--data={s}", .{options.data}) catch
                return error.DataPathTooLong,
            // Made when it is not there, and made again when it is gone;
            // and a failure's page shows its record.
            "--development",
            // A project with no worker gets none, whatever this says.
            std.fmt.comptimePrint("--workers={d}", .{dev_worker_processes}),
            "--log=warn",
            // On the developer's machine, every CALL answered is kept
            // with its answer, a failure's too, for replay.
            if (options.failures_none) "--failures=failures" else "--failures=calls",
        };
        // Data that was put back as a trial runs no cron and no worker,
        // under `dev` as under any start, but the ones named.
        // Read by the spawn below, and not after it.
        const run: ?[]const u8 = if (options.run) |names|
            try std.fmt.allocPrint(gpa, "--run={s}", .{names})
        else
            null;
        defer if (run) |argument| gpa.free(argument);

        var argv_run: [argv.len + 1][]const u8 = undefined;
        stdx.copy_disjoint(.exact, []const u8, argv_run[0..argv.len], &argv);
        var argv_len: usize = argv.len;
        if (run) |argument| {
            argv_run[argv_len] = argument;
            argv_len += 1;
        }
        server.child = std.process.Child.init(argv_run[0..argv_len], gpa);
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
        // (`wire_sidecar` in dte/server.zig).
        const shm = std.fmt.bufPrint(&server.shm_name_buf, "framework-{d}", .{server.port}) catch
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
    /// once its port is its own (`emit_port` in main.zig). End of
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

    const Ended = union(enum) { exit_code: u32, signal: u32 };

    /// Non-blocking: how the server ended, if it has, on its own.
    fn check_exited(server: *ServerChild) ?Ended {
        const result = std.posix.waitpid(server.child.id, std.c.W.NOHANG);
        if (result.pid == 0) return null;
        return if (std.c.W.IFEXITED(result.status))
            .{ .exit_code = std.c.W.EXITSTATUS(result.status) }
        else
            .{ .signal = std.c.W.TERMSIG(result.status) };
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
        // In the data's folder (`sidecar_path_default` in main.zig); none
        // was made in a folder whose name is too long for one.
        var path_buf: data_folder.SocketPathBuffer = undefined;
        const socket = data_folder.sidecar_socket_path(&path_buf, server.data) orelse return;
        std.fs.cwd().deleteFile(socket) catch {};
    }
};

fn dev_watch_loop(
    gpa: std.mem.Allocator,
    timeout: ?*DevTimeout,
    dev: *DevProcesses,
    watcher: *FileWatcher,
) !void {
    const stdout = std.io.getStdOut().writer();

    while (true) {
        if (shutdown_requested.load(.acquire)) return; // Said by `cmd_dev`.

        try dev.server_check();
        try dev.ready_check();

        // Poll in 1s slices so we re-check signals, child liveness,
        // and the optional timeout between waits; in short ones while
        // the handlers are starting.
        const slice_ms: i32 = if (dev.starting == null) 1000 else handlers_poll_ms;
        const poll_ms: i32 = if (timeout) |set| blk: {
            const remaining_ns = set.after_ns -| set.timer.read();
            if (remaining_ns == 0) {
                try stdout.print(
                    "[dev]     timeout reached, shutting down\n",
                    .{},
                );
                return;
            }
            const remaining_ms = remaining_ns / std.time.ns_per_ms;
            break :blk @intCast(@min(remaining_ms, @as(u64, @intCast(slice_ms))));
        } else slice_ms;

        if (!watcher.wait(poll_ms)) continue;

        // The wait can be a second long: a server that died during it
        // is not reloaded into.
        try dev.server_check();
        if (shutdown_requested.load(.acquire)) return;

        dev_reload(gpa, dev) catch |err| switch (err) {
            error.ServerBuildFailed, error.ScanFailed => {
                if (shutdown_requested.load(.acquire)) return;
                try stdout.print("[watch]   build failed — {s}\n", .{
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

/// The newest assertion's record in `site.db.failures`, said: its action,
/// its reference and its text, which says where the assertion is. A file
/// that cannot be read says nothing more than the server's log above.
/// `dev` runs on the project's own data, which the command reads.
fn assertion_say(gpa: std.mem.Allocator, data: []const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const db = data_folder.database_path(arena, data) catch return;
    const path = std.mem.concat(arena, u8, &.{ db, failure_record.file_suffix }) catch return;
    const file = std.fs.cwd().openFile(path, .{}) catch return;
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
    stderr.print("[server]  assertion failed: {}\n" ++
        "           kissly failures {x:0>32}\n", .{
        std.zig.fmtEscapes(header.text()),
        header.reference,
    }) catch {};
}

/// The build the last scan left for `dev`'s server.
fn dev_build() ?server_dev_files.Build {
    return server_dev_files.Build.read(assets_path);
}

/// A save whose compile failed: the handlers that run are of the build
/// before it, and so is their program. The scan has left the new build for
/// the server, which would take no other from a process that starts again.
fn dev_build_restore(build: *const server_dev_files.Build) void {
    const path = build_dir ++ "/" ++ server_dev_files.Build.file_name;
    const cwd = std.fs.cwd();
    const data = build.text();
    const result = if (cwd.writeFile(.{ .sub_path = path ++ ".next", .data = &data }))
        cwd.rename(path ++ ".next", path)
    else |err|
        err;
    result catch |err| command_error.write(stderr, .restart_failed, "the handlers that run " ++
        "cannot start again: {s} was not written\n" ++
        "  = cause: {s}\n" ++
        "  = why: it names the build of the save that failed, and the server takes no other\n" ++
        "  = help: mend the save that failed: the next build writes it again\n", .{
        path, @errorName(err),
    }) catch {};
}

/// A source file changed. Rescan, and sort the change by what it did
/// to the digest of what the server is compiled from, the project file
/// (`dev_build`):
///
/// - the same: only handler bodies changed, which live in the
///   sidecar, what the manifest alone says (a bound function's name, a
///   handler's file), which the server does not read, and the pages' own
///   code, which it reads beside it (`server_dev_files.zig`). Restart the
///   sidecar; Zig's is compiled first.
/// - another: an operation, status, route or prefetch query
///   changed, which are compiled into the server. Compile it, then
///   restart both.
///
/// The scanner is deterministic, so "the same digest" is the whole test.
/// If the scan or the compile fails, nothing is restarted: the server
/// and the sidecar that are running still agree with each other.
///
/// `schema.sql` and the migrations are in the project file by their
/// digests, so a change to one is the second kind: the new server applies
/// the migration as it starts, or refuses to start (`start_or_wait`).
///
/// What was restarted is said once it serves (`DevProcesses.ready_check`).
fn dev_reload(gpa: std.mem.Allocator, dev: *DevProcesses) !void {
    working.restart();
    dev.assets_keep();
    const lock = project_generate(gpa, .{
        .registry_check = false,
        .development = true,
        .build_learned = true,
        .stop = &shutdown_requested,
    }) catch return error.ScanFailed;
    defer lock.release();

    // Under the lock: another command may be writing a build of its own.
    errdefer dev_build_restore(&dev.build);

    const build = dev_build() orelse return error.BuildUnreadable;

    if (dev.build.server == build.server and dev.server != null) {
        // Zig's and Rust's bodies are compiled too: their program, beside a
        // server that stays as it is.
        if (actions_program(gpa)) try server_compile(gpa, .server, .Debug, .baseline);
        dev.build = build;
        try dev.sidecars_restart();
        dev.starting = .{ .timer = try std.time.Timer.start(), .rebuilt = true };
        return;
    }

    try server_compile(gpa, .server, .Debug, .baseline);
    dev.stop();
    dev.build = build;
    try dev.start_or_wait(true);
}

// =============================================================
// The project's .framework
// =============================================================

fn no_project_write() void {
    command_error.write(stderr, .project_missing, "there is no .framework file here or in a " ++
        "folder above, so this is not in a project\n" ++
        "  = help: go to the project's folder, or make a project: `kissly new --ts " ++
        "my-app`\n", .{}) catch {};
}

/// Before a command makes a file: outside a project it makes none.
fn project_there() error{ProjectRefused}!void {
    if (path_exists(project_root.settings_name)) return;
    no_project_write();
    return error.ProjectRefused;
}

/// The project's settings, or null, and why is said.
fn settings_read(allocator: std.mem.Allocator) ?project_settings.Settings {
    const read = project_settings.read(allocator, stderr) catch return null;
    return read orelse {
        no_project_write();
        return null;
    };
}

/// How a version is installed over the one that is there
/// (`src/scripts/install.sh`).
const install_version = "curl -fsSL https://kissly.dev/install | KISSLY_VERSION={s} sh";
const changelog_address = "https://github.com/hireAlanAyala/kissly/blob/main/CHANGELOG.md";

/// This program's version against `expected`.
fn version_order(expected: []const u8) !std.math.Order {
    const ours = comptime std.SemanticVersion.parse(version) catch unreachable;
    return ours.order(try std.SemanticVersion.parse(expected));
}

/// Whether this program is the version of `kissly` the project
/// expects, said on standard error when it is not, or when the project
/// does not say.
fn version_expected(settings: *const project_settings.Settings) bool {
    const expected = settings.values.get(.version) orelse {
        command_error.write(stderr, .version_missing, ".framework does not say which version " ++
            "of Kissly the project is built with\n" ++
            "  = why: another version may read the project otherwise, so each builds only " ++
            "the projects that name it\n" ++
            "  = help: this one is " ++ version ++ ": add the line `version = " ++ version ++
            "`\n", .{}) catch {};
        return false;
    };
    if (std.mem.eql(u8, expected, version)) return true;
    // Read as a version before it stands in a command that is copied: the
    // file may be another person's.
    const order = version_order(expected) catch {
        command_error.write(stderr, .version_other, "`version = {s}` is no version of Kissly\n" ++
            "  --> .framework\n" ++
            "  = help: this one is " ++ version ++ ": write `version = " ++ version ++
            "`\n", .{expected}) catch {};
        return false;
    };
    switch (order) {
        .lt => command_error.write(stderr, .version_other, "the project is built with Kissly " ++
            "{s}, and this is an older one, " ++ version ++ "\n" ++
            "  --> .framework\n" ++
            "  = why: another version may read the project otherwise\n" ++
            "  = help: update this one: `" ++ install_version ++ "`\n", .{
            expected, expected,
        }) catch {},
        .eq, .gt => command_error.write(stderr, .version_other, "the project is built with " ++
            "Kissly {s}, and this is a newer one, " ++ version ++ "\n" ++
            "  --> .framework\n" ++
            "  = why: another version may read the project otherwise\n" ++
            "  = help: to move the project to this one, read what changed since, in " ++
            changelog_address ++ ", and write `version = " ++ version ++ "`. Or go back to " ++
            "{s}: `" ++ install_version ++ "`\n", .{ expected, expected, expected }) catch {},
    }
    return false;
}

/// `body_max` in .framework, as given to the scanner: null when the line
/// is absent (the framework's default). Prints the error and returns
/// null when the value is not a number of bytes in the range.
fn parse_body_max(settings: *const project_settings.Settings) ?struct { value: ?u32 } {
    const text = settings.values.get(.body_max) orelse return .{ .value = null };
    const value = std.fmt.parseInt(u32, text, 10) catch {
        start_error.write(stderr, .setting_invalid, "`body_max = {s}` is not a number of bytes\n" ++
            "  --> .framework\n" ++
            "  = why: it is the most bytes of a request's body, and of the body a route " ++
            "returns: from {d} to {d}\n" ++
            "  = help: correct the line, or leave it out: without it, {d}\n", .{
            text, http.body_max_floor, http.body_max_ceiling, http.body_max,
        }) catch {};
        return null;
    };
    if (value < http.body_max_floor or value > http.body_max_ceiling) {
        start_error.write(stderr, .setting_invalid, "`body_max = {d}` is out of range\n" ++
            "  --> .framework\n" ++
            "  = why: it is the most bytes of a request's body, and of the body a route " ++
            "returns: from {d} to {d}\n" ++
            "  = help: correct the line, or leave it out: without it, {d}\n", .{
            value, http.body_max_floor, http.body_max_ceiling, http.body_max,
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
        else => @compileError("Kissly runs on Linux: on Windows use WSL 2, on a Mac a Linux " ++
            "virtual machine (docs/guide/build-dev-deploy.md, \"On Windows or a Mac\")"),
    };
}

/// The package's package.json as a project has it: what a handler imports
/// is the package's JavaScript, which `node` loads and the build makes
/// (`framework-build.mjs`), and an editor reads the types in its
/// TypeScript. This repository's own tests run the TypeScript.
const package_installed = installed: {
    @setEvalBranchQuota(100_000);
    var text: []const u8 = @embedFile("packages/ts/package.json");
    for ([_][]const u8{ "index", "build" }) |module| {
        const source = "\"./src/" ++ module ++ ".ts\"";
        const at = std.mem.lastIndexOf(u8, text, source).?;
        text = text[0..at] ++ "{ \"types\": " ++ source ++ ", \"default\": \"./js/" ++ module ++
            ".js\" }" ++ text[at + source.len ..];
    }
    break :installed text;
};

/// Embedded package files — written to framework/node/, which package.json
/// names. The binary IS the distribution: no registry, no version skew.
/// The native addon is selected at comptime based on the build target.
/// Every file under packages/ts/src/ that the sidecar or codegen loads
/// must be listed: `zig build tidy` fails for one that is not.
const package_files = .{
    .{ package_dir ++ "/package.json", package_installed },
    .{ package_dir ++ "/src/index.ts", @embedFile("packages/ts/src/index.ts") },
    .{ package_dir ++ "/src/types.ts", @embedFile("packages/ts/src/types.ts") },
    .{ package_dir ++ "/src/serde.ts", @embedFile("packages/ts/src/serde.ts") },
    .{ package_dir ++ "/src/rows.ts", @embedFile("packages/ts/src/rows.ts") },
    .{ package_dir ++ "/src/routing.ts", @embedFile("packages/ts/src/routing.ts") },
    .{ package_dir ++ "/src/worker.ts", @embedFile("packages/ts/src/worker.ts") },
    .{
        package_dir ++ "/src/worker_slot.ts",
        @embedFile("packages/ts/src/worker_slot.ts"),
    },
    .{
        package_dir ++ "/src/worker_host.ts",
        @embedFile("packages/ts/src/worker_host.ts"),
    },
    .{
        package_dir ++ "/src/action.ts",
        @embedFile("packages/ts/src/action.ts"),
    },
    .{
        package_dir ++ "/src/route_request.ts",
        @embedFile("packages/ts/src/route_request.ts"),
    },
    .{
        package_dir ++ "/src/prefetch_capture.ts",
        @embedFile("packages/ts/src/prefetch_capture.ts"),
    },
    .{
        package_dir ++ "/src/synchronous.ts",
        @embedFile("packages/ts/src/synchronous.ts"),
    },
    .{ package_dir ++ "/src/answer.ts", @embedFile("packages/ts/src/answer.ts") },
    .{ package_dir ++ "/src/failure.ts", @embedFile("packages/ts/src/failure.ts") },
    .{ package_dir ++ "/src/left.ts", @embedFile("packages/ts/src/left.ts") },
    .{ package_dir ++ "/src/place.ts", @embedFile("packages/ts/src/place.ts") },
    .{ package_dir ++ "/src/pack.ts", @embedFile("packages/ts/src/pack.ts") },
    .{ package_dir ++ "/src/packs.ts", @embedFile("packages/ts/src/packs.ts") },
    .{ package_dir ++ "/src/items.ts", @embedFile("packages/ts/src/items.ts") },
    .{ package_dir ++ "/src/build.ts", @embedFile("packages/ts/src/build.ts") },
    .{ package_dir ++ "/src/random.ts", @embedFile("packages/ts/src/random.ts") },
    .{ package_dir ++ "/src/ambient.ts", @embedFile("packages/ts/src/ambient.ts") },
    .{ package_dir ++ "/src/locale.ts", @embedFile("packages/ts/src/locale.ts") },
    .{ package_dir ++ "/src/json_stop.ts", @embedFile("packages/ts/src/json_stop.ts") },
    .{
        package_dir ++ "/src/arguments.ts",
        @embedFile("packages/ts/src/arguments.ts"),
    },
    .{ package_dir ++ "/src/assert.ts", @embedFile("packages/ts/src/assert.ts") },
    .{ package_dir ++ "/src/sidecar.ts", @embedFile("packages/ts/src/sidecar.ts") },
    .{ package_dir ++ "/src/dispatch.ts", @embedFile("packages/ts/src/dispatch.ts") },
    .{ package_dir ++ "/src/replay.ts", @embedFile("packages/ts/src/replay.ts") },
    .{
        package_dir ++ "/src/load_failure.ts",
        @embedFile("packages/ts/src/load_failure.ts"),
    },
    .{
        package_dir ++ "/src/fingerprint.ts",
        @embedFile("packages/ts/src/fingerprint.ts"),
    },
    .{
        package_dir ++ "/src/shm_client.ts",
        @embedFile("packages/ts/src/shm_client.ts"),
    },
    .{
        package_dir ++ "/src/shm_layout.ts",
        @embedFile("packages/ts/src/shm_layout.ts"),
    },
    .{ package_dir ++ "/src/codegen.ts", @embedFile("packages/ts/src/codegen.ts") },
    .{ package_dir ++ "/src/compile.ts", @embedFile("packages/ts/src/compile.ts") },
    .{ package_dir ++ "/src/compiled.ts", @embedFile("packages/ts/src/compiled.ts") },
    .{
        package_dir ++ "/src/protocol_generated.ts",
        @embedFile("packages/ts/src/protocol_generated.ts"),
    },
    .{
        package_dir ++ "/src/bin/framework-sidecar.ts",
        @embedFile("packages/ts/src/bin/framework-sidecar.ts"),
    },
    .{
        package_dir ++ "/src/bin/framework-replay.ts",
        @embedFile("packages/ts/src/bin/framework-replay.ts"),
    },
    .{
        package_dir ++ "/src/bin/framework-worker-run.ts",
        @embedFile("packages/ts/src/bin/framework-worker-run.ts"),
    },
    .{ package_dir ++ "/src/worker_clock.ts", @embedFile("packages/ts/src/worker_clock.ts") },
    .{ package_dir ++ "/src/worker_run.ts", @embedFile("packages/ts/src/worker_run.ts") },
    .{
        package_dir ++ "/src/bin/framework-build.mjs",
        @embedFile("packages/ts/src/bin/framework-build.mjs"),
    },
    .{
        package_dir ++ "/src/bin/framework-codegen.ts",
        @embedFile("packages/ts/src/bin/framework-codegen.ts"),
    },
    .{
        package_dir ++ "/native/shm.node",
        @embedFile("packages/ts/native/dist/" ++ native_platform() ++ "/shm.node"),
    },
};

/// Write the embedded package to `package_dir`: always, as it takes under
/// a millisecond and the package is then this program's.
fn ensure_package() error{ProjectRefused}!void {
    package_write() catch |err| {
        command_error.write(stderr, .folder_not_writable, "the framework's package could not be " ++
            "written\n" ++
            "  --> " ++ package_dir ++ "\n" ++
            "  = cause: {s}\n" ++
            "  = help: framework/ may belong to another user, from a build as root or in a " ++
            "container: `ls -ld framework` says whose it is\n", .{folder_error(err)}) catch {};
        return error.ProjectRefused;
    };
}

fn package_write() !void {
    const cwd = std.fs.cwd();
    try cwd.makePath(package_dir ++ "/src/bin");
    try cwd.makePath(package_dir ++ "/native");

    // Write all embedded files, each to a file of its own renamed over
    // the old one: a running sidecar (`dev`'s, beside a `replay`) has
    // the native addon mapped, and a file truncated and written in
    // place under a mapping kills it (SIGBUS). A rename leaves the
    // mapped file whole until its last user is gone.
    inline for (package_files) |entry| {
        var atomic = try cwd.atomicFile(entry[0], .{});
        defer atomic.deinit();

        try atomic.file.writeAll(entry[1]);
        try atomic.finish();
    }
}

/// The guide's pages, written to a project's framework/guide/. Every page
/// of docs/guide/ must be listed: `zig build tidy` fails for one that is
/// not, and the compiler for one that is gone.
const guide_pages = pages: {
    const names = [_][]const u8{
        "action-order.md",
        "actions.md",
        "after-a-write.md",
        "assets.md",
        "benchmark.md",
        "build-dev-deploy.md",
        "build-errors.md",
        "changing-a-live-site.md",
        "cron.md",
        "failures.md",
        "files.md",
        "forms.md",
        "level-choosing.md",
        "level-floor.md",
        "level-going-up.md",
        "level-growing.md",
        "level-serious.md",
        "live-partial-updates.md",
        "on-the-internet.md",
        "outside-services.md",
        "pagination.md",
        "plugins.md",
        "reference-cli.md",
        "reference-limits.md",
        "rules.md",
        "scaling.md",
        "seems-impossible.md",
        "sessions.md",
        "sign-in-with-a-code.md",
        "start.md",
        "testing-check.md",
        "testing-errors.md",
        "testing-kept-rows.md",
        "testing-pages.md",
        "testing-repl.md",
        "testing-workers-and-time.md",
        "testing.md",
        "time.md",
        "update-one-part.md",
        "workers.md",
        "your-first-app.md",
        "zig.md",
    };
    var pages: [names.len]project_guide.Page = undefined;
    for (names, &pages) |name, *page| {
        page.* = .{ .name = name, .text = @embedFile("docs/guide/" ++ name) };
    }
    break :pages pages;
};

/// Have this version's guide in the project (`project_guide.zig`).
fn ensure_guide(project: std.fs.Dir) error{ProjectRefused}!void {
    project_guide.write(project, &guide_pages) catch |err| {
        command_error.write(stderr, .folder_not_writable, "the guide could not be written\n" ++
            "  --> " ++
            project_guide.guide_dir ++
            "\n" ++
            "  = cause: {s}\n" ++
            "  = help: framework/ may belong to another user, from a build as root or in a " ++
            "container: `ls -ld framework` says whose it is\n", .{folder_error(err)}) catch {};
        return error.ProjectRefused;
    };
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
    // The terminal's window was closed: what was started ends too. One
    // started to outlive its terminal (`nohup`) ignores it, and goes on.
    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.HUP, null, &before);
    if (before.handler.handler == std.posix.SIG.IGN) return;
    std.posix.sigaction(std.posix.SIG.HUP, &act, null);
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
/// Its plugins, each folder but their tests, which are not built.
const watch_plugins = plugins_dir;
/// The project's tables (`src/annotation_migrations.zig`), as well.
const watch_migrations = annotation_migrations.migrations_dir;
const watch_schema = annotation_migrations.schema_name;

const FileWatcher = struct {
    inotify_fd: if (builtin.os.tag == .linux) i32 else void,
    /// The project's directory itself: watched for `assets`, `plugins`,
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

    /// Watch every directory of the source tree, of `plugins/` and of
    /// `assets/` as they are now. Asked again whenever a directory comes or goes: a
    /// watch of a directory already watched is the same watch.
    fn watch_trees(self: *FileWatcher, first: bool) !void {
        if (builtin.os.tag != .linux) return;
        add_watches_recursive(self.inotify_fd, self.gpa, self.path) catch |err| {
            // The source directory is there when `dev` starts.
            if (first) return err;
        };
        for ([_][]const u8{ watch_plugins, watch_assets, watch_migrations }) |tree| {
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
                    const watched = std.mem.eql(u8, name, watch_plugins) or
                        std.mem.eql(u8, name, watch_assets) or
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
        // `check` plays them, and the build reads none of them.
        if (std.mem.eql(u8, root, watch_plugins) and check_folders.in_tests(entry.path)) continue;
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

/// The latest change of the source tree, of the plugins and of the
/// project's tables.
fn project_mtime(path: []const u8) !i128 {
    return @max(
        try get_dir_mtime(path),
        get_dir_mtime(watch_plugins) catch 0,
        get_dir_mtime(watch_migrations) catch 0,
        get_file_mtime(watch_schema),
    );
}

/// Get mtime of a single file (0 if not found).
fn get_file_mtime(path: []const u8) i128 {
    const file = std.fs.cwd().openFile(path, .{}) catch return 0;
    defer file.close();

    const stat = file.stat() catch return 0;
    return stat.mtime;
}
