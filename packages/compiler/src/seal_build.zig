//! A build is ended: every file it said it is made of is named, and each was
//! read by the Kissly the build is of; so are the numbers of its actions, and
//! what follows from more than one file. Its generated files are made here, of
//! the facts of all of them and of one text, and are kept with it. From here
//! on it is shown, and takes nothing more.

const std = @import("std");
const assert = std.debug.assert;
const t = @import("kissly");

const facts = @import("compile_facts.zig");
const emit = @import("compile_emit.zig");
const files_made = @import("compile_files.zig");
const limits = @import("limits.zig");

pub const Status = enum {
    ok,
    /// Both generated files are, byte for byte, the ones the caller holds.
    ok_held,
    exists,
    inputs_differ,
    build_unknown,
    malformed,
    made_by_other,
    names_short,
    files_missing,
    inputs_missing,
    input_damaged,
    not_emittable,
    too_large,
};

const BuildRow = struct {
    build: i64,
    made_by: i64,
    zig: u8,
    files: u32,
    plans: u32,
    sealed: bool,
    named: u32,
    named_plans: u32,
    /// Whether it named the numbers of its actions.
    named_operations: bool,
    /// Of what the build named, what nobody has read as it reads it.
    unread: u32,
    /// Whether a sealed build was made with these options.
    options_same: bool,
    /// What the rows below take, were all of them given.
    bytes: i64,
};
const FileRow = struct {
    version: i64,
    path: []const u8,
    text_hash: []const u8,
    language: u8,
    bytes: u32,
    facts_hash: []const u8,
};
const PieceRow = struct { part: u32, part_bytes: t.Blob };

pub const Prefetch = struct {
    build: ?BuildRow,
    /// The build's readings by their names, those of no file too, and the
    /// facts of each in their order. Like the pieces, none when they are more
    /// than is given at once.
    files: []const FileRow,
    facts: []const facts.Row,
    pieces: []const PieceRow,
};
/// `options` is the hash of the text `:options`, which is sent in pieces and
/// checked as a file's is (`check_text`).
pub const Data = struct {
    options: []const u8,
    /// The hashes of two generated files the caller has, of an earlier build:
    /// both or neither. When they are this build's, nobody need fetch them.
    held_project: ?[]const u8 = null,
    held_manifest: ?[]const u8 = null,
};

pub const Request = t.RequestContext(Data);
pub const Context = t.HandlerContext(Prefetch, Data, Status);

/// Room to read a request's body in: three hashes.
const body_memory = 4096;

/// What a row takes of an action's room beside its texts: nine bytes for a
/// number, three for a text.
const file_row_bytes = 3 * 9 + 3 * 3 + 2 * 32;
const fact_row_bytes = 11 * 9 + 3 * 3;
const piece_row_bytes = 9 + 3;

comptime {
    // The numbers in the SQL below, and its LIMITs.
    assert(file_row_bytes == 100);
    assert(fact_row_bytes == 108);
    assert(piece_row_bytes == 12);
    assert(limits.seal_bytes_max == 150_000);
    assert(limits.seal_bytes_max / file_row_bytes == 1500);
    assert(limits.seal_bytes_max / fact_row_bytes == 1388);
    // Every piece of the text but the last is whole.
    assert(limits.seal_bytes_max / limits.piece_bytes + 1 == 13);
}

// [route] .seal_build
// match POST /builds/:id/seal
pub fn route(params: t.RouteParams, body: []const u8) ?t.Message {
    var buffer: [body_memory]u8 = undefined;
    var memory = std.heap.FixedBufferAllocator.init(&buffer);
    const sent = std.json.parseFromSliceLeaky(Data, memory.allocator(), body, .{}) catch
        return null;
    return t.Message.init(.seal_build, params.get("id"), sent);
}

/// The readings a build named, each as the build reads it.
const readings_sql =
    "FROM builds JOIN named ON named.build = builds.build JOIN files " ++
    "ON files.path = named.path AND files.text_hash = named.text_hash " ++
    "AND files.made_by = builds.made_by AND files.zig = builds.zig ";

/// The pieces that were joined and hashed when the text was checked.
const pieces_sql =
    "FROM texts JOIN pieces ON pieces.build = texts.build " ++
    "AND pieces.text_hash = texts.text_hash AND pieces.part < texts.parts " ++
    "WHERE texts.text_hash = ?2 ";

