//! Tests of the facts (`packages/compiler/src/compile_facts.zig`), which
//! is a module here: what it reads back is what it wrote, a damaged text is
//! refused, and a change of a reader is a change of `made_by`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const PRNG = @import("stdx").PRNG;

const facts = @import("compile").facts;
const Fact = facts.Fact;
const Kind = facts.Kind;

/// The files whose code decides what a fact of a source file says, and the
/// facts' own. What makes no fact, a rule or an emitter, is in `others`.
/// One that is missing in both fails the test "every file a reader
/// imports": its change would leave `made_by` as it was, and old facts
/// would be taken for new.
const readers = [_]struct { path: []const u8, source: []const u8 }{
    .{
        .path = "packages/compiler/src/compile_facts.zig",
        .source = @embedFile("compile_facts_source"),
    },
    .{
        .path = "packages/compiler/src/compile_scan.zig",
        .source = @embedFile("compile_scan_source"),
    },
    .{
        .path = "packages/compiler/src/compile_take.zig",
        .source = @embedFile("compile_take_source"),
    },
    .{ .path = "src/annotation_binding.zig", .source = @embedFile("annotation_binding.zig") },
    .{
        .path = "src/annotation_body_checks.zig",
        .source = @embedFile("annotation_body_checks.zig"),
    },
    .{ .path = "src/annotation_code.zig", .source = @embedFile("annotation_code.zig") },
    // Whether a comment under an annotation was meant as a directive.
    .{ .path = "src/annotation_comment.zig", .source = @embedFile("annotation_comment.zig") },
    .{
        .path = "src/annotation_database_use.zig",
        .source = @embedFile("annotation_database_use.zig"),
    },
    .{ .path = "src/annotation_emit.zig", .source = @embedFile("annotation_emit.zig") },
    .{
        .path = "src/annotation_handle_checks.zig",
        .source = @embedFile("annotation_handle_checks.zig"),
    },
    .{ .path = "src/annotation_placement.zig", .source = @embedFile("annotation_placement.zig") },
    .{ .path = "src/annotation_rust.zig", .source = @embedFile("annotation_rust.zig") },
    .{
        .path = "src/annotation_rust_workers.zig",
        .source = @embedFile("annotation_rust_workers.zig"),
    },
    .{ .path = "src/annotation_scanner.zig", .source = @embedFile("annotation_scanner.zig") },
    .{ .path = "src/annotation_sql.zig", .source = @embedFile("annotation_sql.zig") },
    .{ .path = "src/annotation_zig_phases.zig", .source = @embedFile("annotation_zig_phases.zig") },
    .{ .path = "src/annotation_zig_plan.zig", .source = @embedFile("annotation_zig_plan.zig") },
    // Which grammar a file is read with, and the grammars.
    .{ .path = "src/client_closure.zig", .source = @embedFile("client_closure.zig") },
    .{ .path = "src/compile_facts_scan.zig", .source = @embedFile("compile_facts_scan.zig") },
    .{ .path = "src/tree_sitter.zig", .source = @embedFile("tree_sitter.zig") },
};

/// What a reader imports and no fact follows from.
const others = [_][]const u8{
    // Rules, which refuse a project or say nothing: what they refuse has no
    // facts.
    "annotation_call_shape.zig",    "annotation_get_writes.zig",
    "annotation_handle_end.zig",    "annotation_mistakes.zig",
    "annotation_native_sql.zig",    "annotation_plugins.zig",
    "annotation_queries.zig",       "annotation_query_limit.zig",
    "annotation_render_checks.zig", "annotation_rust_project.zig",
    "annotation_rust_reads.zig",    "annotation_size.zig",
    "annotation_zig_outside.zig",
    // Writers, and what they are given beside the facts.
      "annotation_audit.zig",
    "annotation_client.zig",        "annotation_files.zig",
    "annotation_migrations.zig",    "annotation_rust_glue.zig",
    "audit_facts.zig",
    // Which files are read, not what is in one.
                 "annotation_folders.zig",
    // The client's, whose own build is beside the facts. Of it a reader asks
    // which grammar a file has (`client_closure.zig`).
    "client_literals.zig",          "client_literals_zig.zig",
    // The words of a refusal.
    "build_diagnostic.zig",         "command_error.zig",
    "product.zig",
    // The server's, for its limits and its rule of which route is asked.
                     "dte/files.zig",
    "dte/http.zig",                 "dte/parse.zig",
    "dte/protocol.zig",             "dte/route_table.zig",
};

