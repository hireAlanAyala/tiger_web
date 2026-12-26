//! The check of the hand-written documentation against the code: the
//! website's chapters (site/docs) and the guide (docs/guide). What a
//! page says in these three forms must exist:
//!
//! - a flag, `--name`: one `tiger-web` takes (`reference.flags`);
//! - a build error, `error[name]`: a kind the build has
//!   (`build_diagnostic.Kind`);
//! - a number with its unit, `4,096 bytes`, `5 seconds`, `64 KB`: the
//!   value of a limit (`framework/limits.zig`).
//!
//! A mention that does not is an error naming the file and line; there
//! are no warnings. `./zig/zig build tidy` runs it (so `ci -- smoke` and
//! the gates do), from the repository's root.
//!
//! And on the pages whose code a reader copies (`code_pages`), each block
//! of code is one a test runs: its text, whole, is in one of the files
//! that test builds.
//!
//! What is checked is only that the thing exists, not that the sentence
//! around it is true: `5 seconds` passes wherever it is written. What
//! is not checked at all: a count with no unit ("up to 16"), a
//! directive's value written without a space (`// timeout 30s`, any
//! value in its range), and the names of commands.
//!
//! A page also says things in these forms that are not the framework's:
//! another program's flag, a measurement, the size of a field. Each is
//! named below with what it is, and each entry must still be met by
//! its page: one that no longer is, is an error too, so the lists
//! cannot outlive what they excuse.

const std = @import("std");
const assert = std.debug.assert;

const build_diagnostic = @import("build_diagnostic.zig");
const reference = @import("reference.zig");
const limits = reference.limits;

/// The directories read, every `.md` under them.
const roots = [_][]const u8{ "docs/guide", "site/docs" };

/// Pages written from the code: they are what the others are read
/// against.
const generated = reference.pages ++ [_][]const u8{"docs/guide/build-errors.md"};

/// Flags of other programs that the pages name.
const flags_foreign = [_]struct { flag: []const u8, whose: []const u8 }{
    .{ .flag = "--security-opt", .whose = "docker run" },
    .{ .flag = "--inspect-brk", .whose = "node" },
    .{ .flag = "--import", .whose = "node" },
    .{ .flag = "--image", .whose = "CSS: a custom property" },
    .{ .flag = "--no", .whose = "tsc: --noEmit, read up to its capital" },
};

/// What a mention is, when it is not the framework's.
const Excused = struct {
    path: []const u8,
    /// The mention as the page writes it.
    text: []const u8,
    why: []const u8,
};

/// Pages whose numbers are not read: every one would be excused.
const numbers_unread = [_]struct { path: []const u8, why: []const u8 }{
    .{
        .path = "docs/guide/sidecar-protocol.md",
        .why = "the wire format: its byte counts are the sizes of fields, which the " ++
            "cross-language vectors check",
    },
};

const measurement = "a measurement";
const field_size = "the size of a field, not a limit";
const example = "an example's own value";
const derived = "worked out from limits (a sum, a product or a spread of them), not one itself";
const tick = "the server's tick, the grain a CALL's time is counted in";

