//! What `kissly check` needs in a project to run a page's own code
//! (`check_pages.zig`), and whether it needs it: the program of the
//! pages (`packages/pages`), written out of the CLI into
//! `framework/pages/`, and its one dependency, jsdom, which npm installs
//! there from the lockfile this repository commits.
//!
//! Only a project with a test that opens a page, or looks for an element
//! of one (`shows #booking "Cancelled"`), gets any of it, the first
//! time `check` plays such a test (`wanted`): 29 packages, 23 MB, in `framework/`,
//! which is no part of the project's own packages and never of a server.
//! They are installed again only when the lockfile the CLI carries is
//! another: a new `kissly`.

const std = @import("std");
const check_folders = @import("check_folders.zig");
const command_error = @import("command_error.zig");
const working = @import("working.zig");
const assert = std.debug.assert;

/// The most bytes read of one test's file, to see whether it opens a
/// page: as much as `check` reads of one (`check_steps.zig`).
const test_size_max = 2 * 1024 * 1024;

/// The most files of tests and lists that are read: more than `check`
/// plays of both (`check_steps.zig`, `tests_max`, `lists_max`).
const files_max = 4096;

pub const dir = "framework/pages";

/// How `check` starts the pages' process, from the project's folder.
pub const command = "exec node " ++ dir ++ "/src/pages.mjs";

/// The lockfile the packages there were installed from: beside them, so
/// that removing `node_modules` installs them again.
const installed_path = dir ++ "/node_modules/.framework-installed";

pub const File = struct { path: []const u8, content: []const u8 };

pub const Refused = union(enum) {
    /// No `npm` on the PATH.
    npm,
    /// `npm ci` ended with this code, and has said why.
    install_failed: u32,
};

/// The words that make a step one of a page, after the person's name.
const page_words = [_][]const u8{ "opens", "clicks", "types", "sees" };

/// The words under a step that look at its page: for a text in quotes,
/// with no program; for an element, with the pages' own.
const has_words = [_][]const u8{ "shows", "hides" };

/// Whether a test this command plays has a step on a page: one of the
/// tests named (`named`), or of all the project's when none is named, or
/// a list of steps, which any of them may play. So a project pays for its
/// page tests in the runs that play them, and a test that opens no page
/// can be run by its name where nothing can be installed. Read as text,
/// a line at a time: a file `check` then refuses is refused there, with
/// its place.
pub fn wanted(arena: std.mem.Allocator, named: []const []const u8) !bool {
    const cwd = std.fs.cwd();
    for (named) |path| {
        const text = cwd.readFileAlloc(arena, path, test_size_max) catch continue;
        if (text_wants(text)) return true;
    }
    // What cannot be read, and is too many, is the program's to say that
    // plays them.
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    for (check_folders.list(arena) catch return false) |folder| {
        for ([_][]const u8{ ".steps", ".test" }) |ending| {
            const written = std.mem.eql(u8, ending, ".test");
            if (written and named.len > 0) continue;
            check_folders.files_add(arena, &paths, folder, ending, files_max) catch return false;
        }
    }
    for (paths.items) |path| {
        const text = cwd.readFileAlloc(arena, path, test_size_max) catch continue;
        if (text_wants(text)) return true;
    }
    return false;
}

fn text_wants(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        const first = words.next() orelse continue;
        // `test: ann sees the page` is a name, and no step.
        if (first[first.len - 1] == ':') continue;
        const second = words.next() orelse continue;
        for (page_words) |word| {
            if (std.mem.eql(u8, second, word)) return true;
        }
        // `shows #booking "Cancelled"`: an element is looked for by the
        // same program, of a page nobody opened too (`check_has.zig`).
        for (has_words) |word| {
            if (std.mem.eql(u8, first, word) and second[0] != '"') return true;
        }
    }
    return false;
}