/// What the rows of the files, the facts and the pieces take.
const bytes_sql =
    "((SELECT coalesce(sum(100 + octet_length(files.path)), 0) " ++ readings_sql ++
    "WHERE builds.id = ?1) + (SELECT coalesce(sum(108 + octet_length(facts.action) " ++
    "+ octet_length(facts.name) + octet_length(facts.text)), 0) " ++ readings_sql ++
    "JOIN facts ON facts.version = files.version WHERE builds.id = ?1) " ++
    "+ (SELECT coalesce(sum(12 + octet_length(part_bytes)), 0) " ++ pieces_sql ++ "))";

// [prefetch] .seal_build
pub fn prefetch(ctx: Request, storage: *t.Storage) t.Queries(Prefetch) {
    return .{
        .build = storage.query(
            BuildRow,
            "SELECT build, made_by, zig, files, plans, sealed, " ++
                "(SELECT count(*) FROM named WHERE named.build = builds.build " ++
                "AND substr(path, 1, 1) <> ':') AS named, " ++
                "(SELECT count(*) FROM named WHERE named.build = builds.build " ++
                "AND substr(path, 1, 6) = ':plan/') AS named_plans, " ++
                "EXISTS (SELECT 1 FROM named WHERE named.build = builds.build " ++
                "AND path = ':operations') AS named_operations, " ++
                "(SELECT count(*) FROM named WHERE named.build = builds.build " ++
                "AND named.path <> ':options' AND NOT EXISTS (" ++
                "SELECT 1 FROM files WHERE files.path = named.path " ++
                "AND files.text_hash = named.text_hash " ++
                "AND files.made_by = builds.made_by AND files.zig = builds.zig)) AS unread, " ++
                "EXISTS (SELECT 1 FROM named WHERE named.build = builds.build " ++
                "AND path = ':options' AND text_hash = ?2) AS options_same, " ++
                bytes_sql ++ " AS bytes FROM builds WHERE id = ?1",
            .{ ctx.id, ctx.data.options },
        ),
        .files = storage.query_all(
            FileRow,
            1500,
            "SELECT files.version, files.path, files.text_hash, files.language, " ++
                "files.bytes, files.facts_hash " ++ readings_sql ++
                "WHERE builds.id = ?1 AND builds.sealed = 0 AND " ++ bytes_sql ++
                " <= 150000 ORDER BY named.path LIMIT 1500",
            .{ ctx.id, ctx.data.options },
        ),
        .facts = storage.query_all(
            facts.Row,
            1388,
            "SELECT facts.version, seq, kind, lifecycle, how, flags, under, start, \"end\", " ++
                "line, number, action, name, text " ++ readings_sql ++
                "JOIN facts ON facts.version = files.version " ++
                "WHERE builds.id = ?1 AND builds.sealed = 0 AND " ++ bytes_sql ++
                " <= 150000 ORDER BY named.path, seq LIMIT 1388",
            .{ ctx.id, ctx.data.options },
        ),
        .pieces = storage.query_all(
            PieceRow,
            13,
            "SELECT part, part_bytes " ++ pieces_sql ++ "AND " ++ bytes_sql ++
                " <= 150000 ORDER BY part LIMIT 13",
            .{ ctx.id, ctx.data.options },
        ),
    };
}