const excused = [_]Excused{
    .{ .path = "docs/guide/assets.md", .text = "16 bytes", .why = field_size },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "49 MB", .why = measurement },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "340 MB", .why = measurement },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "132 MiB", .why = derived },
    .{ .path = "docs/guide/build-dev-deploy.md", .text = "11 MB", .why = measurement },
    .{ .path = "docs/guide/failures.md", .text = "10 ms", .why = tick },
    .{ .path = "docs/guide/failures.md", .text = "30 ms", .why = example },
    .{ .path = "docs/guide/failures.md", .text = "132 MiB", .why = derived },
    .{ .path = "docs/guide/failures.md", .text = "516 KiB", .why = derived },
    .{ .path = "docs/guide/failures.md", .text = "131 bytes", .why = example },
    .{ .path = "docs/guide/failures.md", .text = "0 bytes", .why = example },
    .{ .path = "docs/guide/failures.md", .text = "15000 bytes", .why = example },
    .{ .path = "docs/guide/failures.md", .text = "47 bytes", .why = example },
    .{ .path = "docs/guide/live-partial-updates.md", .text = "5 ms", .why = measurement },
    .{ .path = "docs/guide/live-partial-updates.md", .text = "1.3 seconds", .why = measurement },
    .{ .path = "docs/guide/live-partial-updates.md", .text = "72 seconds", .why = derived },
    .{ .path = "docs/guide/live-partial-updates.md", .text = "8 bytes", .why = field_size },
    .{ .path = "docs/guide/live-partial-updates.md", .text = "2 KB", .why = derived },
    .{ .path = "docs/guide/live-partial-updates.md", .text = "70 seconds", .why = derived },
    .{ .path = "docs/guide/scaling.md", .text = "50MB", .why = example },
    .{ .path = "docs/guide/scaling.md", .text = "5KB", .why = example },
    .{ .path = "docs/guide/where-a-rule-goes.md", .text = "10 ms", .why = tick },
    .{ .path = "docs/guide/where-a-rule-goes.md", .text = "1.4 seconds", .why = measurement },
    .{ .path = "docs/guide/where-a-rule-goes.md", .text = "1 ms", .why = example },
    .{ .path = "docs/guide/workers.md", .text = "4,080 bytes", .why = derived },
    .{
        .path = "site/docs/13-dev-tools-and-the-cli.md",
        .text = "error[K012]",
        .why = "the website's picture of an error, drawn before the build's errors had names",
    },
};

/// Files `zig build test-project` builds and runs in a browser
/// (`project_tests_first_app.zig`): the scaffold and the guide's app.
const code_files = [_][]const u8{
    "templates/ts/src/list_items.ts",
    "templates/ts/src/create_item.ts",
    "examples/first-app/schema.sql",
    "examples/first-app/migrations/0002_add_votes.sql",
    "examples/first-app/migrations/0003_add_items_by_age.sql",
    "examples/first-app/src/list_items.ts",
    "examples/first-app/src/add_vote.ts",
    "examples/first-app/src/browse_items.ts",
};

/// Pages whose blocks of `code_languages` are taken from `code_files`.
/// A block of no language is a command or what one prints.
const code_pages = [_][]const u8{
    "docs/guide/your-first-app.md",
    "docs/guide/pagination.md",
};
const code_languages = [_][]const u8{ "ts", "js", "html", "sql" };

/// How many times each entry of the lists above was met.
var flags_foreign_met = [_]u32{0} ** flags_foreign.len;
var excused_met = [_]u32{0} ** excused.len;

var errors_count: u32 = 0;

fn fail(path: []const u8, line_number: u32, comptime format: []const u8, arguments: anytype) void {
    const stderr = std.io.getStdErr().writer();
    stderr.print("{s}:{d}: error: ", .{ path, line_number }) catch {};
    stderr.print(format ++ "\n", arguments) catch {};
    errors_count += 1;
}

fn excused_find(path: []const u8, text: []const u8) bool {
    for (excused, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.path, path) and std.mem.eql(u8, entry.text, text)) {
            excused_met[index] += 1;
            return true;
        }
    }
    return false;
}

// =====================================================================
// Numbers with a unit
// =====================================================================

const Dimension = enum { bytes, milliseconds };

const UnitWord = struct {
    word: []const u8,
    dimension: Dimension,
    size: u64,
    /// A unit prose rounds to: `64 KB` for 65,535 bytes.
    rounded: bool = false,
};

