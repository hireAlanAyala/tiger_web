//! The facts of one file are saved, all of them or none: what a reader
//! found in this text under this path. The source and the facts' text each
//! came in pieces before, or are in this request: of a small file both are,
//! and it is the only request the file takes.
//!
//! Facts too long for one action come in parts of whole trees, one request
//! after the other. The file's own row is written by the last of them, when
//! all the facts together hash to what they were said to be: until then no
//! build can read any of them (rule 4).

const std = @import("std");
const assert = std.debug.assert;
const t = @import("kissly");

const facts = @import("compile_facts.zig");
const limits = @import("limits.zig");
const take = @import("compile_take.zig");

pub const Status = enum {
    ok,
    /// This part is saved, and the file is not yet.
    more,
    known,
    build_unknown,
    build_sealed,
    made_by_other,
    pieces_missing,
    /// The part before this one is not there.
    part_missing,
    /// The pieces of the facts' text are wrong: this build's, and the next
    /// one has its own.
    text_differs,
    /// The facts are not what the sender found, and no second build mends it.
    facts_differ,
    facts_damaged,
    too_large,
    malformed,
    path_refused,
};

const BuildRow = struct {
    build: i64,
    made_by: i64,
    zig: u8,
    sealed: bool,
    version_highest: i64,
};
const PieceRow = struct { part: u32, part_bytes: t.Blob };
/// The source, which was whole once and hashed to its name (rule 7).
const SourceRow = struct { build: i64, bytes: u32, parts: u32 };
const ReadingRow = struct { version: i64, facts_hash: []const u8 };
/// A part this build saved, and how far the file had come with it.
const PartRow = struct {
    part: u32,
    version: i64,
    facts_done: u32,
    hashed: i64,
    state: t.Blob,
};

pub const Prefetch = struct {
    build: ?BuildRow,
    /// Of the facts' text, as this build sent them.
    pieces: []const PieceRow,
    source: ?SourceRow,
    /// The source's last piece, when this build sent one before: of a source
    /// of one piece it is that one, or says that there are others.
    source_piece: ?PieceRow,
    /// The part before the one that is sent, and that one, when it was sent
    /// before.
    parts: []const PartRow,
    /// There already: who reads this text again gets the same facts.
    reading: ?ReadingRow,
};
/// `text_hash`, `bytes` and `parts` are of the source; the three that begin
/// with `facts_` after the language of the facts' text: the lists
/// `facts.part_json_lists` gives of this part, a line for each. `source` and
/// `facts` are the two texts as base64, each null when it was sent in pieces.
/// Of a reading that is of no file, `source` is its text (`reading_text`) and
/// is in every request.
pub const Data = struct {
    path: []const u8,
    text_hash: []const u8,
    bytes: u32,
    parts: u32,
    language: u8,
    facts_text_hash: []const u8,
    facts_parts: u32,
    facts_bytes: u32,
    /// What whoever read the source found, to be held to what is saved: of
    /// all the file's facts, in every part.
    facts_hash: []const u8,
    source: ?[]const u8 = null,
    facts: ?[]const u8 = null,
    /// The place of this part, and whether the file has another after it. Of
    /// most files the first is the last.
    facts_part: u32 = 0,
    facts_last: bool = true,
};

pub const Request = t.RequestContext(Data);
pub const Context = t.HandlerContext(Prefetch, Data, Status);

/// Room to read a request's body in: twice the most a body is.
const body_memory = 2 * limits.body_bytes_max;

/// The most bytes of one list: what one value of a write holds.
const list_bytes_max = 65_535;

comptime {
    // What the server takes of one action: 21 writes, a value under 65,536
    // bytes, and all of them in an answer of 262,144.
    assert(limits.facts_lists_max + 3 <= 21);
    assert(list_bytes_max < 65_536);
    assert(limits.facts_bytes_max + limits.path_bytes_max + limits.piece_bytes <
        262_144 - 21 * 1024);
}