/// The digest of the readers' source: the first 8 bytes of SHA-256 over
/// each file's path and text, each after its length. The line that holds
/// the digest itself is left out.
fn readers_digest_of(changed: ?[]const u8) u64 {
    const own = "pub const readers_digest: u64 = ";
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (readers) |reader| {
        text_hash(&hasher, reader.path);
        const own_start = std.mem.indexOf(u8, reader.source, own) orelse {
            text_hash(&hasher, reader.source);
            continue;
        };
        const own_end = std.mem.indexOfScalarPos(u8, reader.source, own_start, '\n').?;
        text_hash(&hasher, reader.source[0..own_start]);
        text_hash(&hasher, reader.source[own_end..]);
    }
    if (changed) |text| text_hash(&hasher, text);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.mem.readInt(u64, digest[0..8], .big);
}

fn text_hash(hasher: *std.crypto.hash.sha2.Sha256, text: []const u8) void {
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(text.len), .little);
    hasher.update(&length);
    hasher.update(text);
}

test "compile facts: a reader that changed has a digest of its own" {
    const digest = readers_digest_of(null);
    if (digest != facts.readers_digest) {
        std.debug.print(
            "a file that reads source to facts changed. Say so in " ++
                "packages/compiler/src/compile_facts.zig:\n" ++
                "pub const readers_digest: u64 = 0x{x:0>16};\n",
            .{digest},
        );
        return error.ReadersDigestStale;
    }
    try testing.expect(digest != readers_digest_of("a line more"));
    try testing.expect(facts.made_by() != 0);
}

test "compile facts: every file a reader imports is a reader, or is said not to be one" {
    var others_imported = [_]bool{false} ** others.len;
    for (readers) |reader| {
        const import = "@import(\"";
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, reader.source, from, import)) |at| {
            const start = at + import.len;
            from = std.mem.indexOfScalarPos(u8, reader.source, start, '"').?;
            const name = reader.source[start..from];
            // A module: `std`, `stdx`, the facts themselves.
            if (!std.mem.endsWith(u8, name, ".zig")) continue;
            // Named in what a build writes, and not imported by the reader.
            if (std.mem.indexOfScalar(u8, name, '{') != null) continue;
            const is_reader = for (readers) |other| {
                if (std.mem.eql(u8, std.fs.path.basename(other.path), name)) break true;
            } else false;
            const other_index = for (others, 0..) |other, index| {
                if (std.mem.eql(u8, other, name)) break index;
            } else null;
            if (other_index) |index| others_imported[index] = true;
            if (is_reader != (other_index != null)) continue;
            std.debug.print("{s} imports {s}: a reader, or one of `others`?\n", .{
                reader.path, name,
            });
            return error.ReaderUnlisted;
        }
    }
    // A name that no reader imports any more is taken out.
    for (others_imported) |imported| try testing.expect(imported);
}

test "compile facts: numbers, which are in databases, stay what they are" {
    var text = std.ArrayList(u8).init(testing.allocator);
    defer text.deinit();

    const w = text.writer();
    inline for (comptime std.enums.values(Kind)) |kind| {
        try w.print("{s} {d}:", .{ @tagName(kind), @intFromEnum(kind) });
        const How = facts.HowType(kind);
        if (How != void) for (std.enums.values(How)) |how| {
            try w.print(" {s} {d}", .{ @tagName(how), @intFromEnum(how) });
        };
        try w.writeAll("\n");
    }
    for (std.enums.values(facts.Lifecycle)) |lifecycle| {
        try w.print("{s} {d} ", .{ @tagName(lifecycle), @intFromEnum(lifecycle) });
    }
    try w.writeAll("\n");
    for (std.enums.values(facts.Language)) |language| {
        try w.print("{s} {d} ", .{ @tagName(language), @intFromEnum(language) });
    }
    try testing.expectEqualStrings(
        \\annotation 1: function 1 none 2 skipped 3 refused 4
        \\directive 2: match 1 query 2 timeout 3 failed 4 every 5 live 6 parameter_hint 7
        \\function 3:
        \\call 4: worker 1 action 2 page 3 pack 4 unpack 5 assert 6 database_given 7
        \\query 5: row 1 list 2 write 3
        \\parameter 6: id 1 body_field 2 literal 3 body_list 4 now 5 visitor 6 user 7 not_followed 8
        \\status 7:
        \\key 8: row 1 list 2
        \\import 9: sdk 1 project 2 other 3
        \\use 10:
        \\declared 11: context_type 1 status_enum 2 prefetch_struct 3 data_field 4
        \\route_value 12: not_followed 1 path_parameter 2 body_field 3 query_parameter 4 no_id 5
        \\asked 13: queries 1 loop 2 sql_built 3 sometimes 4 database_given 5 queries_many 6
    ++ " parameter 7 returned_object 8\n" ++
        \\numbered 14:
        \\mutation 34: yes 1 no 2 unknown 3
        \\plan 32: one_trip 1 loop 2 sql_built 3 sometimes 4 database_given 5 queries_many 6
    ++ " parameter 7 returned_object 8 route 9 keys 10\n" ++
        \\server_parameter 33: path_id 1 path_parameter 2 body_field 3 query_parameter 4 no_id 5
    ++ " literal 6 body_list 7 now 8 visitor 9 user 10\n" ++
        \\table 64:
        \\column 65:
        \\constraint 66:
        \\index 67:
        \\migration 68:
        \\none 0 route 1 prefetch 2 handle 3 render 4 worker 5 cron 6 
        \\typescript 1 zig 2 rust 3 sql 4 
    , text.items);
}

