//! The commands of the `kissly` CLI (`cli.zig`) and the flags each
//! takes: the structs `stdx.flags` parses the command line into and the
//! text `kissly <command> --help` prints. In a file of their own so
//! that the reference page of the command line (`reference.zig`, written
//! to docs/guide/reference-cli.md) is made from these definitions and not
//! from a copy of them. The order each help is in: `server_arguments.zig`.

const std = @import("std");

const commands = @import("commands.zig");
const server_arguments = @import("server_arguments.zig");
const toolchain = @import("toolchain.zig");

pub const CLIArgs = union(enum) {
    new: NewArgs,
    build: BuildArgs,
    dev: DevArgs,
    check: CheckArgs,
    repl: ReplArgs,
    benchmark: BenchmarkArgs,

    /// Every command there is to type, the server's too.
    pub const help = commands.main_help(std.meta.fieldNames(CLIArgs) ++ server_commands);
};

pub const NewArgs = struct {
    /// The languages a project can be made in, the recommended one first.
    /// The help below, the guide's page of the command line and the error
    /// for a language not given are made from this list: a new language is
    /// a row here, its flag below, and its files in cli.zig (`templates`).
    pub const languages = [_]Language{
        .{ .flag = "ts", .about = "The language of its actions: TypeScript" },
        .{
            .flag = "zig",
            .about = "Or Zig: working, not official (framework/guide/zig.md)",
            .guide = "zig.md",
        },
        .{ .flag = "rust", .about = "Or Rust: working, not official (needs cargo)" },
    };

    pub const Language = struct {
        /// Its flag, which is the name of a field below and of its files.
        flag: []const u8,
        about: []const u8,
        /// The page of the guide to read after start.md.
        guide: ?[]const u8 = null,
    };

    /// "`--ts`, `--zig`".
    pub const languages_named = blk: {
        var text: []const u8 = "";
        for (languages, 0..) |language, index| {
            text = text ++ (if (index > 0) ", " else "") ++ "`--" ++ language.flag ++ "`";
        }
        break :blk text;
    };

    const help_usage = blk: {
        var text: []const u8 = "";
        for (languages) |language| text = text ++ "  kissly new --" ++ language.flag ++ " <name>\n";
        break :blk text;
    };

    const help_languages = blk: {
        var text: []const u8 = "";
        for (languages) |language| {
            // Its flag in the twenty bytes every help gives one.
            const gap = " " ** (20 - "--".len - language.flag.len);
            text = text ++ "  --" ++ language.flag ++ gap ++ language.about ++ "\n";
        }
        break :blk text;
    };

    pub const help =
        \\kissly new: make a project
        \\
        \\Usage:
        \\
    ++ help_usage ++
        \\
        \\Example:
        \\  kissly new --ts my-app
        \\
        \\Always given:
        \\
    ++ help_languages ++
        \\  <name>              The folder to make, and the project's name
        \\
        \\The files are the project's own from then on: nothing writes them again.
        \\
        \\Exit 0: made. 1: refused, and nothing was made.
        \\Guide: framework/guide/start.md, in the project
        \\
    ;

    ts: bool = false,
    zig: bool = false,
    rust: bool = false,
    /// Positional: project name
    @"--": void,
    name: []const u8,
};

pub const BuildArgs = struct {
    pub const help =
        \\kissly build: build the server you ship, framework/bin/server
        \\
        \\Usage:
        \\  kissly build [options]
        \\
        \\Example:
        \\  kissly build
        \\
        \\Options:
        \\  --locked            Refuse to build when operations.json would change: it
        \\                      keeps each action's number, which is in the saved data.
        \\                      For CI, so that a new number is read before it is used
        \\  --cpu=<kind>        baseline: runs on every machine of this one's kind.
        \\                      native: made for this machine's processor, for a server
        \\                      built where it runs (baseline)
        \\
        \\Exit 0: built. 1: refused, and why is said. The server built before is left.
        \\Guide: framework/guide/build-dev-deploy.md
        \\
    ;

    /// Refuse when the build would add to the operation registry
    /// (operations.json). For CI: the registry assigns the numbers
    /// stored in the write-ahead log, so a change to it must arrive as a
    /// committed, reviewed diff.
    locked: bool = false,
    /// The CPU the server is compiled for. `baseline`: every machine of
    /// this architecture runs it. `native`: this machine's CPU, for a
    /// server built where it runs.
    cpu: toolchain.Cpu = .baseline,
};

