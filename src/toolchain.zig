//! What the CLI needs on a user's machine to build a project's server:
//! the pinned Zig compiler and the framework source, both in the user's
//! cache directory, and the build that puts them together with the
//! project file (docs/internal/decision-project-compile.md).
//!
//!   <cache>/zig-<version>/        the compiler, downloaded once
//!   <cache>/source-<id>/          the framework source, unpacked from
//!                                 the archive the CLI carries
//!   <cache>/built-<id>-...        a build of that kind was done here
//!   <cache>/zig-cache/            what the compiler has built, shared
//!   <cache>/zig-global-cache/     by every project on the machine (the
//!                                 9 s of compiling SQLite is paid once)
//!                                 and kept apart from the caches of a
//!                                 Zig the user installed themselves
//!
//! Nothing here is ever half there. A directory is unpacked beside its
//! final name and renamed into place, so one that exists is complete,
//! and two CLIs unpacking at once both end with the same directory.
//!
//! The compiler archive is checked against a SHA-256 written into this
//! file before a byte of it is unpacked.

const std = @import("std");
const builtin = @import("builtin");
const product = @import("product.zig");
const command_error = @import("command_error.zig");
const assert = std.debug.assert;
const compiler_said = @import("compiler_said.zig");
const compiler_said_rust = @import("compiler_said_rust.zig");

const XzStreamType = @import("xz_stream.zig").XzStreamType;

const log = std.log.scoped(.toolchain);

pub const zig_version = "0.14.1";

/// Environment variables. All optional.
pub const env_zig = product.env_zig;
pub const env_cache = product.env_cache;

/// Where the compiler archive is downloaded from, tried in order: the
/// first that gives it is used. Its SHA-256 (below) is checked whatever
/// the source, so a mirror adds no trust. Each serves
/// `<source>/<archive name>`, which is what ziglang.org asks of a mirror;
/// some have a folder for each version too, and more have not.
///
/// The three mirrors are of its list
/// (https://ziglang.org/download/community-mirrors.txt), run by three
/// different parties: on 2026-12-31 each had the archive of every
/// platform, and gave this program and curl the whole of one. Three,
/// because the one there was until then stopped answering twice
/// (2026-12-10 and 2026-12-31). ziglang.org is last: it asks automated
/// users to prefer mirrors, and it is slow. `zig/download.sh` and
/// `zig/download.win.ps1` list the same sources in the same order (a
/// test below checks).
const zig_sources = [_][]const u8{
    "https://zig.linus.dev/zig",
    "https://zig.chainsafe.dev",
    "https://zig.mirror.mschae23.de/zig",
    "https://ziglang.org/download/" ++ zig_version,
};

/// How long a source may send nothing, in seconds, before it is given up
/// on: from the start of the download to its first byte (the name, the
/// connection, TLS, the answer's head), and between two parts after that.
/// Without it a source that is up and silent held a user's first build
/// for ever, with no word.
///
/// 30, because a network that lost packets is silent for a while and then
/// goes on: TCP sends again after about 1, 2, 4 and 8 seconds, 15 in all,
/// and this is twice that. All four sources silent is two minutes, and
/// then the error. What takes longer is ended, and the next source asked.
///
/// It is no bound on the whole: a slow network that keeps sending is let
/// finish, however long it takes. "Keeps sending" is one TLS record, at
/// most 16 KiB, in this time, since a part of one cannot be read: about
/// 550 bytes a second.
const zig_source_silence_s = 30;

/// One line per platform a server can be built on: the archive's name
/// and its SHA-256. `zig/download.sh` holds the same lines for the
/// repository's own compiler; a test below checks that they agree, so
/// the hashes are never typed twice from memory.
const ZigArchive = struct {
    name: []const u8,
    sha256: *const [64]u8,
};

const zig_archives = .{
    .@"aarch64-linux" = ZigArchive{
        .name = "zig-aarch64-linux-0.14.1.tar.xz",
        .sha256 = "f7a654acc967864f7a050ddacfaa778c7504a0eca8d2b678839c21eea47c992b",
    },
    .@"aarch64-macos" = ZigArchive{
        .name = "zig-aarch64-macos-0.14.1.tar.xz",
        .sha256 = "39f3dc5e79c22088ce878edc821dedb4ca5a1cd9f5ef915e9b3cc3053e8faefa",
    },
    .@"x86_64-linux" = ZigArchive{
        .name = "zig-x86_64-linux-0.14.1.tar.xz",
        .sha256 = "24aeeec8af16c381934a6cd7d95c807a8cb2cf7df9fa40d359aa884195c4716c",
    },
    .@"x86_64-macos" = ZigArchive{
        .name = "zig-x86_64-macos-0.14.1.tar.xz",
        .sha256 = "b0f8bdfb9035783db58dd6c19d7dea89892acc3814421853e5752fe4573e5f43",
    },
};

/// The archive for the machine this CLI runs on.
const zig_archive: ZigArchive = blk: {
    const platform = @tagName(builtin.cpu.arch) ++ "-" ++ switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "macos",
        else => @compileError("no Zig compiler archive for this OS"),
    };
    if (!@hasField(@TypeOf(zig_archives), platform)) {
        @compileError("no Zig compiler archive for " ++ platform);
    }
    break :blk @field(zig_archives, platform);
};

