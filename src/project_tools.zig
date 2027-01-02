//! Whether this machine and this folder have what runs a TypeScript
//! project's handlers, asked before anything is built: node, new enough,
//! and the project's packages. Without the check a missing one shows as a
//! stack of node's own files, or as a syntax error in the SDK. And whether
//! it has what compiles a project's actions in Rust (`rust_check`).

const std = @import("std");
const product = @import("product.zig");
const command_error = @import("command_error.zig");
const assert = std.debug.assert;

/// The oldest node the SDK runs on: `engines` in packages/ts/package.json,
/// held to it where that file is carried (`cli.zig`, `package_files`).
pub const node_major_min = 22;

/// The oldest Rust the SDK compiles with, 1.`minor`: `rust-version` in
/// packages/rust/sdk/Cargo.toml, held to it by a test below.
const rust_minor_min = 97;

pub const Missing = union(enum) {
    /// No `cargo`, or no `rustc`, on the PATH: which.
    rust: []const u8,
    /// The version of `rustc --version`, older than `rust_minor_min`.
    rust_old: []const u8,
    /// No `node` on the PATH.
    node,
    /// `node --version`, older than `node_major_min`.
    node_old: []const u8,
    /// No `npm` on the PATH.
    npm,
    /// `npm install` ended with this code, and has said why.
    install_failed: u32,
    /// npm did what package.json says, and tsx, which loads TypeScript, or
    /// esbuild, which tsx runs on, is in no node_modules here or above.
    packages,
    /// package.json does not name the framework's package.
    package_unnamed,
};

/// How package.json names the framework's package, which `kissly`
/// writes there (`cli.zig`, `package_dir`).
const package_named = "\"file:framework/node\"";

/// What is missing for the project of the current directory; null when
/// nothing is, or when it is no node project (another language's). What
/// cannot be told is let through: what runs next says it.
pub fn check(arena: std.mem.Allocator) !?Missing {
    std.fs.cwd().access("package.json", .{}) catch return null;
    if (try node_check(arena, null)) |missing| return switch (missing) {
        .none => .node,
        .old => |version| .{ .node_old = version },
    };

    const package = try std.fs.cwd().readFileAlloc(arena, "package.json", package_size_max);
    if (std.mem.indexOf(u8, package, package_named) == null) return .package_unnamed;
    return null;
}

const package_size_max = 1024 * 1024;

/// What is missing to compile a project's actions in Rust; null when
/// nothing is. As `node_check`: what cannot be told is let through, and
/// what runs next says it.
pub fn rust_check(arena: std.mem.Allocator) !?Missing {
    for ([_][]const u8{ "cargo", "rustc" }) |program| {
        const said = program_version(arena, program, null, version_wait_ms) catch |err| {
            switch (err) {
                error.FileNotFound => return .{ .rust = program },
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            }
        };
        // The compiler's is the one that counts.
        if (!std.mem.eql(u8, program, "rustc")) continue;
        if (rust_old(said)) |version| return .{ .rust_old = version };
    }
    return null;
}

/// The version in "rustc 1.90.0 (1159e78c4 2025-09-14)" when it is too
/// old. A text of another shape is not judged.
fn rust_old(said: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, said, ' ');
    if (!std.mem.eql(u8, parts.first(), "rustc")) return null;
    const version = parts.next() orelse return null;
    var numbers = std.mem.splitScalar(u8, version, '.');
    const major = std.fmt.parseInt(u32, numbers.first(), 10) catch return null;
    const minor = std.fmt.parseInt(u32, numbers.next() orelse return null, 10) catch return null;
    if (major != 1 or minor >= rust_minor_min) return null;
    return version;
}

pub const NodeMissing = union(enum) {
    none,
    /// Its `--version`.
    old: []const u8,
};

/// Whether the `node` on the PATH can run the handlers; null when it can.
/// `environment`: what it is started with, null for this process's own.
/// Asked by the build, and by a server that starts: the machine it runs
/// on is often another than the one that built it. What cannot be told is
/// let through: what runs next says it.
pub fn node_check(
    arena: std.mem.Allocator,
    environment: ?*const std.process.EnvMap,
) !?NodeMissing {
    const version = program_version(arena, "node", environment, version_wait_ms) catch |err| {
        switch (err) {
            error.FileNotFound => return .none,
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        }
    };
    if (node_old(version)) return .{ .old = version };
    return null;
}