pub const DevArgs = struct {
    pub const help =
        \\kissly dev: run the project while you write it: it builds at each save
        \\
        \\Usage:
        \\  kissly dev [options]
        \\
        \\Example:
        \\  kissly dev --port=3000
        \\
        \\Options:
        \\  --port=<n>          The port (a free one, which is said)
        \\  --address=<ip>      Where it listens (127.0.0.1, which only this machine
        \\                      reaches). For a phone on your network, or in a
        \\                      container: 0.0.0.0
        \\  --timeout=<n>       Stop after so many seconds (0: never)
        \\  --run=<names>       Only for data that was put back as a trial: the
        \\                      crons and workers to run, as `start --run`
        \\
        \\Its data is there to be thrown away: `kissly reset` deletes it.
        \\
        \\Exit 0: it was stopped, or its time was over. 1: refused, or its server ended,
        \\and why is said.
        \\Guide: framework/guide/build-dev-deploy.md
        \\
    ;

    /// As `start`'s (`start_address.zig`).
    address: ?[]const u8 = null,
    /// Server port (0 = random).
    port: u16 = 0,
    /// Exit after this many seconds (for CI/testing). 0 = run forever.
    timeout: u32 = 0,
    /// The crons and workers the server runs, of data that was put back
    /// as a trial: given on to it as `start --run`.
    run: ?[]const u8 = null,
};