/// The archive is 49 MB. A response larger than this is not it.
const zig_archive_size_max = 128 * 1024 * 1024;

/// Unpacked directories are named for what they hold, with this in
/// between while they are being written.
const partial_infix = ".partial-";

/// Whether a variable that names a path names one that is not whole, which
/// is said. Asked before a build begins: a command works from the project's
/// folder, which need not be the one it was typed in, so the same words
/// would name another folder.
pub fn paths_refused(writer: anytype) bool {
    for ([_][:0]const u8{ env_cache, env_zig }) |name| {
        const path = std.posix.getenv(name) orelse continue;
        if (path_refused(writer, name, path)) return true;
    }
    return false;
}

fn path_refused(writer: anytype, name: []const u8, path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) return false;
    command_error.write(writer, .path_relative, "{s} is not a whole path, from `/`\n" ++
        "  = cause: it is `{s}`\n" ++
        "  = why: a command works from the project's folder, wherever it is typed, so this " ++
        "may name another folder than you mean\n" ++
        "  = help: write it from `/`: {s}=\"$PWD/{s}\" names the one in the folder you " ++
        "are in\n", .{ name, path, name, path }) catch {};
    return true;
}

/// The CLI's cache directory, created if it is not there. The caller
/// owns the handle.
pub fn cache_open(arena: std.mem.Allocator) !struct { dir: std.fs.Dir, path: []const u8 } {
    const path = try cache_path(arena, .{
        .override = std.posix.getenv(env_cache),
        .xdg_cache_home = std.posix.getenv("XDG_CACHE_HOME"),
        .home = std.posix.getenv("HOME"),
        .os = builtin.os.tag,
    });
    try std.fs.cwd().makePath(path);
    return .{ .dir = try std.fs.cwd().openDir(path, .{}), .path = path };
}

fn cache_path(arena: std.mem.Allocator, env: struct {
    override: ?[]const u8,
    xdg_cache_home: ?[]const u8,
    home: ?[]const u8,
    os: std.Target.Os.Tag,
}) ![]const u8 {
    if (env.override) |path| {
        if (!std.fs.path.isAbsolute(path)) return error.CachePathNotAbsolute;
        return path;
    }
    if (env.xdg_cache_home) |path| {
        // The specification: a relative path is invalid and ignored.
        if (std.fs.path.isAbsolute(path)) {
            return std.fs.path.join(arena, &.{ path, product.command });
        }
    }
    const home = env.home orelse return error.NoHomeDirectory;
    if (!std.fs.path.isAbsolute(home)) return error.NoHomeDirectory;
    return switch (env.os) {
        .macos => std.fs.path.join(arena, &.{ home, "Library", "Caches", product.command }),
        else => std.fs.path.join(arena, &.{ home, ".cache", product.command }),
    };
}

/// Absolute path of the compiler to build with: the one `KISSLY_ZIG`
/// names, else the pinned one in the cache, downloaded if it is not
/// there yet. The build file refuses a compiler of another version, so
/// the override is not checked here.
pub fn compiler_ensure(
    arena: std.mem.Allocator,
    cache: std.fs.Dir,
    cache_dir_path: []const u8,
) ![]const u8 {
    if (std.posix.getenv(env_zig)) |path| {
        if (!std.fs.path.isAbsolute(path)) return error.ZigPathNotAbsolute;
        return path;
    }

    const directory = "zig-" ++ zig_version;
    const exe = try std.fs.path.join(arena, &.{ cache_dir_path, directory, "zig" });
    if (cache.access(directory, .{})) |_| return exe else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    const stderr = std.io.getStdErr().writer();
    stderr.print(
        "Downloading the Zig {s} compiler (49 MB, once per machine)...\n",
        .{zig_version},
    ) catch {};
    // A name of its own: two builds may download at once. Removed however
    // this ends, but for a kill, whose file is garbage in a cache.
    const archive_name = try std.fmt.allocPrint(arena, "{s}" ++ partial_infix ++ "{x:0>16}", .{
        zig_archive.name,
        std.crypto.random.int(u64),
    });
    const archive = try cache.createFile(archive_name, .{ .read = true, .exclusive = true });
    defer {
        archive.close();
        cache.deleteFile(archive_name) catch {};
    }

    inline for (zig_sources) |source| {
        const url = source ++ "/" ++ zig_archive.name;
        if (download(url, archive, zig_source_silence_s)) |_| {
            log.info("compiler archive: downloaded {s}", .{url});
            break;
        } else |err| switch (err) {
            // `download` has said why.
            error.DownloadFailed, error.SourceSilent => {},
        }
    } else {
        command_error.write(stderr, .compiler_download, "the compiler that builds your server " ++
            "could not be downloaded\n" ++
            "  = cause: the warnings above, one for each place it is taken from\n" ++
            "  = why: a project is compiled with Zig {s}, once downloaded for all of them\n" ++
            "  = help: build again when there is a network. To use one that is on this machine " ++
            "already, set " ++ env_zig ++ " to its absolute path\n", .{zig_version}) catch {};
        return error.CompilerDownloadFailed;
    }
    try compiler_install(cache, directory, archive, zig_archive.sha256);
    return exe;
}

/// What is read of the archive at a time, from the network and from the
/// disk.
const archive_part_size = 64 * 1024;