// =====================================================================
// Facts from a seed
// =====================================================================

const file_empty: facts.File = .{
    .path = "src/a.zig",
    .language = .zig,
    .bytes = 1000,
    .text_hash = 1,
    .made_by = 1,
    .facts = &.{},
};

/// Text as a source file may hold it, and worse: what JSON escapes, two-
/// and four-byte letters, and what a list of facts is written with.
fn text_random(arena: std.mem.Allocator, prng: *PRNG, least: u32) ![]const u8 {
    const parts = [_][]const u8{
        "a",    "Z",  "_",    "0",   " ", "\"", "\\",   "\n", "\r", "\t", "\x00",
        "\x1f", "é", "😀", "],[", "[", "]",  "null", ",",  "u0", "'",  "\x7f",
    };
    var text = std.ArrayList(u8).init(arena);
    for (0..prng.range_inclusive(u32, least, 12)) |_| {
        try text.appendSlice(parts[prng.index(parts)]);
    }
    return text.items;
}

/// A random value of what a kind's function takes.
fn view_random(comptime View: type, arena: std.mem.Allocator, prng: *PRNG) !View {
    if (@typeInfo(View) == .@"enum") return prng.enum_uniform(View);
    var view: View = undefined;
    inline for (@typeInfo(View).@"struct".fields) |field| {
        @field(view, field.name) = switch (field.type) {
            bool => prng.boolean(),
            u16 => prng.int(u16),
            u32 => prng.int(u32),
            ?u32 => if (prng.boolean()) prng.int(u32) else null,
            i64 => @bitCast(prng.int(u64)),
            []const u8 => try text_random(arena, prng, 1),
            else => prng.enum_uniform(field.type),
        };
    }
    // What a kind asks of its fields together.
    switch (View) {
        facts.Annotation => if (view.binds != .function) {
            view.function = "";
        },
        facts.Function => view.body_start = prng.range_inclusive(u32, 101, 200),
        facts.Parameter, facts.ServerParameter => if (view.source != .literal) {
            view.literal = 0;
        },
        facts.RouteValue => {
            switch (view.source) {
                .not_followed, .no_id => view.name = "",
                .path_parameter, .body_field, .query_parameter => {},
            }
            if (view.source != .query_parameter) view.absent = .null_value;
            if (view.source == .body_field and prng.boolean()) view.absent = .empty;
            switch (view.absent) {
                .null_value, .empty => view.text = "",
                .fallback, .fallback_or_empty => {},
            }
        },
        else => {},
    }
    return view;
}