// [route] .save_file
// match POST /builds/:id/files
pub fn route(params: t.RouteParams, body: []const u8) ?t.Message {
    var buffer: [body_memory]u8 = undefined;
    var memory = std.heap.FixedBufferAllocator.init(&buffer);
    const sent = std.json.parseFromSliceLeaky(Data, memory.allocator(), body, .{}) catch
        return null;
    if (!limits.data_fits(sent)) return null;
    return t.Message.init(.save_file, params.get("id"), sent);
}

// [prefetch] .save_file
pub fn prefetch(ctx: Request, storage: *t.Storage) t.Queries(Prefetch) {
    return .{
        .build = storage.query(
            BuildRow,
            // A file without facts has a version in `files` alone, and one
            // whose last part is not there in `facts` alone.
            "SELECT build, made_by, zig, sealed, max(" ++
                "(SELECT coalesce(max(version), 0) FROM files), " ++
                "(SELECT coalesce(max(version), 0) FROM facts)) " ++
                "AS version_highest FROM builds WHERE id = ?1",
            .{ctx.id},
        ),
        .pieces = storage.query_all(
            PieceRow,
            limits.facts_parts_max,
            "SELECT part, part_bytes FROM builds JOIN pieces ON pieces.build = builds.build " ++
                "WHERE builds.id = ?1 AND pieces.text_hash = ?2 ORDER BY part LIMIT 17",
            .{ ctx.id, ctx.data.facts_text_hash },
        ),
        .source = storage.query(
            SourceRow,
            "SELECT build, bytes, parts FROM texts WHERE text_hash = ?1",
            .{ctx.data.text_hash},
        ),
        .source_piece = storage.query(
            PieceRow,
            "SELECT part, part_bytes FROM builds JOIN pieces ON pieces.build = builds.build " ++
                "WHERE builds.id = ?1 AND pieces.text_hash = ?2 " ++
                "ORDER BY pieces.part DESC LIMIT 1",
            .{ ctx.id, ctx.data.text_hash },
        ),
        .parts = storage.query_all(
            PartRow,
            2,
            "SELECT part, version, facts_done, hashed, state FROM builds " ++
                "JOIN reading_parts ON reading_parts.build = builds.build " ++
                "WHERE builds.id = ?1 AND path = ?2 AND text_hash = ?3 " ++
                "AND part >= ?4 - 1 ORDER BY part LIMIT 2",
            .{ ctx.id, ctx.data.path, ctx.data.text_hash, ctx.data.facts_part },
        ),
        .reading = storage.query(
            ReadingRow,
            "SELECT files.version, files.facts_hash FROM files, builds " ++
                "WHERE builds.id = ?1 AND files.path = ?2 AND files.text_hash = ?3 " ++
                "AND files.made_by = builds.made_by " ++
                "AND files.zig = builds.zig",
            .{ ctx.id, ctx.data.path, ctx.data.text_hash },
        ),
    };
}

/// What `start_build` let in.
fn build_check(build: *const BuildRow) void {
    assert(build.build > 0);
    assert(build.version_highest >= 0);
    assert(build.zig >= 1);
    assert(build.zig <= 2);
}

const piece_insert =
    "INSERT INTO pieces (build, text_hash, part, part_bytes) SELECT build, " ++
    "?2, 0, ?3 FROM builds WHERE id = ?1 AND sealed = 0";

const text_insert =
    "INSERT INTO texts (text_hash, build, bytes, parts) SELECT ?2, build, ?3, 1 " ++
    "FROM builds WHERE id = ?1 AND sealed = 0";

const file_insert =
    "INSERT INTO files (version, path, text_hash, made_by, zig, language, bytes, " ++
    "facts_hash, pieces_build) SELECT ?1, ?2, ?3, made_by, zig, ?4, ?5, ?6, ?8 " ++
    "FROM builds WHERE id = ?7 AND sealed = 0";