/// How long `node --version`, or Rust's, may take. It bounds a build's or a
/// start's wait for a `node` that is a program of somebody's own, and
/// hangs: a start said nothing then, and never ended. Node answers in
/// 0.05 s, or a second from a cold disk on a small machine. One that takes
/// longer is not judged, and what comes of it is said where it is run.
const version_wait_ms = 5_000;

/// The first line `<program> --version` writes. It is ended then: nothing
/// more is asked of it, and what it started may hold its output open.
fn program_version(
    arena: std.mem.Allocator,
    program: []const u8,
    environment: ?*const std.process.EnvMap,
    wait_ms: u32,
) ![]const u8 {
    var child = std.process.Child.init(&.{ program, "--version" }, arena);
    child.env_map = environment;
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Ignore;
    try child.spawn();
    child.waitForSpawn() catch |err| {
        // `Child.wait` does not reap one whose exec failed.
        _ = std.posix.waitpid(child.id, 0);
        child.stdout.?.close();
        return err;
    };
    defer {
        std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
        _ = child.wait() catch {};
    }

    const output = child.stdout.?;
    var buffer: [64]u8 = undefined; // "v22.19.0", and room for another's.
    var size: usize = 0;
    var timer = try std.time.Timer.start();
    while (size < buffer.len) {
        const elapsed_ms = timer.read() / std.time.ns_per_ms;
        if (elapsed_ms >= wait_ms) return error.Timeout;
        var polled = [_]std.posix.pollfd{
            .{ .fd = output.handle, .events = std.posix.POLL.IN, .revents = 0 },
        };
        if (try std.posix.poll(&polled, @intCast(wait_ms - elapsed_ms)) == 0) continue;
        const count = try output.read(buffer[size..]);
        if (count == 0) break;
        size += count;
        if (std.mem.indexOfScalar(u8, buffer[0..size], '\n') != null) break;
    }
    const end = std.mem.indexOfScalar(u8, buffer[0..size], '\n') orelse size;
    return arena.dupe(u8, std.mem.trim(u8, buffer[0..end], " \r"));
}

test "program_version: its first line, and a program that never says one is not waited for" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const arena = arena_state.allocator();
    const folder = try tmp.dir.realpathAlloc(arena, ".");
    const cases = [_]struct { []const u8, anyerror![]const u8 }{
        .{ "echo v18.19.1", "v18.19.1" },
        // What it started holds its output open.
        .{ "sleep 60 & echo v22.0.0; wait", "v22.0.0" },
        .{ "exit 3", "" },
        .{ "exec sleep 60", error.Timeout },
    };
    for (cases, 0..) |case, index| {
        const script, const expected = case;
        const name = try std.fmt.allocPrint(arena, "node-{d}", .{index});
        const text = try std.fmt.allocPrint(arena, "#!/bin/sh\n{s}\n", .{script});
        try tmp.dir.writeFile(.{ .sub_path = name, .data = text, .flags = .{ .mode = 0o755 } });
        const path = try std.fs.path.join(arena, &.{ folder, name });
        // Long enough for a shell on a busy machine, but for the last.
        const wait_ms: u32 = if (std.meta.isError(expected)) 100 else 20_000;
        const actual = program_version(arena, path, null, wait_ms);
        if (expected) |line| {
            try std.testing.expectEqualStrings(line, try actual);
        } else |err| try std.testing.expectError(err, actual);
    }
    const gone = try std.fs.path.join(arena, &.{ folder, "gone" });
    try std.testing.expectError(error.FileNotFound, program_version(arena, gone, null, 20_000));
}