const unit_words = [_]UnitWord{
    .{ .word = "byte", .dimension = .bytes, .size = 1 },
    .{ .word = "bytes", .dimension = .bytes, .size = 1 },
    .{ .word = "KB", .dimension = .bytes, .size = 1024, .rounded = true },
    .{ .word = "KiB", .dimension = .bytes, .size = 1024, .rounded = true },
    .{ .word = "MB", .dimension = .bytes, .size = 1024 * 1024, .rounded = true },
    .{ .word = "MiB", .dimension = .bytes, .size = 1024 * 1024, .rounded = true },
    .{ .word = "GB", .dimension = .bytes, .size = 1024 * 1024 * 1024, .rounded = true },
    .{ .word = "GiB", .dimension = .bytes, .size = 1024 * 1024 * 1024, .rounded = true },
    .{ .word = "ms", .dimension = .milliseconds, .size = 1 },
    .{ .word = "s", .dimension = .milliseconds, .size = std.time.ms_per_s },
    .{ .word = "second", .dimension = .milliseconds, .size = std.time.ms_per_s },
    .{ .word = "seconds", .dimension = .milliseconds, .size = std.time.ms_per_s },
    .{ .word = "minute", .dimension = .milliseconds, .size = std.time.ms_per_min },
    .{ .word = "minutes", .dimension = .milliseconds, .size = std.time.ms_per_min },
    .{ .word = "hour", .dimension = .milliseconds, .size = std.time.ms_per_hour },
    .{ .word = "hours", .dimension = .milliseconds, .size = std.time.ms_per_hour },
    .{ .word = "day", .dimension = .milliseconds, .size = std.time.ms_per_day },
    .{ .word = "days", .dimension = .milliseconds, .size = std.time.ms_per_day },
};

/// A number and its unit as a line writes them.
const Mention = struct {
    text: []const u8,
    /// Null for a number that is not whole (`1.5 seconds`): no limit is.
    number: ?u64,
    unit: UnitWord,
};

/// The numbers with a unit in a line: digits (with commas, or a
/// point), a space or a hyphen, then a unit's word. Without the space
/// only the byte units count (`256KB`): `30s` and `5m` are a
/// directive's values. Digits that end a name (`UTF-8`) are not a
/// number.
const MentionIterator = struct {
    line: []const u8,
    index: usize = 0,

    fn next(iterator: *MentionIterator) ?Mention {
        const line = iterator.line;
        while (iterator.index < line.len) {
            const start = iterator.index;
            if (!std.ascii.isDigit(line[start]) or
                (start > 0 and (std.ascii.isAlphanumeric(line[start - 1]) or
                    line[start - 1] == '.' or line[start - 1] == ',' or line[start - 1] == '_' or
                    line[start - 1] == '-')))
            {
                iterator.index += 1;
                continue;
            }
            var end = start;
            var whole = true;
            var number: u64 = 0;
            while (end < line.len) : (end += 1) {
                const char = line[end];
                if (std.ascii.isDigit(char)) {
                    number = number *| 10 +| (char - '0');
                } else if (end + 1 < line.len and std.ascii.isDigit(line[end + 1]) and
                    (char == ',' or char == '.'))
                {
                    if (char == '.') whole = false;
                } else break;
            }
            iterator.index = end;
            const spaced = end < line.len and (line[end] == ' ' or line[end] == '-');
            const word_start = end + @intFromBool(spaced);
            var word_end = word_start;
            while (word_end < line.len and std.ascii.isAlphabetic(line[word_end])) word_end += 1;
            assert(start < end);
            assert(end <= word_start);
            const word = line[word_start..word_end];
            for (unit_words) |unit| {
                if (!std.mem.eql(u8, unit.word, word)) continue;
                if (!spaced and !unit.rounded) continue;
                iterator.index = word_end;
                return .{
                    .text = line[start..word_end],
                    .number = if (whole) number else null,
                    .unit = unit,
                };
            }
        }
        return null;
    }
};

/// Whether a limit has the value a mention says.
fn limit_exists(mention: Mention) bool {
    assert(mention.unit.size > 0);
    const number = mention.number orelse return false;
    for (limits.met) |limit| {
        const dimension: Dimension = switch (limit.unit) {
            .count => continue,
            .bytes => .bytes,
            .milliseconds => .milliseconds,
        };
        if (dimension != mention.unit.dimension) continue;
        if (limit.value == number *| mention.unit.size) return true;
        if (mention.unit.rounded and
            (limit.value + mention.unit.size / 2) / mention.unit.size == number) return true;
    }
    return false;
}

// =====================================================================
// A page
// =====================================================================