const part_insert =
    "INSERT INTO reading_parts (build, path, text_hash, part, version, facts_done, " ++
    "hashed, state) SELECT build, ?2, ?3, ?4, ?5, ?6, ?7, ?8 " ++
    "FROM builds WHERE id = ?1 AND sealed = 0";

/// One list of facts, each a row.
const facts_insert =
    "INSERT INTO facts (version, seq, kind, lifecycle, how, flags, under, start, " ++
    "\"end\", line, number, action, name, text) SELECT ?1, value->>0, value->>1, " ++
    "value->>2, value->>3, value->>4, value->>5, value->>6, value->>7, value->>8, " ++
    "value->>9, value->>10, value->>11, value->>12 FROM json_each(?2)";

/// What is to be written: all of it, or nothing.
const Save = struct {
    version: i64,
    /// The source, when it came within the request and no build had it, and
    /// whether this build has it as a piece.
    source: ?[]const u8,
    source_piece: bool,
    /// The build whose pieces the source is.
    source_build: i64,
    read: Read,
};

const Decided = union(enum) { refused: Status, save: Save };

// [handle] .save_file
pub fn handle(ctx: Context, db: *t.Db) t.HandleResult {
    // Emptied when the action ends. What is read into it follows from a
    // text of at most 200,000 bytes, and a request's body.
    var memory = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer memory.deinit();

    const data = ctx.data;
    const save = switch (decide(memory.allocator(), &ctx.prefetched, &data)) {
        .refused => |why| switch (why) {
            .ok => unreachable, // `decide` gives what to save instead.
            .more => return .{ .status = .more },
            .known => return .{ .status = .known },
            .build_unknown => return .{ .status = .build_unknown },
            .build_sealed => return .{ .status = .build_sealed },
            .made_by_other => return .{ .status = .made_by_other },
            .pieces_missing => return .{ .status = .pieces_missing },
            .part_missing => return .{ .status = .part_missing },
            .text_differs => return .{ .status = .text_differs },
            .facts_differ => return .{ .status = .facts_differ },
            .facts_damaged => return .{ .status = .facts_damaged },
            .too_large => return .{ .status = .too_large },
            .malformed => return .{ .status = .malformed },
            .path_refused => return .{ .status = .path_refused },
        },
        .save => |save| save,
    };
    // Kept as `put_piece` and `check_text` would have: a text of one piece.
    if (save.source) |source| {
        assert(source.len == data.bytes);
        const piece: t.Blob = .{ .bytes = source };
        if (!save.source_piece) {
            db.execute(piece_insert, .{ ctx.id, data.text_hash, piece }, .{ .rows = 1 });
        }
        db.execute(text_insert, .{ ctx.id, data.text_hash, data.bytes }, .{ .rows = 1 });
    }
    // Rule 4: a part's facts are saved whole or not at all. Each list's
    // write says how many facts it holds, and one that is short saves
    // nothing of the action.
    const read = &save.read;
    for (read.lists, read.counts) |list, count| {
        assert(count > 0);
        db.execute(facts_insert, .{ save.version, list }, .{ .rows = count });
    }
    if (!data.facts_last) {
        assert(read.facts_done > data.facts_part);
        db.execute(part_insert, .{
            ctx.id,       data.path,       data.text_hash, data.facts_part,
            save.version, read.facts_done, read.hashed,    t.Blob{ .bytes = read.state },
        }, .{ .rows = 1 });
        return .{ .status = .more, .keep = true };
    }
    // Every part of it is there, and their facts are the ones they were said
    // to be: from here on the file is one that builds read.
    db.execute(file_insert, .{
        save.version, data.path,        data.text_hash, data.language,
        data.bytes,   &read.facts_hash, ctx.id,         save.source_build,
    }, .{ .rows = 1 });
    return .{ .status = .ok };
}