/// A fact of a random kind, held to its kind's two functions: what the one
/// makes the other reads. It comes after the facts `before`, under one of
/// them that its kind may be under.
fn fact_random(arena: std.mem.Allocator, prng: *PRNG, before: []const Fact) !Fact {
    const kind, const under = while (true) {
        // Ends: a function may be under none, whatever is before it.
        const kind = prng.enum_uniform(Kind);
        const under = prng.int_inclusive(u32, @intCast(before.len));
        if (under == before.len) {
            if (facts.under_allows(kind, null)) break .{ kind, facts.none };
        } else if (facts.under_allows(kind, before[under].kind)) break .{ kind, under };
    };
    const place: facts.Place = .{
        .lifecycle = prng.enum_uniform(facts.Lifecycle),
        .under = under,
        .start = prng.int_inclusive(u32, 100),
        .end = prng.range_inclusive(u32, 200, std.math.maxInt(u32)),
        .line = prng.range_inclusive(u32, 1, std.math.maxInt(u32)),
        .action = try text_random(arena, prng, 1),
    };
    switch (kind) {
        inline else => |comptime_kind| {
            const name = @tagName(comptime_kind);
            const of = @field(facts, name ++ "_of");
            const View = @typeInfo(@TypeOf(of)).@"fn".return_type.?;
            const view = try view_random(View, arena, prng);
            const fact = @field(facts, name ++ "_fact")(place, view);
            assert(fact.kind == comptime_kind);
            try testing.expectEqualDeep(view, of(&fact));
            try testing.expectEqual(place.start, fact.start);
            try testing.expectEqual(place.under, fact.under);
            return fact;
        },
    }
}

fn file_random(arena: std.mem.Allocator, prng: *PRNG, count: u32) !facts.File {
    const list = try arena.alloc(Fact, count);
    for (list, 0..) |*fact, seq| fact.* = try fact_random(arena, prng, list[0..seq]);
    var file = file_empty;
    file.facts = list;
    return file;
}

fn json_of(arena: std.mem.Allocator, file: *const facts.File) ![]const u8 {
    var text = std.ArrayList(u8).init(arena);
    try facts.json_write(file, text.writer());
    return text.items;
}

test "compile facts: what is written is read back, in one list or several" {
    var prng = PRNG.from_seed_testing();
    for (0..200) |_| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        const file = try file_random(arena, &prng, prng.int_inclusive(u32, 40));
        const text = try json_of(arena, &file);

        var read = file_empty;
        read.facts = try facts.json_read(arena, &.{text});
        try testing.expectEqualDeep(file.facts, read.facts);
        try testing.expectEqual(file.hash(), read.hash());
        try testing.expectEqualStrings(text, try json_of(arena, &read));

        const bytes_max = prng.range_inclusive(u32, 2, 2000);
        const lists = facts.json_lists(arena, &file, bytes_max) catch |err| {
            try testing.expectEqual(error.FactTooLong, err);
            continue;
        };
        for (lists) |list| try testing.expect(list.len <= bytes_max);
        // No list has room for the first fact of the next.
        for (lists[0 .. lists.len - 1], lists[1..]) |list, next| {
            const more = (try facts_first_size(arena, next)) + ",".len;
            try testing.expect(list.len + more > bytes_max);
        }
        read.facts = try facts.json_read(arena, lists);
        try testing.expectEqual(file.hash(), read.hash());
        const whole = try facts.json_lists(arena, &file, @intCast(text.len));
        try testing.expectEqual(1, whole.len);
        try testing.expectEqualStrings(text, whole[0]);
    }
}

/// Facts as a file has them: trees, one after the other, each whole.
fn trees_random(arena: std.mem.Allocator, prng: *PRNG, count: u32) ![]const Fact {
    const list = try arena.alloc(Fact, count);
    var tree: u32 = 0;
    for (list, 0..) |*fact, seq| {
        fact.* = try fact_random(arena, prng, list[tree..seq]);
        if (fact.under == facts.none) tree = @intCast(seq) else fact.under += tree;
    }
    return list;
}

fn tree_count(list: []const Fact) u32 {
    var count: u32 = 0;
    for (list) |*fact| count += @intFromBool(fact.under == facts.none);
    return count;
}