/// Whether npm has to install the project's packages: it never did, or
/// package.json or the lockfile was written since. npm writes
/// `node_modules/.package-lock.json` last, at each install.
pub fn install_needed(arena: std.mem.Allocator) !bool {
    const cwd = std.fs.cwd();
    const package = cwd.statFile("package.json") catch return false;
    const installed = cwd.statFile("node_modules/.package-lock.json") catch return true;
    if (package.mtime > installed.mtime) return true;
    if (cwd.statFile("package-lock.json")) |lock| {
        if (lock.mtime > installed.mtime) return true;
    } else |_| {}
    return try missing_of_packages(arena);
}

/// Install them, as the lockfile pins them: `npm install`. Why it failed it
/// says on standard error; how many packages it added is nobody's question.
/// `--prefer-offline`: what npm has in its cache is not asked for again.
pub fn install(arena: std.mem.Allocator, environment: *const std.process.EnvMap) !?Missing {
    var child = std.process.Child.init(&.{
        "npm", "install", "--prefer-offline", "--no-audit", "--no-fund",
    }, arena);
    child.env_map = environment;
    child.stdout_behavior = .Ignore;
    const term = child.spawnAndWait() catch |err| switch (err) {
        error.FileNotFound => return .npm,
        else => return err,
    };
    const code: u32 = if (term == .Exited) term.Exited else 1;
    if (code != 0) return .{ .install_failed = code };
    if (try missing_of_packages(arena)) return .packages;
    return null;
}

fn missing_of_packages(arena: std.mem.Allocator) !bool {
    const directory = std.fs.cwd().realpathAlloc(arena, ".") catch return false;
    for ([_][]const u8{ "tsx", "esbuild", product.package }) |name| {
        if (package_missing(directory, name)) return true;
    }
    return false;
}

/// "v22.19.0". A text of another shape is not judged.
fn node_old(version: []const u8) bool {
    if (version.len < 2 or version[0] != 'v') return false;
    var numbers = std.mem.splitScalar(u8, version[1..], '.');
    const major = std.fmt.parseInt(u32, numbers.first(), 10) catch return false;
    return major < node_major_min;
}

/// Looked for as node does: here, then in each folder above.
pub fn package_missing(directory: []const u8, name: []const u8) bool {
    assert(std.fs.path.isAbsolute(directory));
    var current: ?[]const u8 = directory;
    while (current) |path| : (current = std.fs.path.dirname(path)) {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const file = std.fmt.bufPrint(&buffer, "{s}/node_modules/{s}/package.json", .{
            if (path.len == 1) "" else path, name,
        }) catch continue;
        std.fs.cwd().access(file, .{}) catch continue;
        return false;
    }
    return true;
}

pub fn write(writer: anytype, missing: Missing) !void {
    switch (missing) {
        .rust => |program| try command_error.write(writer, .rust_missing, "there is no `{s}` " ++
            "here to compile the project's actions with\n" ++
            "  = why: a Rust project's actions are compiled by Rust's own compiler, which " ++
            "`kissly` does not bring\n" ++
            "  = help: install Rust 1.{d} or later (https://rustup.rs), or open the terminal " ++
            "where it is installed\n", .{ program, rust_minor_min }),
        .rust_old => |version| try command_error.write(writer, .rust_old, "Rust {s} is too " ++
            "old\n" ++
            "  = why: the project's actions are compiled by Rust 1.{d} or later\n" ++
            "  = help: `rustup update stable`, or switch to a newer one: `rustc --version` " ++
            "says which one this terminal has\n", .{ version, rust_minor_min }),
        .node => try command_error.write(writer, .node_missing, "there is no `node` here to " ++
            "run the handlers with\n" ++
            "  = why: a TypeScript project's handlers run in Node.js\n" ++
            "  = help: install Node.js {d} or later (https://nodejs.org), or open the " ++
            "terminal where it is installed\n", .{node_major_min}),
        .node_old => |version| try command_error.write(writer, .node_old, "node {s} is too " ++
            "old\n" ++
            "  = why: the handlers run in Node.js, of version {d} or later\n" ++
            "  = help: install a newer one (https://nodejs.org), or switch to it: `node " ++
            "--version` says which one this terminal has\n", .{ version, node_major_min }),
        .npm => try command_error.write(writer, .npm_missing, "there is no `npm` here to " ++
            "install the project's packages with\n" ++
            "  = why: node_modules/ does not have what package.json names\n" ++
            "  = help: install npm, which comes with Node.js (https://nodejs.org)\n", .{}),
        .install_failed => |code| try command_error.write(writer, .install_failed, "`npm " ++
            "install` failed (exit {d}), for what it says above\n" ++
            "  = why: node_modules/ does not have what package.json names\n" ++
            "  = help: if the network was away, try again. Otherwise correct package.json\n", .{
            code,
        }),
        .packages => try command_error.write(writer, .packages_missing, "npm installed the " ++
            "project's packages, and tsx is not among them\n" ++
            "  = why: the handlers are TypeScript, which tsx loads\n" ++
            "  = help: npm install -D tsx\n", .{}),
        .package_unnamed => try command_error.write(writer, .package_unnamed, "package.json " ++
            "does not name the framework's package\n" ++
            "  = why: `kissly` writes it to framework/node, and npm takes out of " ++
            "node_modules/ what package.json does not name\n" ++
            "  = help: add the line `\"kissly\": " ++ package_named ++
            "` to \"dependencies\"\n", .{}),
    }
}