/// Every refusal, before anything is written.
fn decide(arena: std.mem.Allocator, rows: *const Prefetch, data: *const Data) Decided {
    const build = rows.build orelse return .{ .refused = .build_unknown };
    if (build.sealed) return .{ .refused = .build_sealed };
    // A build begun before this Kissly was put in the other's place: its
    // facts would be kept under the other's id.
    if (build.made_by != facts.made_by()) return .{ .refused = .made_by_other };
    switch (request_read(data)) {
        .good => {},
        .path_refused => return .{ .refused = .path_refused },
        .malformed => return .{ .refused = .malformed },
        .too_large => return .{ .refused = .too_large },
    }
    build_check(&build);
    const sent_source = text_sent(arena, data.source, data.bytes) catch
        return .{ .refused = .malformed };
    // Its text is what its facts are known by, so it is always sent.
    const of = limits.reading_of(data.path).?;
    if (of != .file and !limits.reading_text_valid(of, sent_source.?, data.facts_hash)) {
        return .{ .refused = .facts_differ };
    }
    const sent_facts = text_sent(arena, data.facts, data.facts_bytes) catch
        return .{ .refused = .malformed };
    // Rule 6: a reading is never made twice.
    if (rows.reading) |reading| {
        assert(reading.version <= build.version_highest);
        const same = std.mem.eql(u8, reading.facts_hash, data.facts_hash);
        return .{ .refused = if (same) .known else .facts_differ };
    }
    const before = switch (part_place(rows.parts, data.facts_part)) {
        .missing => return .{ .refused = .part_missing },
        // Only a part with another after it is kept as one.
        .there => return .{ .refused = if (data.facts_last) .facts_differ else .more },
        .first => null,
        .after => |before| before,
    };
    const source = source_of(rows, data, sent_source);
    switch (source) {
        .there, .sent, .sent_again => {},
        .missing => return .{ .refused = .pieces_missing },
        .differs => return .{ .refused = .text_differs },
    }
    const facts_text = sent_facts orelse pieces: {
        if (!pieces_there(rows.pieces, data)) return .{ .refused = .pieces_missing };
        break :pieces pieces_join(arena, rows.pieces);
    };
    const read = facts_given(arena, facts_text, data, before) catch |err| switch (err) {
        error.OutOfMemory => @panic("no memory for the facts of one file"),
        error.TextDiffers => return .{ .refused = .text_differs },
        error.FactsDiffer => return .{ .refused = .facts_differ },
        error.FactsDamaged => return .{ .refused = .facts_damaged },
        error.TooManyLists => return .{ .refused = .too_large },
    };
    return .{ .save = .{
        .version = if (before) |part| part.version else build.version_highest + 1,
        .source = if (source == .there) null else sent_source.?,
        .source_piece = source == .sent_again,
        .source_build = if (source == .there) source.there else build.build,
        .read = read,
    } };
}

const Place = union(enum) { missing, there, first, after: *const PartRow };

/// Where a part goes: each after the one before it, once. `parts` are the
/// rows from that one on.
fn part_place(parts: []const PartRow, part: u32) Place {
    assert(parts.len <= 2);
    var before: ?*const PartRow = null;
    for (parts) |*row| {
        assert(row.version > 0);
        // None is kept that held nothing.
        assert(row.facts_done > row.part);
        assert(row.hashed > 0);
        if (row.part == part) return .there;
        if (row.part + 1 == part) before = row;
    }
    if (part == 0) return .first;
    return .{ .after = before orelse return .missing };
}

/// A text that came within the request, or null when it did not.
fn text_sent(
    arena: std.mem.Allocator,
    base64: ?[]const u8,
    bytes: u32,
) error{Malformed}!?[]const u8 {
    const given = base64 orelse return null;
    // Rule 3: longer, it is cut in pieces.
    if (limits.parts_of(bytes) != 1) return error.Malformed;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(given) catch return error.Malformed;
    if (size != bytes) return error.Malformed;
    const text = arena.alloc(u8, size) catch @panic("no memory for a text of one piece");
    decoder.decode(text, given) catch return error.Malformed;
    return text;
}