fn page_check(path: []const u8, text: []const u8) void {
    assert(!generated_page(path));
    const numbers_read = for (numbers_unread) |entry| {
        if (std.mem.eql(u8, entry.path, path)) break false;
    } else true;

    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_number: u32 = 0;
    while (lines.next()) |line| {
        line_number += 1;

        var flag_iterator: reference.FlagIterator = .{ .text = line };
        flags: while (flag_iterator.next()) |flag| {
            for (reference.flags) |known| {
                if (std.mem.eql(u8, known, flag)) continue :flags;
            }
            for (flags_foreign, 0..) |foreign, index| {
                if (std.mem.eql(u8, foreign.flag, flag)) {
                    flags_foreign_met[index] += 1;
                    continue :flags;
                }
            }
            fail(path, line_number, "{s} is not a flag of tiger-web " ++
                "(docs/guide/reference-cli.md). Another program's flag is named in " ++
                "`flags_foreign`, src/docs_check.zig", .{flag});
        }

        var rest = line;
        while (std.mem.indexOf(u8, rest, "error[")) |at| {
            const name_start = at + "error[".len;
            const name_end = std.mem.indexOfScalarPos(u8, rest, name_start, ']') orelse break;
            const name = rest[name_start..name_end];
            const mention = rest[at .. name_end + 1];
            rest = rest[name_end..];
            // The form itself, `error[kind]: title`.
            if (std.mem.eql(u8, name, "kind")) continue;
            if (std.meta.stringToEnum(build_diagnostic.Kind, name) != null) continue;
            if (excused_find(path, mention)) continue;
            fail(path, line_number, "{s}: the build has no error of that name " ++
                "(docs/guide/build-errors.md)", .{mention});
        }

        if (!numbers_read) continue;
        var mentions: MentionIterator = .{ .line = line };
        while (mentions.next()) |mention| {
            if (limit_exists(mention)) continue;
            if (excused_find(path, mention.text)) continue;
            fail(path, line_number, "{s} is not the value of a limit " ++
                "(docs/guide/reference-limits.md). A number that is not a limit is named in " ++
                "`excused`, src/docs_check.zig, with what it is", .{mention.text});
        }
    }
}

/// Each block of code of a page of `code_pages` is in one of `files`, as
/// it is written.
fn code_check(path: []const u8, text: []const u8, files: []const []const u8) void {
    assert(files.len > 0);
    const fence = "```";
    var blocks: u32 = 0;
    var line_number: u32 = 1;
    var rest = text;
    while (std.mem.indexOf(u8, rest, "\n" ++ fence)) |at| {
        const language_start = at + 1 + fence.len;
        const language_end = std.mem.indexOfScalarPos(u8, rest, language_start, '\n') orelse break;
        const code_start = language_end + 1;
        const code_end = std.mem.indexOfPos(u8, rest, language_end, "\n" ++ fence) orelse {
            return fail(path, line_number, "a block of code is not closed", .{});
        };
        line_number += @intCast(std.mem.count(u8, rest[0..code_start], "\n"));
        const language = rest[language_start..language_end];
        // With the line end before the fence: whole lines.
        const code = rest[@min(code_start, code_end + 1) .. code_end + 1];
        const read = for (code_languages) |known| {
            if (std.mem.eql(u8, known, language)) break true;
        } else false;
        if (read) {
            blocks += 1;
            const found = for (files) |file| {
                if (std.mem.indexOf(u8, file, code) != null) break true;
            } else false;
            if (!found) fail(path, line_number, "this code is in no file that a test runs " ++
                "(`code_files`, src/docs_check.zig): take it from one", .{});
        }
        line_number += @intCast(std.mem.count(u8, rest[code_start .. code_end + 1], "\n"));
        const fence_end = code_end + 1 + fence.len;
        rest = rest[fence_end..];
    }
    if (blocks == 0) fail(path, line_number, "no block of code was read", .{});
}

fn generated_page(path: []const u8) bool {
    for (generated) |other| {
        if (std.mem.eql(u8, other, path)) return true;
    }
    return false;
}