test "project tools: the versions of node that are refused" {
    for ([_][]const u8{ "v18.20.8", "v21.9.0", "v8.0.0" }) |version| {
        try std.testing.expect(node_old(version));
    }
    // The last three are not judged.
    for ([_][]const u8{ "v22.0.0", "v23.1.0", "v100.0.0", "", "v", "built" }) |version| {
        try std.testing.expect(!node_old(version));
    }
}

test "project tools: the versions of Rust that are refused, and the SDK's own" {
    try std.testing.expectEqualStrings("1.96.1", rust_old("rustc 1.96.1 (ab 2026-07-01)").?);
    try std.testing.expectEqualStrings("1.60.0", rust_old("rustc 1.60.0").?);
    // The last four are not judged.
    for ([_][]const u8{
        "rustc 1.97.0 (ab 2026-08-20)", "rustc 1.98.0-nightly (ab 2026-08-20)",
        "rustc 2.0.0",                  "",
        "rustc",                        "rustc nightly",
        "error: no toolchain",
    }) |said| try std.testing.expectEqual(null, rust_old(said));

    const manifest = try std.fs.cwd().readFileAlloc(
        std.testing.allocator,
        "packages/rust/sdk/Cargo.toml",
        package_size_max,
    );
    defer std.testing.allocator.free(manifest);

    const line = std.fmt.comptimePrint("\nrust-version = \"1.{d}\"\n", .{rust_minor_min});
    try std.testing.expect(std.mem.indexOf(u8, manifest, line) != null);
}

test "project tools: packages are looked for here and in the folders above" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("all/one");
    const one = try tmp.dir.realpathAlloc(arena, "all/one");
    // No folder is above this one.
    try std.testing.expect(package_missing("/", "tsx"));
    try tmp.dir.makePath("all/node_modules/tsx");
    try tmp.dir.writeFile(.{ .sub_path = "all/node_modules/tsx/package.json", .data = "{}" });
    try std.testing.expect(!package_missing(one, "tsx"));
    // One of the two is not enough. The repository, whose folder this
    // is in, has an esbuild of its own: a name nobody has.
    try std.testing.expect(package_missing(one, "tsx-is-not-all"));
}

test "project tools: each says what is missing, why, and what to do" {
    var text = std.ArrayList(u8).init(std.testing.allocator);
    defer text.deinit();

    const cases = [_]Missing{
        .node,                    .{ .node_old = "v18.20.8" }, .npm,
        .{ .install_failed = 1 }, .packages,                   .package_unnamed,
        .{ .rust = "cargo" },     .{ .rust_old = "1.90.0" },
    };
    comptime assert(cases.len == std.meta.fields(Missing).len);
    for (cases) |missing| {
        text.clearRetainingCapacity();
        try write(text.writer(), missing);
        try std.testing.expect(std.mem.startsWith(u8, text.items, "error["));
        try std.testing.expect(std.mem.indexOf(u8, text.items, "\n  = why: ") != null);
        try std.testing.expect(std.mem.indexOf(u8, text.items, "\n  = help: ") != null);
    }
}