test "compile facts: parts of whole trees are the file's facts, and hash to the same" {
    var prng = PRNG.from_seed_testing();
    var cut: u32 = 0;
    var long: u32 = 0;
    for (0..300) |round| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        var file = file_empty;
        // First a tree alone that has room, so that no seed goes without one.
        const count = if (round == 0) 1 else prng.int_inclusive(u32, 60);
        file.facts = try trees_random(arena, &prng, count);
        const bytes_max = if (round == 0) 6000 else prng.range_inclusive(u32, 300, 6000);
        const parts = facts.parts_cut(arena, file.facts, bytes_max) catch |err| {
            try testing.expectEqual(error.TreeTooLong, err);
            continue;
        };
        if (parts.len > 1) cut += 1;

        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var done: u32 = 0;
        for (parts, 0..) |*part, index| {
            try testing.expectEqual(done, part.first);
            if (file.facts.len > 0) try testing.expectEqual(facts.none, part.facts[0].under);
            const lists = try facts.part_json_lists(arena, part, 65_535);
            try testing.expectEqual(1, lists.len);
            // With a comma for the last: it has two brackets and one comma less.
            try testing.expect(lists[0].len - 1 <= bytes_max);
            if (part.first == 0 and tree_count(part.facts) == 1) {
                // With a byte less than it takes, a tree alone is too long. Only
                // the first: a later one is written with its place in the file,
                // and would take less as the first.
                try testing.expectError(
                    error.TreeTooLong,
                    facts.parts_cut(arena, part.facts, @intCast(lists[0].len - 2)),
                );
                long += 1;
            }
            const back = try facts.part_json_read(arena, part.first, lists);
            try testing.expectEqualDeep(part.*, back);
            facts.part_hash(&hasher, &back);
            for (back.facts, file.facts[done..][0..back.facts.len]) |ours, whole| {
                var same = ours;
                if (same.under != facts.none) same.under += done;
                try testing.expectEqualDeep(whole, same);
            }
            done += @intCast(back.facts.len);
            // Read as if it began elsewhere, it is refused.
            if (back.facts.len > 0) try testing.expectError(
                error.FactsDamaged,
                facts.part_json_read(arena, part.first + 1, lists),
            );
            if (index + 1 == parts.len) continue;
            // The next part's first tree had no room.
            const next = &parts[index + 1];
            const tree = for (next.facts[1..], 1..) |fact, end| {
                if (fact.under == facts.none) break end;
            } else next.facts.len;
            const first = try facts.part_json_lists(arena, &.{
                .first = next.first,
                .facts = next.facts[0..tree],
            }, 65_535);
            try testing.expect(lists[0].len - 1 + first[0].len - 1 > bytes_max);
        }
        try testing.expectEqual(file.facts.len, done);
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        try testing.expectEqual(file.hash(), std.mem.readInt(u128, digest[0..16], .big));
    }
    try testing.expect(cut > 0);
    try testing.expect(long > 0);

    // A fact under one before the part is of no part.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const under = "[[5,10,3,0,0,4,0,3,1,0,\"a\",\"Date\",\"\"]]";
    try testing.expectError(
        error.FactsDamaged,
        facts.part_json_read(arena_state.allocator(), 5, &.{under}),
    );
}

test "compile facts: a tree that was left is not gone back to" {
    const place: facts.Place = .{
        .lifecycle = .handle,
        .start = 0,
        .end = 3,
        .line = 1,
        .action = "a",
    };
    var fact = facts.annotation_fact(
        place,
        .{ .binds = .function, .comment_refused = false, .function = "handle" },
    );
    for ([_]struct { under: []const u32, whole: bool }{
        .{ .under = &.{}, .whole = true },
        .{ .under = &.{facts.none}, .whole = true },
        .{ .under = &.{ facts.none, 0, 1, 0, facts.none, 4 }, .whole = true },
        .{ .under = &.{0}, .whole = false },
        .{ .under = &.{ facts.none, 0, facts.none, 1 }, .whole = false },
        .{ .under = &.{ facts.none, facts.none, 0 }, .whole = false },
    }) |case| {
        var list: [6]Fact = undefined;
        for (case.under, list[0..case.under.len]) |under, *to| {
            fact.under = under;
            to.* = fact;
        }
        try testing.expectEqual(case.whole, facts.trees_whole(list[0..case.under.len]));
    }
}

/// The bytes of a list's first fact: JSON's own reader says where it ends.
fn facts_first_size(arena: std.mem.Allocator, list: []const u8) !usize {
    var scanner = std.json.Scanner.initCompleteInput(arena, list);
    assert(try scanner.next() == .array_begin);
    const start = scanner.cursor;
    try scanner.skipValue();
    return scanner.cursor - start;
}