// [handle] .seal_build
pub fn handle(ctx: Context, db: *t.Db) t.HandleResult {
    const data = ctx.data;
    const build = ctx.prefetched.build orelse return .{ .status = .build_unknown };
    build_check(&build);
    if (!hashes_valid(&data)) return .{ .status = .malformed };
    // The same request again, whose answer was lost. What it asked for holds,
    // and no action takes a row away.
    if (build.sealed) {
        assert(build.named == build.files);
        assert(build.unread == 0);
        if (!build.options_same) return .{ .status = .inputs_differ };
        return .{ .status = .exists };
    }
    assert(!build.options_same);
    // A build begun before this Kissly was put in the other's place.
    if (build.made_by != facts.made_by()) return .{ .status = .made_by_other };
    // Rule 8: a build ends with everything it said it has, named and read.
    if (build.named < build.files) return .{ .status = .names_short };
    if (build.named_plans < build.plans) return .{ .status = .names_short };
    if (!build.named_operations) return .{ .status = .names_short };
    if (build.unread > 0) return .{ .status = .files_missing };
    assert(build.named == build.files);
    if (build.bytes > limits.seal_bytes_max) return .{ .status = .too_large };

    // Emptied when the action ends. What is made in it follows from rows of at
    // most 150,000 bytes.
    var memory = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer memory.deinit();

    const arena = memory.allocator();
    const made = files_of(arena, &build, &ctx.prefetched, &data) catch |err| switch (err) {
        error.OutOfMemory => @panic("no memory for the files of a build"),
        error.InputsMissing => return .{ .status = .inputs_missing },
    };
    const texts = switch (made) {
        .made => |texts| texts,
        .input_damaged => return .{ .status = .input_damaged },
        .not_emittable => return .{ .status = .not_emittable },
        .too_large => return .{ .status = .too_large },
    };
    // Rule 9: a build says what it was made of.
    db.execute(
        "INSERT INTO named (build, path, text_hash) SELECT build, ':options', ?2 " ++
            "FROM builds WHERE id = ?1 AND sealed = 0",
        .{ ctx.id, data.options },
        .{ .rows = 1 },
    );
    for (outputs_of(arena, &texts)) |*output| {
        db.execute(
            "INSERT INTO outputs (build, path, part, text) SELECT build, ?2, ?3, ?4 " ++
                "FROM builds WHERE id = ?1 AND sealed = 0",
            .{ ctx.id, output.name, output.part, output.text },
            .{ .rows = 1 },
        );
    }
    // Rule 2: the one row that is ever changed, once and from 0 to 1. It is
    // the last write of a build: every action that writes asks for 0.
    db.execute(
        "UPDATE builds SET sealed = 1 WHERE id = ?1 AND sealed = 0",
        .{ctx.id},
        .{ .rows = 1 },
    );
    // Said of what was made, whatever the caller thinks has changed. It is
    // `ok` said with more: a render is given no more than a status.
    const project_held = is_held(data.held_project, texts.project);
    if (project_held and is_held(data.held_manifest, texts.manifest)) {
        return .{ .status = .ok_held, .keep = true };
    }
    return .{ .status = .ok };
}

/// Whether the text made is the one the caller has.
fn is_held(hash: ?[]const u8, made: []const u8) bool {
    return std.mem.eql(u8, hash orelse return false, &limits.hash_of(made));
}

fn hashes_valid(data: *const Data) bool {
    if (!limits.hash_valid(data.options)) return false;
    if ((data.held_project == null) != (data.held_manifest == null)) return false;
    for ([_]?[]const u8{ data.held_project, data.held_manifest }) |hash| {
        if (!limits.hash_valid(hash orelse continue)) return false;
    }
    return true;
}

/// What `start_build` and `name_files` let in.
fn build_check(build: *const BuildRow) void {
    assert(build.build > 0);
    assert(build.zig >= 1);
    assert(build.zig <= 2);
    assert(build.named <= build.files);
    assert(build.named_plans <= build.plans);
    assert(build.unread <= build.named + build.named_plans + 1);
    assert(build.bytes >= 0);
}

/// The generated files, of every row.
fn files_of(
    arena: std.mem.Allocator,
    build: *const BuildRow,
    rows: *const Prefetch,
    data: *const Data,
) error{ OutOfMemory, InputsMissing }!files_made.Made {
    // All were given: they take no more than is given at once.
    assert(rows.files.len == build.files + build.plans + 1);
    var files = std.ArrayList(facts.File).init(arena);
    var plans = std.ArrayList(Planned).init(arena);
    var operations: ?[]const facts.Fact = null;
    var next: usize = 0;
    for (rows.files) |*row| {
        const first = next;
        while (next < rows.facts.len and rows.facts[next].version == row.version) next += 1;
        const list = try facts.facts_of_rows(arena, rows.facts[first..next]);
        // What `save_file` found in the text, whole and unchanged (rule 4).
        const hash = std.fmt.parseInt(u128, row.facts_hash, 16) catch unreachable;
        assert(facts.facts_hash(list) == hash);
        switch (limits.reading_of(row.path).?) { // `name_files` asked it.
            .file => try files.append(.{
                .path = row.path,
                .language = @enumFromInt(row.language),
                .bytes = row.bytes,
                .text_hash = std.fmt.parseInt(u128, row.text_hash, 16) catch unreachable,
                .made_by = facts.made_by(),
                .facts = list,
            }),
            .operations => {
                assert(operations == null);
                operations = list;
            },
            .plan => try plans.append(.{ .row = row, .facts = list }),
        }
    }
    // Each fact is of one of them.
    assert(next == rows.facts.len);
    facts.files_check(files.items);
    return files_made.files_make(arena, &.{
        .files = files.items,
        .zig = if (build.zig == 1) .server else .process,
        .operations = operations.?,
        .options = try text_of(arena, rows.pieces, data.options),
        .plans = try plans_of(arena, files.items, plans.items) orelse return .input_damaged,
    });
}