/// Write what `url` gives into `file`, from its start, or say in the log
/// why not. `silence_s`: see `zig_source_silence_s`.
///
/// In a process of its own, whose alarm (`alarm(2)`) is set again at each
/// part that comes and ends it when none does. The standard library's HTTP
/// client takes no time limit, and it looks up the name, connects, does
/// TLS and follows a redirect inside its own calls, where nobody else has
/// the socket to set one on. The alarm bounds all of it alike.
fn download(
    url: []const u8,
    file: std.fs.File,
    silence_s: u32,
) error{ DownloadFailed, SourceSilent }!void {
    assert(url.len > 0);
    assert(silence_s > 0);

    const child = std.posix.fork() catch |err| {
        log.warn("compiler archive: could not download {s}: no process for it: {s}", .{
            url,
            @errorName(err),
        });
        return error.DownloadFailed;
    };
    if (child == 0) {
        // `_exit`: what the parent has to do at its own end is not done here.
        download_in_child(url, file, silence_s) catch |err| {
            log.warn("compiler archive: could not download {s}: {s}", .{ url, @errorName(err) });
            std.c._exit(1);
        };
        std.c._exit(0);
    }

    const status = std.posix.waitpid(child, 0).status;
    if (std.posix.W.IFEXITED(status)) {
        if (std.posix.W.EXITSTATUS(status) == 0) return;
        return error.DownloadFailed;
    }
    assert(std.posix.W.IFSIGNALED(status));
    const signal = std.posix.W.TERMSIG(status);
    if (signal == std.posix.SIG.ALRM) {
        log.warn("compiler archive: could not download {s}: " ++
            "it sent nothing for {d} seconds", .{ url, silence_s });
        return error.SourceSilent;
    }
    log.warn("compiler archive: could not download {s}: signal {d} ended it", .{ url, signal });
    return error.DownloadFailed;
}

/// Have `alarm(2)` end this process. Whoever started this program may have
/// had the alarm ignored or blocked, which a process inherits. Then it would
/// bound nothing.
pub fn alarm_own() void {
    std.posix.sigaction(std.posix.SIG.ALRM, &.{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.empty_sigset,
        .flags = 0,
    }, null);
    std.posix.sigprocmask(std.posix.SIG.SETMASK, &std.posix.empty_sigset, null);
}

/// A part at a time: kept in memory, the archive took up to twice its
/// 49 MB there.
fn download_in_child(url: []const u8, file: std.fs.File, silence_s: u32) !void {
    alarm_own();
    _ = std.c.alarm(silence_s);

    // Its own memory, which the process's end gives back: a thread of the
    // parent may have held the parent's allocator when this one was made.
    var client = std.http.Client{ .allocator = std.heap.page_allocator };
    defer client.deinit();

    var header_buffer: [16 * 1024]u8 = undefined;
    var request = try client.open(.GET, try std.Uri.parse(url), .{
        .server_header_buffer = &header_buffer,
    });
    defer request.deinit();

    try request.send();
    try request.finish();
    try request.wait();
    if (request.response.status != .ok) return error.HttpStatusNotOk;

    // What a source that failed half way left.
    try file.setEndPos(0);
    try file.seekTo(0);
    var part: [archive_part_size]u8 = undefined;
    var size: u64 = 0;
    while (size <= zig_archive_size_max) {
        const count = try request.read(&part);
        if (count == 0) return;
        _ = std.c.alarm(silence_s);
        try file.writeAll(part[0..count]);
        size += count;
    }
    return error.ArchiveTooLarge;
}

/// Check the archive's hash, then unpack it as `directory` in the
/// cache. Nothing is unpacked if the hash is wrong.
fn compiler_install(
    cache: std.fs.Dir,
    directory: []const u8,
    archive: std.fs.File,
    sha256_expected: *const [64]u8,
) !void {
    const sha256_actual = try archive_sha256(archive);
    if (!std.mem.eql(u8, &sha256_actual, sha256_expected)) {
        // Silent in tests, where a logged error fails the test.
        if (!builtin.is_test) {
            log.err("compiler archive: SHA-256 is {s}, expected {s}. Nothing was unpacked.", .{
                &sha256_actual,
                sha256_expected,
            });
        }
        return error.CompilerChecksumMismatch;
    }

    var partial = try PartialDirectory.create(cache, directory);
    errdefer partial.discard();

    try archive.seekTo(0);
    var buffered = std.io.bufferedReaderSize(archive_part_size, archive.reader());
    // Its window is 64 MiB: from the system, and given back at the end.
    var xz = try XzStreamType(@TypeOf(buffered.reader())).init(
        std.heap.page_allocator,
        buffered.reader(),
    );
    defer xz.deinit();

    // The archive has one top-level directory, named for the release.
    try std.tar.pipeToFileSystem(partial.dir, xz.reader(), .{ .strip_components = 1 });
    try partial.dir.access("zig", .{});
    try partial.commit();
}

fn archive_sha256(archive: std.fs.File) ![64]u8 {
    try archive.seekTo(0);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var part: [archive_part_size]u8 = undefined;
    // To the file's end, which `download` bounds.
    while (true) {
        const count = try archive.read(&part);
        if (count == 0) break;
        hasher.update(part[0..count]);
    }
    return std.fmt.bytesToHex(hasher.finalResult(), .lower);
}