test "compile facts: JSON as others read it, in the columns' order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var file = file_empty;
    try testing.expectEqualStrings("[]", try json_of(arena, &file));
    try testing.expectEqual(0, (try facts.json_read(arena, &.{"[]"})).len);

    const annotation = facts.annotation_fact(
        .{ .lifecycle = .prefetch, .start = 3, .end = 20, .line = 1, .action = "get_order" },
        .{ .binds = .function, .comment_refused = false, .function = "prefetch" },
    );
    const function = facts.function_fact(
        .{ .lifecycle = .prefetch, .under = 0, .start = 21, .end = 90, .line = 2, .action = "a" },
        .{
            .name = "prefetch",
            .body_start = 30,
            .exported = true,
            .asynchronous = false,
            .expression = false,
        },
    );
    const asked = facts.asked_fact(
        .{ .lifecycle = .prefetch, .under = 1, .start = 21, .end = 90, .line = 2, .action = "a" },
        .queries,
    );
    const query = facts.query_fact(
        .{ .lifecycle = .prefetch, .under = 2, .start = 40, .end = 60, .line = 2, .action = "a" },
        .{
            .gives = .list,
            .sql = "SELECT \"é\"\n\x01",
            .word = "select",
            .plain = true,
            .values = 2,
        },
    );
    const parameter = facts.parameter_fact(
        .{ .lifecycle = .prefetch, .under = 3, .start = 62, .end = 64, .line = 2, .action = "a" },
        .{ .source = .literal, .literal = -7 },
    );
    file.facts = &.{ annotation, function, asked, query, parameter };
    const text = try json_of(arena, &file);
    try testing.expectEqualStrings(
        \\[[0,1,2,1,0,null,3,20,1,0,"get_order","prefetch",""],
    ++
        \\[1,3,2,0,1,0,21,90,2,30,"a","prefetch",""],
    ++
        \\[2,13,2,1,0,1,21,90,2,0,"a","",""],
    ++
        \\[3,5,2,2,3,2,40,60,2,2,"a","select","SELECT \"é\"\n\u0001"],
    ++
        \\[4,6,2,3,0,3,62,64,2,-7,"a","",""]]
    , text);

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const fourth = parsed.array.items[3].array.items;
    try testing.expectEqual(13, fourth.len);
    try testing.expectEqualStrings(facts.query_of(&query).sql, fourth[12].string);
}

test "compile facts: a damaged text is refused, or is another's whole" {
    var prng = PRNG.from_seed_testing();
    var refused: u32 = 0;
    for (0..3000) |_| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        const file = try file_random(arena, &prng, prng.range_inclusive(u32, 1, 4));
        const text = try json_of(arena, &file);
        const at = prng.index(text);
        const parts = "[],\"\\0189-nu \x00\xff";
        const byte = if (prng.boolean()) parts[prng.index(parts)] else prng.int(u8);
        const damaged = try std.mem.concat(arena, u8, switch (prng.int_inclusive(u8, 3)) {
            0 => &.{ text[0..at], &.{byte}, text[at + 1 ..] },
            1 => &.{ text[0..at], &.{byte}, text[at..] },
            2 => &.{ text[0..at], text[at + 1 ..] },
            3 => &.{text[0..at]},
            else => unreachable,
        });
        var read = file_empty;
        read.facts = facts.json_read(arena, &.{damaged}) catch |err| {
            try testing.expectEqual(error.FactsDamaged, err);
            refused += 1;
            continue;
        };
        try testing.expectEqualStrings(damaged, try json_of(arena, &read));
        if (!std.mem.eql(u8, text, damaged)) {
            try testing.expect(read.hash() != file.hash());
        }
        // Each is one its kind's function reads.
        for (read.facts) |*fact| switch (fact.kind) {
            inline else => |kind| _ = @field(facts, @tagName(kind) ++ "_of")(fact),
        };
    }
    try testing.expect(refused > 1000);
}