fn less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn main() !void {
    var arena_instance = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    var paths = std.ArrayList([]const u8).init(arena);
    for (roots) |root| {
        var directory = try std.fs.cwd().openDir(root, .{ .iterate = true });
        defer directory.close();

        var walker = try directory.walk(arena);
        while (try walker.next()) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.path, ".md")) continue;
            const path = try std.fs.path.join(arena, &.{ root, entry.path });
            if (!generated_page(path)) try paths.append(path);
        }
    }
    std.mem.sort([]const u8, paths.items, {}, less_than);
    // The chapters and the guide are there: a check that read nothing
    // has checked nothing.
    assert(paths.items.len >= roots.len);
    // Every generated page is where this says it is.
    for (generated) |path| try std.fs.cwd().access(path, .{});

    for (paths.items) |path| {
        const text = try std.fs.cwd().readFileAlloc(arena, path, 1024 * 1024);
        page_check(path, text);
    }

    var files: [code_files.len][]const u8 = undefined;
    for (code_files, &files) |path, *file| {
        file.* = try std.fs.cwd().readFileAlloc(arena, path, 1024 * 1024);
    }
    for (code_pages) |path| {
        code_check(path, try std.fs.cwd().readFileAlloc(arena, path, 1024 * 1024), &files);
    }

    const stderr = std.io.getStdErr().writer();
    for (flags_foreign, flags_foreign_met) |foreign, met| {
        if (met > 0) continue;
        errors_count += 1;
        try stderr.print("src/docs_check.zig: error: `flags_foreign` names {s} ({s}), which " ++
            "no page names any more: remove it\n", .{ foreign.flag, foreign.whose });
    }
    for (excused, excused_met) |entry, met| {
        if (met > 0) continue;
        errors_count += 1;
        try stderr.print("src/docs_check.zig: error: `excused` names \"{s}\" in {s}, which " ++
            "that page does not say any more: remove it\n", .{ entry.text, entry.path });
    }
    for (numbers_unread) |entry| try std.fs.cwd().access(entry.path, .{});
    if (errors_count > 0) {
        try stderr.print("{d} error(s) in {d} pages read\n", .{ errors_count, paths.items.len });
        std.process.exit(1);
    }
}

fn mentions_expect(line: []const u8, expected: []const []const u8) !void {
    var mentions: MentionIterator = .{ .line = line };
    for (expected) |text| try std.testing.expectEqualStrings(text, mentions.next().?.text);
    try std.testing.expect(mentions.next() == null);
}

test "docs_check: the numbers with a unit in a line" {
    try mentions_expect(
        "up to 4,096 bytes, 5 seconds or a 16-byte id; 256KB, 1.5 seconds, 10 s",
        &.{ "4,096 bytes", "5 seconds", "16-byte", "256KB", "1.5 seconds", "10 s" },
    );
    // A directive's value, a version, an identifier, a count.
    try mentions_expect("// timeout 30s, every 5m; v1.2, sha256, ?1, 16 queries", &.{});
    try mentions_expect("64 characters' worth of UTF-8 bytes", &.{});
}

test "docs_check: a block of code is in a file, or is said not to be" {
    const files = [_][]const u8{"first\nsecond\n"};
    // Passes with nothing said: a failure would be printed and counted.
    const before = errors_count;
    code_check("page.md", "Text.\n\n```\na command\n```\n\n```ts\nsecond\n```\n", &files);
    try std.testing.expectEqual(before, errors_count);
}

test "docs_check: a mention is a limit's value or it is not" {
    const cases = [_]struct { []const u8, bool }{
        .{ "4,096 bytes", true },
        .{ "4 KB", true },
        .{ "64 KB", true }, // 65,535 bytes, rounded.
        .{ "256 KiB", true },
        .{ "5 seconds", true },
        .{ "10 minutes", true },
        .{ "24 hours", true },
        .{ "30 days", true },
        .{ "500 ms", true },
        .{ "6 seconds", false },
        .{ "1.5 seconds", false },
        .{ "3 KB", false },
        .{ "4,097 bytes", false },
    };
    for (cases) |case| {
        var mentions: MentionIterator = .{ .line = case[0] };
        try std.testing.expectEqual(case[1], limit_exists(mentions.next().?));
    }
}