/// Write the program of the pages into the project, and install what it
/// runs on when that is not there or is another version's. `lock` is the
/// lockfile among `files`. Null when it is ready.
pub fn ready(
    arena: std.mem.Allocator,
    files: []const File,
    lock: []const u8,
    environment: *const std.process.EnvMap,
) !?Refused {
    assert(files.len > 0);
    assert(lock.len > 0);
    const cwd = std.fs.cwd();
    try cwd.makePath(dir ++ "/src");
    for (files) |file| {
        assert(std.mem.startsWith(u8, file.path, dir ++ "/"));
        var atomic = try cwd.atomicFile(file.path, .{});
        defer atomic.deinit();

        try atomic.file.writeAll(file.content);
        try atomic.finish();
    }
    if (cwd.readFileAlloc(arena, installed_path, lock.len + 1)) |installed| {
        if (std.mem.eql(u8, installed, lock)) return null;
    } else |_| {}

    var watched: working.Watched = undefined;
    watched.start_said(.{
        .doing = "installing what runs a page under `check` (jsdom, 23 MB, once)",
        .did = "installed what runs a page",
    }, null);
    defer watched.stop();

    // From the lockfile alone, and no package's own script is run.
    var child = std.process.Child.init(&.{
        "npm",       "ci",               "--prefer-offline", "--no-audit",
        "--no-fund", "--ignore-scripts",
    }, arena);
    child.cwd = dir;
    child.env_map = environment;
    child.stdout_behavior = .Ignore;
    const term = child.spawnAndWait() catch |err| switch (err) {
        error.FileNotFound => return .npm,
        else => return err,
    };
    const code: u32 = if (term == .Exited) term.Exited else 1;
    if (code != 0) return .{ .install_failed = code };
    try cwd.writeFile(.{ .sub_path = installed_path, .data = lock });
    watched.end();
    return null;
}

pub fn write(writer: anytype, refused: Refused) !void {
    const title = "what runs a page under `check` could not be installed\n" ++
        "  --> " ++ dir ++ "\n";
    const rest = "  = why: a test that opens a page (`opens`) runs the page's own script in " ++
        "node, on the package jsdom, which only `check` uses\n" ++
        "  = help: it is downloaded once; with no network, run `kissly check` where there " ++
        "is one. A test that opens no page is run without it, by its name: `kissly check " ++
        "tests/<name>.test`\n";
    try switch (refused) {
        .npm => command_error.write(writer, .pages_uninstalled, title ++
            "  = cause: there is no `npm` here\n" ++ rest, .{}),
        .install_failed => |code| command_error.write(writer, .pages_uninstalled, title ++
            "  = cause: `npm ci` ended with code {d}, and said why above\n" ++ rest, .{code}),
    };
}

test "text_wants: a step on a page, and no other line" {
    try std.testing.expect(text_wants("test: a\nann opens /orders\n    -> list_orders ok\n"));
    try std.testing.expect(text_wants("ann sees\n    shows \"x\"\n"));
    try std.testing.expect(text_wants("  ann clicks \"Pay\" in #order\n"));
    try std.testing.expect(text_wants("ann types \"a\" in \"Name\"\r\n"));
    try std.testing.expect(!text_wants("test: ann opens the page\nann GET /orders\n"));
    try std.testing.expect(!text_wants("test: sees\nann POST /a {\"note\": \"he sees it\"}\n"));
    try std.testing.expect(!text_wants(""));
    // A line that looks for an element, of a request's answer too.
    const get = "test: a\nann GET /orders\n    -> list_orders ok\n";
    try std.testing.expect(text_wants(get ++ "    shows #order \"Paid\"\n"));
    try std.testing.expect(text_wants(get ++ "\thides  button:disabled\r\n"));
    try std.testing.expect(text_wants(get ++ "    shows 3 #rooms li\n"));
    try std.testing.expect(!text_wants(get ++ "    shows \"#order\"\n    hides \"3 li\"\n"));
    try std.testing.expect(!text_wants("test: shows #order\nann POST /a {\"a\": \"shows #b\"}\n"));
    try std.testing.expect(!text_wants(get ++ "    shows\n    hides\n"));
}