const Planned = struct { row: *const FileRow, facts: []const facts.Fact };

/// The plans, each of a file of this build as the build reads it: a plan's
/// text says which source it is of. Null when one is of another.
fn plans_of(
    arena: std.mem.Allocator,
    files: []const facts.File,
    planned: []const Planned,
) error{OutOfMemory}!?[]const files_made.Plan {
    const plans = try arena.alloc(files_made.Plan, planned.len);
    var next: usize = 0;
    for (planned, plans) |*from, *plan| {
        const path = from.row.path[limits.plan_prefix.len..];
        const file = while (next < files.len) {
            next += 1;
            if (std.mem.eql(u8, files[next - 1].path, path)) break &files[next - 1];
        } else return null;
        var buffer: [limits.reading_text_max]u8 = undefined;
        const source_hash = std.fmt.bytesToHex(
            std.mem.toBytes(std.mem.nativeToBig(u128, file.text_hash)),
            .lower,
        );
        const text = limits.reading_text(&buffer, &source_hash, from.row.facts_hash);
        if (!std.mem.eql(u8, &limits.hash_of(text), from.row.text_hash)) return null;
        plan.* = .{ .path = path, .facts = from.facts };
    }
    return plans;
}

/// The text of `:options`, of its pieces.
fn text_of(
    arena: std.mem.Allocator,
    pieces: []const PieceRow,
    hash: []const u8,
) error{ OutOfMemory, InputsMissing }![]const u8 {
    // Nobody checked it: no build holds it whole.
    if (pieces.len == 0) return error.InputsMissing;
    var text = std.ArrayList(u8).init(arena);
    for (pieces, 0..) |*piece, part| {
        assert(piece.part == part);
        try text.appendSlice(piece.part_bytes.bytes);
    }
    // Rule 7: joined, these pieces hashed to its name when the row was written.
    assert(std.mem.eql(u8, &limits.hash_of(text.items), hash));
    return text.items;
}

const Output = struct { name: []const u8, part: u32, text: []const u8 };

/// Both generated files, in parts.
fn outputs_of(arena: std.mem.Allocator, texts: *const emit.Texts) []const Output {
    var outputs = std.ArrayList(Output).init(arena);
    for ([_]Output{
        .{ .name = "project", .part = 0, .text = texts.project },
        .{ .name = "manifest", .part = 0, .text = texts.manifest },
    }) |file| {
        assert(file.text.len > 0);
        assert(file.text.len <= limits.outputs_bytes_max);
        var parts: files_made.PartIterator = .{ .rest = file.text };
        var written: usize = 0;
        var part: u32 = 0;
        while (parts.next()) |text| : (part += 1) {
            assert(part < limits.output_parts_max);
            // Joined, the parts are the text that was made.
            assert(text.ptr == file.text[written..].ptr);
            written += text.len;
            outputs.append(.{ .name = file.name, .part = part, .text = text }) catch
                @panic("no memory for the parts of a generated file");
        }
        assert(written == file.text.len);
    }
    return outputs.items;
}

// [render] .seal_build
pub fn render(ctx: Context, page: *t.Page) void {
    page.html(switch (ctx.status) {
        .ok => "<p id=\"answer\">ok</p>",
        .ok_held => "<p id=\"answer\">ok_held</p>",
        .exists => "<p id=\"answer\">exists</p>",
        .inputs_differ => "<p id=\"answer\">inputs_differ</p>",
        .build_unknown => "<p id=\"answer\">build_unknown</p>",
        .malformed => "<p id=\"answer\">malformed</p>",
        .made_by_other => "<p id=\"answer\">made_by_other</p>",
        .names_short => "<p id=\"answer\">names_short</p>",
        .files_missing => "<p id=\"answer\">files_missing</p>",
        .inputs_missing => "<p id=\"answer\">inputs_missing</p>",
        .input_damaged => "<p id=\"answer\">input_damaged</p>",
        .not_emittable => "<p id=\"answer\">not_emittable</p>",
        .too_large => "<p id=\"answer\">too_large</p>",
    }, .{});
}