const SourceState = union(enum) {
    /// It was joined and hashed: the build whose pieces it is.
    there: i64,
    /// It is in this request.
    sent,
    /// The same, and this build sent it as a piece before.
    sent_again,
    missing,
    differs,
};

/// Rule 7: a source counts once it was joined and hashed, here when the
/// request has it and by `check_text` when it does not.
fn source_of(rows: *const Prefetch, data: *const Data, sent: ?[]const u8) SourceState {
    if (sent) |text| {
        if (!std.mem.eql(u8, &limits.hash_of(text), data.text_hash)) return .differs;
    }
    if (rows.source) |source| {
        // Either action wrote the row, of a build that had begun.
        assert(source.build > 0);
        // The size is what the request says of it, and can be wrong.
        if (source.bytes != data.bytes) {
            assert(sent == null); // It has the hash, so it is the text.
            return .missing;
        }
        // It is cut in the one way (rule 3).
        assert(source.parts == data.parts);
        return .{ .there = source.build };
    }
    const text = sent orelse return .missing;
    const piece = rows.source_piece orelse return .sent;
    // A piece of a text said to be longer is kept before anybody can hash it,
    // and rule 2 lets no one mend it: this build cannot have the text. Nor
    // may one stay beside it, as `check_text` and `put_piece` have it.
    if (piece.part > 0) return .differs;
    if (!std.mem.eql(u8, piece.part_bytes.bytes, text)) return .differs;
    return .sent_again;
}

/// What is wrong with what was sent, before any row is looked at.
fn request_read(data: *const Data) enum { good, path_refused, malformed, too_large } {
    const reading = limits.reading_of(data.path) orelse return .path_refused;
    if (!limits.hash_valid(data.text_hash)) return .malformed;
    if (!limits.hash_valid(data.facts_text_hash)) return .malformed;
    if (!limits.hash_valid(data.facts_hash)) return .malformed;
    // The numbers of `facts.Language`, and 0 for what is of no file.
    if (reading == .file) {
        _ = std.meta.intToEnum(facts.Language, data.language) catch return .malformed;
    } else if (data.language != 0 or data.source == null) return .malformed;
    if (data.bytes > limits.source_bytes_max) return .too_large;
    if (data.facts_bytes > limits.facts_bytes_max) return .too_large;
    if (data.parts != limits.parts_of(data.bytes)) return .malformed;
    if (data.facts_parts != limits.parts_of(data.facts_bytes)) return .malformed;
    if (data.facts_part >= limits.facts_file_parts_max) return .too_large;
    // The source is whole before any part is kept, so it comes with the
    // first or before it.
    if (data.facts_part > 0 and data.source != null and reading == .file) return .malformed;
    return .good;
}

/// Whether every piece of the facts' text is there: the first, the last,
/// and each between them, each as long as it is to be. Their number alone
/// does not say it: how long a text is, each request claims for itself, so
/// part 1 can be there without part 0, or be a shorter text's last.
fn pieces_there(pieces: []const PieceRow, data: *const Data) bool {
    if (pieces.len != data.facts_parts) return false;
    for (pieces, 0..) |piece, part| {
        if (piece.part != part) return false;
        const size = limits.piece_bytes_of(data.facts_bytes, piece.part);
        if (piece.part_bytes.bytes.len != size) return false;
    }
    return true;
}