/// Absolute path of the directory holding the framework source this
/// CLI carries, unpacked on first use. `id` names it: a CLI with other
/// source has another id and unpacks beside it.
pub fn source_ensure(
    arena: std.mem.Allocator,
    cache: std.fs.Dir,
    cache_dir_path: []const u8,
    archive: []const u8,
    id: []const u8,
) ![]const u8 {
    assert(archive.len > 0);
    assert(id.len > 0);
    for (id) |char| assert(std.ascii.isHex(char));

    const directory = try std.fmt.allocPrint(arena, "source-{s}", .{id});
    const path = try std.fs.path.join(arena, &.{ cache_dir_path, directory });
    if (cache.access(directory, .{})) |_| return path else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    var partial = try PartialDirectory.create(cache, directory);
    errdefer partial.discard();

    var stream = std.io.fixedBufferStream(archive);
    var gzip = std.compress.gzip.decompressor(stream.reader());
    try std.tar.pipeToFileSystem(partial.dir, gzip.reader(), .{});
    try partial.commit();
    return path;
}

/// A directory being written beside its final name. `commit` renames it
/// into place; if another process got there first, theirs is kept and
/// this one is removed, since both hold the same thing.
const PartialDirectory = struct {
    parent: std.fs.Dir,
    name_final: []const u8,
    name_buffer: [std.fs.max_name_bytes]u8,
    name_len: usize,
    dir: std.fs.Dir,

    fn create(parent: std.fs.Dir, name_final: []const u8) !PartialDirectory {
        assert(name_final.len > 0);
        assert(std.mem.indexOfScalar(u8, name_final, '/') == null);

        var partial = PartialDirectory{
            .parent = parent,
            .name_final = name_final,
            .name_buffer = undefined,
            .name_len = 0,
            .dir = undefined,
        };
        var random_bytes: [8]u8 = undefined;
        std.crypto.random.bytes(&random_bytes);
        const name = try std.fmt.bufPrint(&partial.name_buffer, "{s}{s}{s}", .{
            name_final,
            partial_infix,
            &std.fmt.bytesToHex(random_bytes, .lower),
        });
        partial.name_len = name.len;
        partial.dir = try parent.makeOpenPath(name, .{});
        return partial;
    }

    fn name_partial(partial: *const PartialDirectory) []const u8 {
        return partial.name_buffer[0..partial.name_len];
    }

    fn commit(partial: *PartialDirectory) !void {
        partial.dir.close();
        partial.parent.rename(partial.name_partial(), partial.name_final) catch |err| switch (err) {
            // A directory can only be renamed over an empty one, so
            // this is another process's finished copy.
            error.PathAlreadyExists => try partial.parent.deleteTree(partial.name_partial()),
            else => return err,
        };
    }

    fn discard(partial: *PartialDirectory) void {
        partial.dir.close();
        partial.parent.deleteTree(partial.name_partial()) catch {};
    }
};

pub const Optimize = enum { Debug, ReleaseSafe };

/// The build's `-Dcpu` (`Cpu` in build_project.zig, which this program
/// cannot import: it is a build file). A name the build does not know
/// is refused by the build.
pub const Cpu = enum { baseline, native };

/// The build's `-Dprogram` (`Program` in build_project.zig).
pub const Program = enum { server, check };

/// What the compiler keeps apart in its cache: the first build of each
/// compiles all of it, SQLite and the framework too, and a later one what
/// changed.
pub const Kind = struct {
    program: Program,
    optimize: Optimize,
    cpu: Cpu,

    /// `<cache>/built-<source id>-server-ReleaseSafe-baseline`.
    fn name(kind: Kind, buffer: *[std.fs.max_name_bytes]u8, id: []const u8) []const u8 {
        return std.fmt.bufPrint(buffer, "built-{s}-{s}-{s}-{s}", .{
            id, @tagName(kind.program), @tagName(kind.optimize), @tagName(kind.cpu),
        }) catch unreachable;
    }
};

/// Whether a build of this kind, from this program's source, was ever done
/// on this machine: an empty file in the cache says so.
pub fn succeeded(cache: std.fs.Dir, id: []const u8, kind: Kind) bool {
    var buffer: [std.fs.max_name_bytes]u8 = undefined;
    cache.access(kind.name(&buffer, id), .{}) catch return false;
    return true;
}

/// Not written, the next build says again that it is the first.
pub fn succeeded_write(cache: std.fs.Dir, id: []const u8, kind: Kind) void {
    var buffer: [std.fs.max_name_bytes]u8 = undefined;
    cache.writeFile(.{ .sub_path = kind.name(&buffer, id), .data = "" }) catch |err| {
        log.info("the cache could not be written: {s}", .{@errorName(err)});
    };
}

