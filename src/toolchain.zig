//! What the CLI needs on a user's machine to build a project's server:
//! the pinned Zig compiler and the framework source, both in the user's
//! cache directory, and the build that puts them together with the
//! project file (docs/internal/decision-project-compile.md).
//!
//!   <cache>/zig-<version>/        the compiler, downloaded once
//!   <cache>/source-<id>/          the framework source, unpacked from
//!                                 the archive the CLI carries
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
const assert = std.debug.assert;

const log = std.log.scoped(.toolchain);

pub const zig_version = "0.14.1";

/// Environment variables. All optional.
pub const env_zig = "TIGERWEB_ZIG";
pub const env_cache = "TIGERWEB_CACHE";

/// Where the compiler archive is downloaded from, tried in order: the
/// first that gives it is used. Its SHA-256 (below) is checked whatever
/// the source, so the second adds no trust. Two because the mirror was
/// unreachable on 2026-12-10 (it redirected to a host that reset the
/// connection); ziglang.org asks automated users to prefer mirrors, so
/// it is second. Each serves `<source>/<version>/<archive name>`.
/// `zig/download.sh` lists the same sources in the same order (a test
/// below checks).
const zig_sources = [_][]const u8{
    "https://pkg.machengine.org/zig",
    "https://ziglang.org/download",
};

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
            return std.fs.path.join(arena, &.{ path, "tigerweb" });
        }
    }
    const home = env.home orelse return error.NoHomeDirectory;
    if (!std.fs.path.isAbsolute(home)) return error.NoHomeDirectory;
    return switch (env.os) {
        .macos => std.fs.path.join(arena, &.{ home, "Library", "Caches", "tigerweb" }),
        else => std.fs.path.join(arena, &.{ home, ".cache", "tigerweb" }),
    };
}

/// Absolute path of the compiler to build with: the one `TIGERWEB_ZIG`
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
    const archive = archive: {
        inline for (zig_sources) |source| {
            const url = source ++ "/" ++ zig_version ++ "/" ++ zig_archive.name;
            if (download(arena, url)) |bytes| {
                log.info("compiler archive: downloaded {s}", .{url});
                break :archive bytes;
            } else |err| {
                log.warn("compiler archive: could not download {s}: {s}", .{
                    url,
                    @errorName(err),
                });
            }
        }
        stderr.print(
            \\error: could not download the Zig {s} compiler from any source.
            \\
            \\Building a project needs the Zig {s} compiler. To use one that is
            \\already on this machine, set {s} to its absolute path.
            \\
        , .{ zig_version, zig_version, env_zig }) catch {};
        return error.CompilerDownloadFailed;
    };
    try compiler_install(cache, directory, archive, zig_archive.sha256);
    return exe;
}

fn download(arena: std.mem.Allocator, url: []const u8) ![]const u8 {
    var client = std.http.Client{ .allocator = arena };
    defer client.deinit();

    var body = std.ArrayList(u8).init(arena);
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_storage = .{ .dynamic = &body },
        .max_append_size = zig_archive_size_max,
    });
    if (result.status != .ok) return error.HttpStatusNotOk;
    return body.items;
}