/// The facts in the text, when they are the ones they were said to be. Of a
/// part that is not the last, nothing says it yet: `facts_hash` is of all.
fn facts_given(
    memory: std.mem.Allocator,
    text: []const u8,
    data: *const Data,
    before: ?*const PartRow,
) error{ OutOfMemory, TextDiffers, FactsDiffer, FactsDamaged, TooManyLists }!Read {
    // `text_sent` or `pieces_there` asked for it.
    assert(text.len == data.facts_bytes);
    const text_hash = limits.hash_of(text);
    if (!std.mem.eql(u8, &text_hash, data.facts_text_hash)) return error.TextDiffers;
    const part = try part_read(memory, text, data, before);
    var hasher = if (before) |row|
        limits.hash_resume(row.state.bytes, @intCast(row.hashed))
    else
        std.crypto.hash.sha2.Sha256.init(.{});
    facts.part_hash(&hasher, &part.part);
    var read: Read = .{
        .lists = part.lists,
        .counts = try counts_of(memory, &part),
        .facts_done = part.part.first + @as(u32, @intCast(part.part.facts.len)),
        .hashed = @intCast(hasher.total_len),
        .state = "",
        .facts_hash = undefined,
    };
    if (data.facts_last) {
        // The hash kept is of the facts that are saved, and never one that
        // came and is another.
        read.facts_hash = limits.hash_end(&hasher);
        if (!std.mem.eql(u8, &read.facts_hash, data.facts_hash)) return error.FactsDiffer;
    } else {
        const state = try memory.create([limits.hash_state_max]u8);
        read.state = limits.hash_state(&hasher, state);
    }
    return read;
}

/// The pieces as the one text they are of. There are as many as the text
/// has parts, in order of their part.
fn pieces_join(memory: std.mem.Allocator, pieces: []const PieceRow) []const u8 {
    assert(pieces.len > 0);
    assert(pieces.len <= limits.facts_parts_max);
    const bytes_max = pieces.len * limits.piece_bytes;
    var text = std.ArrayList(u8).initCapacity(memory, bytes_max) catch
        @panic("no memory for the text of one file's facts");
    for (pieces, 0..) |piece, part| {
        // None is left out: `pieces_there`.
        assert(piece.part == part);
        assert(piece.part_bytes.bytes.len <= limits.piece_bytes);
        text.appendSliceAssumeCapacity(piece.part_bytes.bytes);
    }
    return text.items;
}

/// What is saved of a part, and how far the file has come with it.
const Read = struct {
    /// None of a file with no facts.
    lists: []const []const u8,
    /// The facts of each list.
    counts: []const u32,
    facts_done: u32,
    /// What the file's facts hash to so far, when there are more to come.
    hashed: i64,
    state: []const u8,
    /// What all of them hash to, worked out here, when this was the last.
    facts_hash: [32]u8,
};

const PartRead = struct { lists: []const []const u8, part: facts.Part };

/// The facts in `text`, which are only what a reader could have made of a
/// source of this size: their numbers are of their enums, each is under one
/// before it, and they are written in the one way there is.
fn part_read(
    memory: std.mem.Allocator,
    text: []const u8,
    data: *const Data,
    before: ?*const PartRow,
) error{ OutOfMemory, FactsDamaged, TooManyLists }!PartRead {
    var lists = std.ArrayList([]const u8).init(memory);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (lists.items.len == limits.facts_lists_max) return error.TooManyLists;
        try lists.append(line);
    }
    // A text has a line, if an empty one.
    assert(lists.items.len > 0);
    const first = if (before) |part| part.facts_done else 0;
    const part = try facts.part_json_read(memory, first, lists.items);
    const all = part.facts;
    // Only a file with no facts has an empty part, and no other beside it.
    if (all.len == 0) {
        if (before != null or !data.facts_last) return error.FactsDamaged;
    } else {
        // It begins with a tree: what is under a fact of an earlier part was
        // refused when it was read.
        assert(all[0].under == facts.none);
    }
    const good = switch (limits.reading_of(data.path).?) {
        .file => file_valid(all, data.bytes),
        .operations => operations_valid(all),
        .plan => plan_valid(all),
    };
    if (!good) return error.FactsDamaged;
    // Nor one under a tree that another came after: such a file could not be
    // cut in parts.
    if (!facts.trees_whole(all)) return error.FactsDamaged;
    const again = facts.part_json_lists(memory, &part, list_bytes_max) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TextNotUtf8, error.FactTooLong => return error.FactsDamaged,
    };
    // Cut where a reader would not cut it.
    if (again.len != lists.items.len) return error.FactsDamaged;
    for (again, lists.items) |ours, theirs| {
        if (!std.mem.eql(u8, ours, theirs)) return error.FactsDamaged;
    }
    return .{ .lists = if (all.len == 0) &.{} else lists.items, .part = part };
}