/// Build the server for the project whose root file is `project_file`
/// (absolute), and install it as `<prefix>/bin/server`; or the
/// program `kissly check` runs, as `<prefix>/bin/server-check`. The
/// compiler's output, errors included, goes to this process's stderr.
pub fn server_build(arena: std.mem.Allocator, options: struct {
    zig_exe: []const u8,
    source_path: []const u8,
    cache_dir_path: []const u8,
    project_file: []const u8,
    /// For a project whose actions are Zig, the folder of the files the
    /// scan wrote, absolute: their program is built beside the server.
    actions: ?[]const u8 = null,
    /// For a project whose actions are Rust, the package the scan wrote,
    /// absolute: its program is built beside the server.
    actions_rust: ?[]const u8 = null,
    /// Absolute.
    prefix: []const u8,
    kind: Kind,
    git_commit: *const [40]u8,
    /// The version of this program, which the server says as its own.
    release: []const u8,
}) !void {
    assert(std.fs.path.isAbsolute(options.zig_exe));
    assert(std.fs.path.isAbsolute(options.source_path));
    assert(std.fs.path.isAbsolute(options.project_file));
    assert(std.fs.path.isAbsolute(options.prefix));

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        options.zig_exe,
        "build",
        "--build-file",
        try std.fs.path.join(arena, &.{ options.source_path, "build_project.zig" }),
        try std.fmt.allocPrint(arena, "-Dproject={s}", .{options.project_file}),
        try std.fmt.allocPrint(arena, "-Dprogram={s}", .{@tagName(options.kind.program)}),
        try std.fmt.allocPrint(arena, "-Doptimize={s}", .{@tagName(options.kind.optimize)}),
        try std.fmt.allocPrint(arena, "-Dcpu={s}", .{@tagName(options.kind.cpu)}),
        try std.fmt.allocPrint(arena, "-Dgit-commit={s}", .{options.git_commit}),
        try std.fmt.allocPrint(arena, "-Drelease={s}", .{options.release}),
        "--cache-dir",
        try std.fs.path.join(arena, &.{ options.cache_dir_path, "zig-cache" }),
        "--global-cache-dir",
        try std.fs.path.join(arena, &.{ options.cache_dir_path, "zig-global-cache" }),
        "--prefix",
        options.prefix,
    });
    if (options.actions) |folder| {
        assert(std.fs.path.isAbsolute(folder));
        try argv.append(arena, try std.fmt.allocPrint(arena, "-Dactions={s}", .{folder}));
    }
    if (options.actions_rust) |package| {
        assert(std.fs.path.isAbsolute(package));
        try argv.append(arena, try std.fmt.allocPrint(arena, "-Dactions-rust={s}", .{package}));
    }
    // What the compiler of the actions says goes through this process, so
    // it sees no terminal.
    const filtered = options.actions != null or options.actions_rust != null;
    const coloured = filtered and std.io.getStdErr().isTty();
    if (coloured) try argv.appendSlice(arena, &.{ "--color", "on" });
    var child = std.process.Child.init(argv.items, arena);
    var environment: std.process.EnvMap = undefined;
    if (coloured and options.actions_rust != null) {
        environment = try std.process.getEnvMap(arena);
        try environment.put("CARGO_TERM_COLOR", "always");
        child.env_map = &environment;
    }
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = if (filtered) .Pipe else .Inherit;
    const term = compiler_wait(arena, &child, options.actions_rust) catch |err| {
        log.err("could not run the compiler {s}: {s}", .{ options.zig_exe, @errorName(err) });
        return error.CompilerDidNotRun;
    };
    switch (term) {
        .Exited => |code| if (code != 0) return error.ServerBuildFailed,
        else => return error.ServerBuildFailed,
    }
}

/// Run it to its end. What it says of an action is the developer's to read
/// (`compiler_said.zig`; `compiler_said_rust.zig` for the package of a
/// project in Rust).
fn compiler_wait(
    arena: std.mem.Allocator,
    child: *std.process.Child,
    actions_rust: ?[]const u8,
) !std.process.Child.Term {
    if (child.stderr_behavior != .Pipe) return child.spawnAndWait();
    const package = actions_rust orelse {
        var filter: compiler_said.Filter = .{ .arena = arena };
        return compiler_filtered_wait(arena, child, &filter);
    };
    var folder = try std.fs.openDirAbsolute(package, .{});
    defer folder.close();

    var filter: compiler_said_rust.Filter = .init(arena, folder);
    return compiler_filtered_wait(arena, child, &filter);
}

fn compiler_filtered_wait(
    arena: std.mem.Allocator,
    child: *std.process.Child,
    filter: anytype,
) !std.process.Child.Term {
    try child.spawn();
    const said = child.stderr.?;
    const stderr = std.io.getStdErr().writer();
    var line: std.ArrayListUnmanaged(u8) = .empty;
    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        const size = said.read(&buffer) catch break;
        try line.appendSlice(arena, buffer[0..size]);
        // Whole lines, as they come, and at the end what is left.
        const end = if (size == 0)
            line.items.len
        else if (std.mem.lastIndexOfScalar(u8, line.items, '\n')) |last|
            last + 1
        else
            continue;
        filter.lines(stderr, line.items[0..end]) catch {};
        line.replaceRangeAssumeCapacity(0, end, "");
        if (size == 0) break;
    }
    const term = try child.wait();
    const failed = term != .Exited or term.Exited != 0;
    filter.end(stderr, failed) catch {};
    return term;
}

// =====================================================================
// Tests
// =====================================================================