test "compile facts: each thing a list may not hold" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const good = "[[0,3,0,0,1,null,3,20,1,9,\"\",\"f\",\"\"]]";
    try testing.expectEqual(1, (try facts.json_read(arena, &.{good})).len);
    const query = good[0 .. good.len - 1] ++ ",[1,13,2,1,0,0,3,20,1,0,\"a\",\"\",\"\"]" ++
        ",[2,5,2,1,0,1,3,20,1,1,\"a\",\"\",\"\"]";
    const literal = query ++ ",[3,6,2,3,0,2,3,20,1,-7,\"a\",\"\",\"\"]]";
    try testing.expectEqual(4, (try facts.json_read(arena, &.{literal})).len);
    const path_value = good[0 .. good.len - 1] ++ ",[1,12,1,2,0,0,3,20,1,0,\"a\",\"b\",\"\"]]";
    try testing.expectEqual(2, (try facts.json_read(arena, &.{path_value})).len);
    for ([_][]const u8{
        "",
        "[",
        "{}",
        good ++ " ",
        "[ " ++ good[1..],
        // Its place is another's.
        "[[1,3,0,0,1,null,3,20,1,9,\"\",\"f\",\"\"]]",
        // No such kind, lifecycle, choice, answer.
        "[[0,14,0,0,1,null,3,20,1,9,\"\",\"f\",\"\"]]",
        "[[0,3,7,0,1,null,3,20,1,9,\"\",\"f\",\"\"]]",
        "[[0,3,0,1,1,null,3,20,1,9,\"\",\"f\",\"\"]]",
        "[[0,3,0,0,8,null,3,20,1,9,\"\",\"f\",\"\"]]",
        // Under itself, and under the number that is none.
        "[[0,3,0,0,1,0,3,20,1,9,\"\",\"f\",\"\"]]",
        "[[0,3,0,0,1,4294967295,3,20,1,9,\"\",\"f\",\"\"]]",
        // Ends before it starts; line 0; a body outside it.
        "[[0,3,0,0,1,null,21,20,1,9,\"\",\"f\",\"\"]]",
        "[[0,3,0,0,1,null,3,20,0,9,\"\",\"f\",\"\"]]",
        "[[0,3,0,0,1,null,3,20,1,21,\"\",\"f\",\"\"]]",
        "[[0,3,0,0,1,null,3,20,1,-9,\"\",\"f\",\"\"]]",
        // A function with no name; a plan with no action.
        "[[0,3,0,0,1,null,3,20,1,9,\"\",\"\",\"\"]]",
        "[[0,32,2,1,0,null,3,20,1,0,\"\",\"\",\"\"]]",
        // A parameter under no query, and a number of one that is no literal.
        "[[0,6,2,1,0,null,3,20,1,0,\"a\",\"\",\"\"]]",
        query ++ ",[3,6,2,1,0,2,3,20,1,7,\"a\",\"\",\"\"]]",
        // A query under a function, and under nothing.
        good[0 .. good.len - 1] ++ ",[1,5,2,1,0,0,3,20,1,1,\"a\",\"\",\"\"]]",
        "[[0,5,2,1,0,null,3,20,1,1,\"a\",\"\",\"\"]]",
        // What a prefetch asks, under nothing. Of a route: a value that is
        // not followed with a name, a path's parameter with none, one that is
        // absent, a body's field with a fallback, a text that stands for none.
        "[[0,13,2,1,0,null,3,20,1,0,\"a\",\"\",\"\"]]",
        good[0 .. good.len - 1] ++ ",[1,12,1,1,0,0,3,20,1,0,\"a\",\"b\",\"\"]]",
        good[0 .. good.len - 1] ++ ",[1,12,1,2,0,0,3,20,1,0,\"a\",\"\",\"\"]]",
        good[0 .. good.len - 1] ++ ",[1,12,1,2,1,0,3,20,1,0,\"a\",\"b\",\"\"]]",
        good[0 .. good.len - 1] ++ ",[1,12,1,3,2,0,3,20,1,0,\"a\",\"b\",\"\"]]",
        good[0 .. good.len - 1] ++ ",[1,12,1,4,0,0,3,20,1,0,\"a\",\"b\",\"c\"]]",
        good[0 .. good.len - 1] ++ ",[1,12,1,4,3,0,3,20,1,0,\"a\",\"b\",\"c\"]]",
        // A value under no route's function: under nothing, and under what
        // a prefetch asks.
        "[[0,12,1,2,0,null,3,20,1,0,\"a\",\"b\",\"\"]]",
        good[0 .. good.len - 1] ++ ",[1,13,2,1,0,0,3,20,1,0,\"a\",\"\",\"\"]" ++
            ",[2,12,1,2,0,1,3,20,1,0,\"a\",\"b\",\"\"]]",
        // A parameter and a function, each under a function.
        good[0 .. good.len - 1] ++ ",[1,6,2,3,0,0,3,20,1,-7,\"a\",\"\",\"\"]]",
        good[0 .. good.len - 1] ++ ",[1,3,0,0,1,0,3,20,1,9,\"\",\"g\",\"\"]]",
        // One value more, one less.
        "[[0,3,0,0,1,null,3,20,1,9,\"\",\"f\",\"\",0]]",
        "[[0,3,0,0,1,null,3,20,1,9,\"\",\"f\"]]",
        // A number and a letter written another way.
        "[[0,03,0,0,1,null,3,20,1,9,\"\",\"f\",\"\"]]",
        "[[0,3,-0,0,1,null,3,20,1,9,\"\",\"f\",\"\"]]",
        "[[0,3,0,0,1,null,3,2_0,1,9,\"\",\"f\",\"\"]]",
        "[[0,3,0,0,1,null,3,20,1,9,\"\",\"\\u0066\",\"\"]]",
        "[[0,3,0,0,1,null,3,20,1,9,\"\",\"\\u000a\",\"\"]]",
        "[[0,3,0,0,1,null,3,20,1,9,\"\",\"\\u001F\",\"\"]]",
        "[[0,3,0,0,1,null,3,20,1,9,\"\",\"\xff\",\"\"]]",
        // More than the number holds.
        "[[0,259,0,0,1,null,3,20,1,9,\"\",\"f\",\"\"]]",
        "[[0,3,0,0,1,null,3,4294967296,1,9,\"\",\"f\",\"\"]]",
    }) |text| {
        testing.expectError(error.FactsDamaged, facts.json_read(arena, &.{text})) catch |err| {
            std.debug.print("taken: {s}\n", .{text});
            return err;
        };
    }
    // A list left out, one said twice, one with nothing, none at all.
    const second = "[[1,3,0,0,1,null,3,20,1,9,\"\",\"g\",\"\"]]";
    try testing.expectEqual(2, (try facts.json_read(arena, &.{ good, second })).len);
    for ([_][]const []const u8{
        &.{},
        &.{second},
        &.{ second, good },
        &.{ good, good },
        &.{ good, "[]" },
    }) |lists| try testing.expectError(error.FactsDamaged, facts.json_read(arena, lists));
}