/// Check the archive's hash, then unpack it as `directory` in the
/// cache. Nothing is written if the hash is wrong.
fn compiler_install(
    cache: std.fs.Dir,
    directory: []const u8,
    archive: []const u8,
    sha256_expected: *const [64]u8,
) !void {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(archive, &digest, .{});
    const sha256_actual = std.fmt.bytesToHex(digest, .lower);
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

    var stream = std.io.fixedBufferStream(archive);
    // The xz decoder allocates its dictionary; this is the one place
    // that needs more than the arena the caller holds.
    var xz = try std.compress.xz.decompress(std.heap.page_allocator, stream.reader());
    defer xz.deinit();

    // The archive has one top-level directory, named for the release.
    try std.tar.pipeToFileSystem(partial.dir, xz.reader(), .{ .strip_components = 1 });
    try partial.dir.access("zig", .{});
    try partial.commit();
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

/// Build the server for the project whose root file is `project_file`
/// (absolute), and install it as `<prefix>/bin/tiger-web`. The
/// compiler's output, errors included, goes to this process's stderr.
pub fn server_build(arena: std.mem.Allocator, options: struct {
    zig_exe: []const u8,
    source_path: []const u8,
    cache_dir_path: []const u8,
    project_file: []const u8,
    /// Absolute.
    prefix: []const u8,
    optimize: Optimize,
    cpu: Cpu,
    git_commit: *const [40]u8,
}) !void {
    assert(std.fs.path.isAbsolute(options.zig_exe));
    assert(std.fs.path.isAbsolute(options.source_path));
    assert(std.fs.path.isAbsolute(options.project_file));
    assert(std.fs.path.isAbsolute(options.prefix));

    const argv = [_][]const u8{
        options.zig_exe,
        "build",
        "--build-file",
        try std.fs.path.join(arena, &.{ options.source_path, "build_project.zig" }),
        try std.fmt.allocPrint(arena, "-Dproject={s}", .{options.project_file}),
        try std.fmt.allocPrint(arena, "-Doptimize={s}", .{@tagName(options.optimize)}),
        try std.fmt.allocPrint(arena, "-Dcpu={s}", .{@tagName(options.cpu)}),
        try std.fmt.allocPrint(arena, "-Dgit-commit={s}", .{options.git_commit}),
        "--cache-dir",
        try std.fs.path.join(arena, &.{ options.cache_dir_path, "zig-cache" }),
        "--global-cache-dir",
        try std.fs.path.join(arena, &.{ options.cache_dir_path, "zig-global-cache" }),
        "--prefix",
        options.prefix,
    };
    var child = std.process.Child.init(&argv, arena);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;
    const term = child.spawnAndWait() catch |err| {
        log.err("could not run the compiler {s}: {s}", .{ options.zig_exe, @errorName(err) });
        return error.CompilerDidNotRun;
    };
    switch (term) {
        .Exited => |code| if (code != 0) return error.ServerBuildFailed,
        else => return error.ServerBuildFailed,
    }
}

// =====================================================================
// Tests
// =====================================================================

test "zig_sources, zig_archives: the same sources, names and hashes as zig/download.sh" {
    // Tests run with the repository root as working directory.
    const script = try std.fs.cwd().readFileAlloc(
        std.testing.allocator,
        "zig/download.sh",
        64 * 1024,
    );
    defer std.testing.allocator.free(script);

    const sources_line = comptime line: {
        var line: []const u8 = "ZIG_SOURCES=\"" ++ zig_sources[0];
        for (zig_sources[1..]) |source| line = line ++ " " ++ source;
        break :line line ++ "\"\n";
    };
    try std.testing.expect(std.mem.indexOf(u8, script, sources_line) != null);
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
    try std.testing.expectEqualStrings("/xdg/tigerweb", try cache_path(arena, .{
        .override = null,
        .xdg_cache_home = "/xdg",
        .home = "/home/u",
        .os = .linux,
    }));
    // A relative XDG_CACHE_HOME is invalid and ignored.
    try std.testing.expectEqualStrings("/home/u/.cache/tigerweb", try cache_path(arena, .{
        .override = null,
        .xdg_cache_home = "relative",
        .home = "/home/u",
        .os = .linux,
    }));
    try std.testing.expectEqualStrings("/Users/u/Library/Caches/tigerweb", try cache_path(arena, .{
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

test "compiler_install: an archive with the wrong hash is not unpacked" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const wrong = "0" ** 64;
    try std.testing.expectError(
        error.CompilerChecksumMismatch,
        compiler_install(tmp.dir, "zig-test", "not the archive", wrong),
    );

    var entries = tmp.dir.iterate();
    try std.testing.expectEqual(@as(?std.fs.Dir.Entry, null), try entries.next());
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