test "zig_sources, zig_archives: the same sources, names and hashes as in zig/" {
    // Tests run with the repository root as working directory.
    const script = try std.fs.cwd().readFileAlloc(
        std.testing.allocator,
        "zig/download.sh",
        64 * 1024,
    );
    defer std.testing.allocator.free(script);

    const script_windows = try std.fs.cwd().readFileAlloc(
        std.testing.allocator,
        "zig/download.win.ps1",
        64 * 1024,
    );
    defer std.testing.allocator.free(script_windows);

    try std.testing.expect(std.mem.indexOf(u8, script, "\n" ++ script_sources_line) != null);
    const windows_sources_line = "\n$ZIG_SOURCES = \"" ++ script_sources ++ "\"\n";
    try std.testing.expect(std.mem.indexOf(u8, script_windows, windows_sources_line) != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "\n" ++ script_silence_line) != null);
    try std.testing.expect(
        std.mem.indexOf(u8, script_windows, "\n$" ++ script_silence_line) != null,
    );
    // The archives for Windows, where no server is built, are in the two
    // scripts only.
    var lines = std.mem.splitScalar(u8, script, '\n');
    var windows_count: u32 = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "zig-")) continue;
        if (std.mem.indexOf(u8, line, "-windows-") == null) continue;
        windows_count += 1;
        try std.testing.expect(std.mem.indexOf(u8, script_windows, line) != null);
    }
    try std.testing.expectEqual(2, windows_count);
    try std.testing.expect(
        std.mem.indexOf(u8, script, "ZIG_RELEASE=\"" ++ zig_version ++ "\"") != null,
    );
    inline for (@typeInfo(@TypeOf(zig_archives)).@"struct".fields) |field| {
        const archive: ZigArchive = @field(zig_archives, field.name);
        try std.testing.expect(std.mem.indexOf(u8, archive.name, field.name) != null);
        const line = "\n" ++ archive.name ++ " " ++ archive.sha256 ++ "\n";
        try std.testing.expect(std.mem.indexOf(u8, script, line) != null);
    }
}

/// The sources as the two scripts write them.
const script_sources = sources: {
    var sources: []const u8 = zig_sources[0];
    for (zig_sources[1..]) |source| sources = sources ++ " " ++ source;
    break :sources sources;
};
const script_sources_line = "ZIG_SOURCES=\"" ++ script_sources ++ "\"\n";
const script_silence_line = std.fmt.comptimePrint(
    "ZIG_SILENCE_SECONDS={d}\n",
    .{zig_source_silence_s},
);

/// A source of the archive, here: one connection, answered in one way.
const TestSource = struct {
    /// What stands for `zig_source_silence_s`. Short, as a test waits for
    /// it; not 1, as a loaded machine may keep a thread waiting that long.
    const silence_s = 3;
    /// How long a source waits for its client to leave. Past it the client
    /// had no bound: the source ends the connection, so that the test fails
    /// and does not hang. Far over `silence_s`: kcov held a client that its
    /// alarm had ended for more than 12 s (2026-12-31). The bound of the
    /// other tests it holds (`held_max_ms`, dte/io/test.zig).
    const patience_s = 60;

    const part = "a part of the archive\n" ** 40;
    const part_wait_ms = 100;
    /// Together longer than `silence_s`, each wait far below it.
    const parts_count = (silence_s + 1) * std.time.ms_per_s / part_wait_ms;

    const Way = enum {
        /// Accepts, and says nothing.
        silent,
        /// Sends half of what it promised, and then nothing.
        half,
        /// Sends all of it, slowly.
        slow,
    };

    way: Way,
    server: std.net.Server,
    thread: std.Thread,
    /// The client left before the source's patience ended. Read once
    /// `end` has joined the thread.
    client_left: bool,

    fn start(source: *TestSource, way: Way) !void {
        source.* = .{
            .way = way,
            .server = try std.net.Address.initIp4(.{ 127, 0, 0, 1 }, 0).listen(.{}),
            .thread = undefined,
            .client_left = false,
        };
        errdefer source.server.deinit();
        source.thread = try std.Thread.spawn(.{}, run, .{source});
    }

    fn end(source: *TestSource) void {
        source.thread.join();
        source.server.deinit();
    }

    fn run(source: *TestSource) void {
        source.answer() catch |err| {
            std.debug.print("source {s}: {s}\n", .{ @tagName(source.way), @errorName(err) });
        };
    }

    fn answer(source: *TestSource) !void {
        // Longer than every source before it in a list may take.
        var polled = [_]std.posix.pollfd{.{
            .fd = source.server.stream.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const accept_ms = 4 * patience_s * std.time.ms_per_s;
        if (try std.posix.poll(&polled, accept_ms) == 0) return error.NobodyCame;
        const client = (try source.server.accept()).stream;
        defer client.close();

        const patience = std.posix.timeval{ .sec = patience_s, .usec = 0 };
        try std.posix.setsockopt(
            client.handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.RCVTIMEO,
            std.mem.asBytes(&patience),
        );
        const parts_sent: u32 = switch (source.way) {
            .silent => 0,
            .half => parts_count / 2,
            .slow => parts_count,
        };
        if (source.way != .silent) {
            // The whole request, so that closing resets nothing.
            var request: [4096]u8 = undefined;
            var size: usize = 0;
            while (std.mem.indexOf(u8, request[0..size], "\r\n\r\n") == null) {
                const count = try client.read(request[size..]);
                if (count == 0) return error.RequestCut;
                size += count;
            }
            try client.writer().print(
                "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n",
                .{parts_count * part.len},
            );
        }
        for (0..parts_sent) |_| {
            if (source.way == .slow) std.time.sleep(part_wait_ms * std.time.ns_per_ms);
            client.writeAll(part) catch |err| switch (err) {
                error.BrokenPipe, error.ConnectionResetByPeer => {
                    source.client_left = true;
                    return;
                },
                else => return err,
            };
        }
        // Until the client leaves: what it still says is of no interest.
        var rest: [4096]u8 = undefined;
        while (true) {
            const count = client.read(&rest) catch |err| switch (err) {
                error.WouldBlock => return,
                error.ConnectionResetByPeer => 0,
                else => return err,
            };
            if (count == 0) break;
        }
        source.client_left = true;
    }
};

fn download_from(way: TestSource.Way, file: std.fs.File) !void {
    var source: TestSource = undefined;
    try source.start(way);
    const result = result: {
        defer source.end();

        var url_buffer: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/archive", .{
            source.server.listen_address.getPort(),
        });
        break :result download(url, file, TestSource.silence_s);
    };
    try std.testing.expect(source.client_left);
    return result;
}