test "compile facts: text that is not UTF-8 is not written" {
    const use = facts.use_fact(.{ .start = 0, .end = 1, .line = 1 }, .{ .name = "\xff" });
    var file = file_empty;
    file.facts = &.{use};
    try testing.expectError(error.TextNotUtf8, facts.json_write(&file, std.io.null_writer));
}

test "compile facts: every field is in the hash" {
    const fact = facts.function_fact(
        .{ .start = 3, .end = 20, .line = 1, .action = "ab" },
        .{
            .name = "cd",
            .body_start = 9,
            .exported = false,
            .asynchronous = false,
            .expression = false,
        },
    );
    var file = file_empty;
    file.facts = &.{fact};
    const hash = file.hash();
    inline for (@typeInfo(Fact).@"struct".fields) |field| {
        var other = fact;
        @field(other, field.name) = switch (@typeInfo(field.type)) {
            .@"enum" => @enumFromInt(@intFromEnum(@field(other, field.name)) + 1),
            .int => @field(other, field.name) -% 1,
            else => "x",
        };
        file.facts = &.{other};
        try testing.expect(file.hash() != hash);
    }
    // A letter moved from one text to the next, and a fact said twice.
    var moved = fact;
    moved.action = "a";
    moved.name = "bcd";
    file.facts = &.{moved};
    try testing.expect(file.hash() != hash);
    file.facts = &.{ fact, fact };
    try testing.expect(file.hash() != hash);
    // Nothing of the file but its facts: the same reading elsewhere.
    file.facts = &.{fact};
    file.path = "src/b.zig";
    try testing.expectEqual(hash, file.hash());
}

test "compile facts: what is of the file alone is before what is of the project" {
    const place: facts.Place = .{ .start = 0, .end = 9, .line = 1, .action = "a" };
    const function = facts.function_fact(place, .{
        .name = "prefetch",
        .body_start = 5,
        .exported = true,
        .asynchronous = false,
        .expression = false,
    });
    var under = place;
    under.under = 0;
    const plan = facts.plan_fact(under, .one_trip);
    under.under = 1;
    const query = facts.query_fact(under, .{
        .gives = .row,
        .sql = "SELECT ?1",
        .word = "select",
        .plain = true,
        .values = 1,
    });
    under.under = 2;
    const parameter = facts.server_parameter_fact(under, .{ .source = .now });
    const list = [_]Fact{ function, plan, query, parameter };
    for (0..list.len + 1) |len| {
        try testing.expectEqual(@min(len, 1), facts.facts_own(list[0..len]).len);
    }
    var taken = facts.facts_under(&list, .server_parameter, 2);
    try testing.expectEqual(&list[3], taken.next().?);
    try testing.expectEqual(null, taken.next());
}