pub const CheckArgs = struct {
    /// What the guide leans on (`docs/guide/testing.md` and the pages
    /// beside it): the order of a run, where each kind of line goes, the
    /// exit codes and the line for CI are said here and on no page.
    pub const help =
        \\kissly check: test the project: its tests, then requests of its own
        \\
        \\Usage:
        \\  kissly check [tests/<name>.test ...]
        \\  kissly check --keep=tests/kept/<NNNN>_<name>.sql tests/<name>.test
        \\
        \\Example:
        \\  kissly check
        \\
        \\With no test named, in this order:
        \\  every test of tests/*.test
        \\  audit.txt: the project's rules, and what reached each. Commit it
        \\  workers.txt: what each worker's own code did, its service failing. Commit it
        \\  the tests it found before, that you have not kept
        \\      (framework/check/found/: keep one with mv to tests/)
        \\  6,400 requests of its own. A mistake is kept as a test
        \\  the tests of your functions (unit_tests in .framework): 5 minutes
        \\The four in the middle only when every test passed. With tests named, only
        \\those are played, on data made for them, and the two files are left alone.
        \\
        \\Options:
        \\  --keep=<file>       With one test named that passed: write the rows it left,
        \\                      for a test to begin from (`from kept/<NNNN>_<name>.sql`).
        \\                      NNNN is the newest migration's number. Never over a
        \\                      file that is there, nor while a worker still runs
        \\
        \\Results, failures and notes on tests: standard output. A refused test, and what
        \\is said of the two files: standard error, with a last line of `check passed`,
        \\`check failed` or `check refused`. A refused test does not stop the others. The
        \\same code and tests give the same results. kissly dev shows what actions print.
        \\
        \\In CI:
        \\  kissly check && git diff --exit-code audit.txt workers.txt
        \\
        \\Exit 0: every test passed, of both kinds, and no request of its own went wrong.
        \\     1: a test or a request of its own failed, the build refused the project,
        \\        a worker does not stop or sends a new idempotency key at each try,
        \\        or audit.txt waits for you: grep "NOT ACCEPTED" audit.txt
        \\     2: a test was refused (error[...]), or there is none.
        \\Guide: framework/guide/testing.md
        \\
    ;

    /// Where the rows the one test named left are written
    /// (`check_kept.zig`): read by `cli.zig` (`check_arguments`).
    keep: ?[]const u8 = null,
    @"--": void,
    /// The tests to play, any number of them: read by `cli.zig`
    /// (`check_arguments`), as `stdx.flags` has no list.
    tests: ?[]const u8 = null,
};

pub const ReplArgs = struct {
    /// What the guide leans on (`docs/guide/testing-repl.md`): what is
    /// printed, the exit codes and what is not built are said here.
    pub const help =
        \\kissly repl: play steps one by one, and see what each action was given
        \\
        \\Usage:
        \\  kissly repl empty < <steps>
        \\  kissly repl tests/<name>.test < <steps>
        \\
        \\Example:
        \\  kissly repl empty < steps.txt
        \\
        \\Always given:
        \\  empty               Begin as a test does: the database as the migrations make
        \\                      it, at 2026-01-01 00:00 UTC or a first step `at ...`. A
        \\                      first line `from kept/...` begins from kept rows
        \\  tests/<name>.test   Play that test's steps first, then standard input's
        \\
        \\The steps are a test's (framework/guide/testing.md), played by what plays a
        \\test, on one server. Under a step its `->`, `given`, `shows`, `hides` and rows
        \\may be left out: what is written is held to the step, what is not is printed.
        \\`expect SELECT ...` with nothing under it prints its rows. After each step:
        \\the rows each query of its prefetch read, its status, the writes it made,
        \\the workers it asked for, the page's first line, and the workers that run.
        \\A write is a statement that ran, not a row that changed. No worker's code
        \\runs: `<worker> $id ends ...` says how one ends.
        \\
        \\Lines that begin `->` or `given` are a test's: typed back under their step
        \\they hold, and they are printed whole. When every step held, the last lines
        \\say what `kissly check` would still fail the steps for as a test: a worker's
        \\end with no `given`, a worker that still runs.
        \\
        \\Standard input is a pipe or a file, read to its end first: there is no prompt
        \\yet. A step on a page (`opens`, `clicks`, `types`, `sees`) is not played yet.
        \\It stops at the first line it cannot play. The same steps and code print the
        \\same output. What your actions print is not shown: kissly dev shows it. At
        \\most 1,000 steps, a test's too; 80 lines printed under a step and 20,000 in
        \\all, past which a step's own line and its status are printed alone.
        \\
        \\Exit 0: every step was played, and all that was expected held.
        \\     1: something expected did not hold, or an action gave no status.
        \\     2: refused (error[...]): a line, a worker's end, or the command.
        \\Guide: framework/guide/testing-repl.md
        \\
    ;

    @"--": void,
    /// `empty`, or a test's file: read by `cli.zig` (`repl_arguments`).
    start: []const u8,
};

pub const BenchmarkArgs = struct {
    /// What the guide leans on (`docs/guide/benchmark.md`): the verdicts
    /// and what each needs are said there, the exit codes here.
    pub const help =
        \\kissly benchmark: time each action under a program of yours
        \\
        \\Usage:
        \\  kissly benchmark --against=<commit | none> --rows=<backup file | none>
        \\                   --rounds=<n> [--slower=<percent>] -- <program>
        \\
        \\Example, the first time, and then against a commit:
        \\  kissly benchmark --against=none --rows=none --rounds=3 -- node load.js
        \\  kissly benchmark --against=9c5345c7 --rows=shop.backup --rounds=5
        \\                   --slower=10% -- node load.js
        \\
        \\Always given:
        \\  --against=<commit>  The earlier version this folder is held against: a
        \\                      commit of this folder, built beside it. none: this
        \\                      version alone
        \\  --rows=<file>       The rows it runs on: a file `kissly backup` made,
        \\                      copied for each round. none: empty tables
        \\  --rounds=<n>        How often the program is run for each version, 1 to
        \\                      100. 5 say SLOWER or faster; 3 only when the two are
        \\                      far apart; 2 never
        \\  -- <program>        Sends the requests, and ends. In its environment:
        \\                      ADDRESS (127.0.0.1:<port>) and DATABASE (the copy's
        \\                      file, to read an id or a sign-in code from)
        \\
        \\Options:
        \\  --slower=<percent>  End with 1 when an action is slower by more than this
        \\                      share of its earlier time, as 10%
        \\
        \\The server runs on a copy, as a trial: no cron and no worker runs, nothing
        \\is sent outside, your data is not written, and the copy is deleted after.
        \\An action's time is the server's own, from taking the request up to its
        \\answer. A verdict takes 1,000 requests of the action in each round.
        \\
        \\Exit 0: said, and nothing is slower than --slower.
        \\Exit 1: an action is slower than --slower.
        \\Exit 2: refused, or an action with enough requests was not judged (`cannot
        \\        say`), or its rounds are further apart than --slower: in a script,
        \\        not a pass.
        \\Guide: framework/guide/benchmark.md
        \\
    ;

    /// A commit of the project's repository, or `none`: read by `cli.zig`
    /// (`benchmark_command.arguments_read`), as the program after `--` is
    /// any number of words and `stdx.flags` has no list.
    against: []const u8,
    /// A backup's file, or `none`.
    rows: []const u8,
    rounds: u32,
    /// A share of the earlier time, as `10%`.
    slower: ?[]const u8 = null,
    @"--": void,
    /// The program that sends the requests, and its own arguments.
    program: []const u8,
};

/// The commands of a project's server, which the CLI passes on to it.
pub const server_commands = std.meta.fieldNames(server_arguments.Command);

/// The commands that are the same from either of the project's servers:
/// they read, copy or delete files a server left, or ask one that runs
/// (`trace`). A project that has only been run with `dev` has only the
/// Debug one. The others run or measure as the server that ships, and take
/// only that one.
pub const server_commands_either = [_][]const u8{
    "reset", "backup", "restore", "failures", "replay", "trace",
};
