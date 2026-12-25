//! The commands of the `tiger-web` CLI (`cli.zig`) and the flags each
//! takes: the structs `stdx.flags` parses the command line into, the
//! text `--help` prints, and the names of the server's commands the
//! CLI passes on. In a file of their own so that the reference page of
//! the command line (`reference.zig`, written to
//! docs/guide/reference-cli.md) is made from these definitions and not
//! from a copy of them.

const toolchain = @import("toolchain.zig");

pub const CLIArgs = union(enum) {
    new: NewArgs,
    build: BuildArgs,
    dev: DevArgs,

    pub const help =
        \\Usage:
        \\  tiger-web new --ts <name>                      Scaffold a TypeScript project
        \\  tiger-web build [--check] [--cpu=native] <path>
        \\                                                 Scan, generate, compile the server
        \\  tiger-web dev [--port=N] [--timeout=N] <path>  Build + server + sidecar + watch + reload
        \\
        \\  In a project that has been built, the commands of its server
        \\  (tigerweb/bin/tiger-web), which this program passes on to it:
        \\  tiger-web start | trace | schema | failures | replay | benchmark
        \\                                                 [their own arguments]
        \\  `failures` and `replay` only read: with no build, they go to the server
        \\  `dev` runs. `replay` runs the handlers with the TypeScript SDK's command
        \\  unless given --handlers=<command>.
        \\
    ;
};

pub const NewArgs = struct {
    ts: bool = false,
    // go: bool = false,  // future
    // py: bool = false,  // future
    /// Positional: project name
    @"--": void,
    name: []const u8,
};

pub const BuildArgs = struct {
    /// Fail if the build would add to the operation registry
    /// (tigerweb/operations.json). For CI: the registry assigns the numbers
    /// stored in the write-ahead log, so a change to it must arrive as a
    /// committed, reviewed diff.
    check: bool = false,
    /// The CPU the server is compiled for. `baseline`: every machine of
    /// this architecture runs it. `native`: this machine's CPU, for a
    /// server built where it runs.
    cpu: toolchain.Cpu = .baseline,
    /// Positional: handler source path
    @"--": void,
    path: []const u8,
};

pub const DevArgs = struct {
    /// Server port (0 = random).
    port: u16 = 0,
    /// Exit after this many seconds (for CI/testing). 0 = run forever.
    timeout: u32 = 0,
    /// Positional: handler source path
    @"--": void,
    path: []const u8,
};

/// The commands of a project's server (`src/main.zig`, `CLIArgs`).
pub const server_commands = [_][]const u8{
    "start",
    "trace",
    "schema",
    "failures",
    "replay",
    "benchmark",
};

/// The commands that are the same from either of the project's servers:
/// they read, or delete, files a server left. A project that has only
/// been run with `dev` has only the Debug one. The others run or measure
/// as the server that ships, and take only that one.
pub const server_commands_either = [_][]const u8{ "schema", "failures", "replay" };