test "download: a silent source is left, one that stops half way too, a slow one is not" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const file = try tmp.dir.createFile("archive", .{ .read = true });
    defer file.close();

    try std.testing.expectError(error.SourceSilent, download_from(.silent, file));
    try std.testing.expectEqual(0, try file.getEndPos());

    try std.testing.expectError(error.SourceSilent, download_from(.half, file));
    try std.testing.expect(try file.getEndPos() > 0);

    // Whole, with nothing left of the half before it. Tried again when the
    // limit ended it: kcov, which CI's coverage runs this under, holds a
    // program for seconds while it writes its report (`held_max_ms`,
    // dte/io/test.zig), and one held for `silence_s` got nothing. A limit
    // on the whole download, the mistake looked for here, ends every try.
    const tries_max = 5;
    for (1..tries_max + 1) |try_number| {
        download_from(.slow, file) catch |err| switch (err) {
            error.SourceSilent => if (try_number < tries_max) continue else return err,
            else => return err,
        };
        break;
    }
    const whole = TestSource.part ** TestSource.parts_count;
    const written = try tmp.dir.readFileAlloc(std.testing.allocator, "archive", 2 * whole.len);
    defer std.testing.allocator.free(written);

    try std.testing.expectEqualStrings(whole, written);
}

test "zig/download.sh: leaves a silent source and one that stops half way, takes a slow one" {
    var arena_instance = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var sources: [3]TestSource = undefined;
    var started: u32 = 0;
    var ended = false;
    defer if (!ended) for (sources[0..started]) |*source| source.end();

    for (&sources, [_]TestSource.Way{ .silent, .half, .slow }) |*source, way| {
        try source.start(way);
        started += 1;
    }

    // The script itself, with the sources here and their short limit.
    const script = try std.fs.cwd().readFileAlloc(arena, "zig/download.sh", 64 * 1024);
    const sources_here = try std.fmt.allocPrint(arena, "ZIG_SOURCES=\"" ++
        "http://127.0.0.1:{d} http://127.0.0.1:{d} http://127.0.0.1:{d}\"\n", .{
        sources[0].server.listen_address.getPort(),
        sources[1].server.listen_address.getPort(),
        sources[2].server.listen_address.getPort(),
    });
    const silence_here = std.fmt.comptimePrint(
        "ZIG_SILENCE_SECONDS={d}\n",
        .{TestSource.silence_s},
    );
    try std.testing.expectEqual(1, std.mem.count(u8, script, script_sources_line));
    try std.testing.expectEqual(1, std.mem.count(u8, script, script_silence_line));
    const script_sources_here =
        try std.mem.replaceOwned(u8, arena, script, script_sources_line, sources_here);
    const script_here = try std.mem.replaceOwned(
        u8,
        arena,
        script_sources_here,
        script_silence_line,
        silence_here,
    );
    try tmp.dir.writeFile(.{ .sub_path = "download.sh", .data = script_here });

    const result = try std.process.Child.run(.{
        .allocator = arena,
        .argv = &.{ "sh", "download.sh" },
        .cwd_dir = tmp.dir,
    });
    for (&sources) |*source| source.end();
    ended = true;
    errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });

    for (&sources) |*source| try std.testing.expect(source.client_left);
    // It took the third whole, and then refused it: it is no compiler.
    try std.testing.expectEqual(2, std.mem.count(u8, result.stdout, "Could not download http://"));
    try std.testing.expectEqual(1, std.mem.count(u8, result.stdout, "\nDownloaded http://"));
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Checksum mismatch.") != null);
    try std.testing.expectEqual(std.process.Child.Term{ .Exited = 1 }, result.term);
    const taken = try tmp.dir.statFile(zig_archive.name);
    try std.testing.expectEqual(TestSource.parts_count * TestSource.part.len, taken.size);
}