/// Whether these are facts of a file's own text.
fn file_valid(all: []const facts.Fact, bytes: u32) bool {
    for (all) |*fact| {
        if (fact.end > bytes) return false;
        // What follows another file is never kept under this one.
        switch (fact.kind) {
            .plan, .server_parameter => return false,
            else => {},
        }
    }
    // Nor what no list of a build could be made of when it is sealed: an
    // annotation's facts that no reader puts under it, or an action's number.
    if (!take.takeable(all)) return false;
    assert(facts.facts_own(all).len == all.len);
    return true;
}

/// Each written in the one way: an action's name and number, and nothing of
/// a text. Which numbers and names there may be is asked of them all when the
/// build is sealed.
fn operations_valid(all: []const facts.Fact) bool {
    for (all) |*fact| {
        if (fact.kind != .numbered) return false;
        if (fact.lifecycle != .none) return false;
        if (fact.start != 0 or fact.end != 0 or fact.line != 1) return false;
        if (fact.action.len > 0 or fact.text.len > 0) return false;
    }
    return true;
}

/// Plans and what is under them. Whether each is a function's of the file it
/// is of, and what it says of places in it, is asked when the build is sealed:
/// here that file is not at hand.
fn plan_valid(all: []const facts.Fact) bool {
    for (all) |*fact| switch (fact.kind) {
        // Only a function may be over a plan, and there is none here; and
        // what belongs under one was refused when it was read as a fact
        // under none (`facts.under_allows`).
        .plan => assert(fact.under == facts.none),
        .query, .parameter, .server_parameter, .key => assert(fact.under != facts.none),
        else => return false,
    };
    return true;
}

/// How many facts each list holds: it goes on where the one before stopped.
fn counts_of(memory: std.mem.Allocator, read: *const PartRead) error{OutOfMemory}![]const u32 {
    const counts = try memory.alloc(u32, read.lists.len);
    var next = read.part.first + read.part.facts.len;
    var index = read.lists.len;
    while (index > 0) {
        index -= 1;
        const first = list_first(read.lists[index]);
        assert(first < next);
        counts[index] = @intCast(next - first);
        next = first;
    }
    assert(next == read.part.first);
    return counts;
}

/// The place of a list's first fact in the file, which each fact begins
/// with: `[[0,` of a list that was read, and holds one.
fn list_first(list: []const u8) usize {
    assert(std.mem.startsWith(u8, list, "[["));
    const end = std.mem.indexOfScalar(u8, list, ',').?;
    return std.fmt.parseInt(u32, list[2..end], 10) catch unreachable;
}

// [render] .save_file
pub fn render(ctx: Context, page: *t.Page) void {
    page.html(switch (ctx.status) {
        .ok => "<p id=\"answer\">ok</p>",
        .more => "<p id=\"answer\">more</p>",
        .known => "<p id=\"answer\">known</p>",
        .build_unknown => "<p id=\"answer\">build_unknown</p>",
        .made_by_other => "<p id=\"answer\">made_by_other</p>",
        .build_sealed => "<p id=\"answer\">build_sealed</p>",
        .pieces_missing => "<p id=\"answer\">pieces_missing</p>",
        .part_missing => "<p id=\"answer\">part_missing</p>",
        .text_differs => "<p id=\"answer\">text_differs</p>",
        .facts_differ => "<p id=\"answer\">facts_differ</p>",
        .facts_damaged => "<p id=\"answer\">facts_damaged</p>",
        .too_large => "<p id=\"answer\">too_large</p>",
        .malformed => "<p id=\"answer\">malformed</p>",
        .path_refused => "<p id=\"answer\">path_refused</p>",
    }, .{});
}