test "cache_path: override, XDG, then the platform's default" {
    var arena_instance = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();

    try std.testing.expectEqualStrings("/over", try cache_path(arena, .{
        .override = "/over",
        .xdg_cache_home = "/xdg",
        .home = "/home/u",
        .os = .linux,
    }));
    try std.testing.expectEqualStrings("/xdg/kissly", try cache_path(arena, .{
        .override = null,
        .xdg_cache_home = "/xdg",
        .home = "/home/u",
        .os = .linux,
    }));
    // A relative XDG_CACHE_HOME is invalid and ignored.
    try std.testing.expectEqualStrings("/home/u/.cache/kissly", try cache_path(arena, .{
        .override = null,
        .xdg_cache_home = "relative",
        .home = "/home/u",
        .os = .linux,
    }));
    try std.testing.expectEqualStrings("/Users/u/Library/Caches/kissly", try cache_path(arena, .{
        .override = null,
        .xdg_cache_home = null,
        .home = "/Users/u",
        .os = .macos,
    }));
    try std.testing.expectError(error.CachePathNotAbsolute, cache_path(arena, .{
        .override = "relative",
        .xdg_cache_home = null,
        .home = "/home/u",
        .os = .linux,
    }));
    try std.testing.expectError(error.NoHomeDirectory, cache_path(arena, .{
        .override = null,
        .xdg_cache_home = null,
        .home = null,
        .os = .linux,
    }));
}

test "compiler_install: an archive with the wrong hash is not unpacked, nor half of one" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const archive = try tmp.dir.createFile("archive", .{ .read = true });
    defer archive.close();

    try archive.writeAll("not the archive");

    const wrong = "0" ** 64;
    try std.testing.expectError(
        error.CompilerChecksumMismatch,
        compiler_install(tmp.dir, "zig-test", archive, wrong),
    );
    // With the right hash it is unpacked, and is no archive: nothing half
    // there is left.
    const right = "d8250fce32177cdb504fbe8f4fcf8d2af251c5caec93098b33693066b1462870";
    try std.testing.expectError(
        error.CorruptInput,
        compiler_install(tmp.dir, "zig-test", archive, right),
    );

    var entries = tmp.dir.iterate();
    var entries_count: u32 = 0;
    while (try entries.next()) |entry| : (entries_count += 1) {
        try std.testing.expectEqualStrings("archive", entry.name);
    }
    try std.testing.expectEqual(1, entries_count);
}

test "succeeded: of each kind and each source by itself" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const kind = Kind{ .program = .server, .optimize = .ReleaseSafe, .cpu = .baseline };
    try std.testing.expect(!succeeded(tmp.dir, "00ff", kind));
    succeeded_write(tmp.dir, "00ff", kind);
    succeeded_write(tmp.dir, "00ff", kind);
    try std.testing.expect(succeeded(tmp.dir, "00ff", kind));
    try std.testing.expect(!succeeded(tmp.dir, "00fe", kind));
    var other = kind;
    other.program = .check;
    try std.testing.expect(!succeeded(tmp.dir, "00ff", other));
    other = kind;
    other.optimize = .Debug;
    try std.testing.expect(!succeeded(tmp.dir, "00ff", other));
    other = kind;
    other.cpu = .native;
    try std.testing.expect(!succeeded(tmp.dir, "00ff", other));
}

test "source_ensure: unpacks once, then reuses the directory" {
    var arena_instance = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const cache_dir_path = try tmp.dir.realpathAlloc(arena, ".");

    var tar_bytes = std.ArrayList(u8).init(arena);
    var tar = std.tar.writer(tar_bytes.writer());
    try tar.writeFileBytes("src/main.zig", "// main\n", .{ .mode = 0o644, .mtime = 1 });
    try tar.finish();
    var archive = std.ArrayList(u8).init(arena);
    var tar_stream = std.io.fixedBufferStream(tar_bytes.items);
    try std.compress.gzip.compress(tar_stream.reader(), archive.writer(), .{});

    const path = try source_ensure(arena, tmp.dir, cache_dir_path, archive.items, "00ff");
    try std.testing.expect(std.mem.endsWith(u8, path, "/source-00ff"));
    const main_text = try tmp.dir.readFileAlloc(arena, "source-00ff/src/main.zig", 64);
    try std.testing.expectEqualStrings("// main\n", main_text);

    // A second call reads nothing from the archive: the directory is
    // there, so it is complete. Garbage in place of the archive proves
    // it was not unpacked again.
    const path_again = try source_ensure(arena, tmp.dir, cache_dir_path, "garbage", "00ff");
    try std.testing.expectEqualStrings(path, path_again);

    // Nothing partial is left behind.
    var entries = tmp.dir.iterate();
    while (try entries.next()) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry.name, partial_infix) == null);
    }
}

test "source_ensure: a broken archive leaves nothing behind" {
    var arena_instance = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_instance.deinit();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const arena = arena_instance.allocator();
    const cache_dir_path = try tmp.dir.realpathAlloc(arena, ".");
    const result = source_ensure(arena, tmp.dir, cache_dir_path, "not gzip", "00ff");
    try std.testing.expect(std.meta.isError(result));

    var entries = tmp.dir.iterate();
    try std.testing.expectEqual(@as(?std.fs.Dir.Entry, null), try entries.next());
}

test "paths_refused: a relative path of a variable is said, and no other" {
    var said = std.ArrayList(u8).init(std.testing.allocator);
    defer said.deinit();

    try std.testing.expect(!path_refused(said.writer(), env_cache, "/var/cache"));
    try std.testing.expectEqual(0, said.items.len);
    for ([_][]const u8{ "cache", "./cache", "~/cache", "" }) |path| {
        said.clearRetainingCapacity();
        try std.testing.expect(path_refused(said.writer(), env_cache, path));
        try std.testing.expect(std.mem.startsWith(u8, said.items, "error[path_relative]: " ++
            env_cache ++ " is not a whole path"));
    }
}
