//! Tests of the build from outside the compiler's application
//! (`compile_orchestrator.zig`), against a stand-in that keeps its rows in
//! memory as the application's tables are. The last one is against the
//! application itself, when one is running.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const annotation_emit = @import("annotation_emit.zig");
const compile_files = @import("compile").files;
const emit = @import("compile").emit;
const facts = @import("compile").facts;
const limits = @import("compile").limits;
const orchestrator = @import("compile_orchestrator.zig");
const scan_test = @import("compile_facts_scan_test.zig");
const scanner = @import("annotation_scanner.zig");

const Source = orchestrator.Source;

/// The application as its rules say it is. What it is told to do wrong is
/// in the fields of `Faults`.
const StandIn = struct {
    arena: std.heap.ArenaAllocator,
    mutex: std.Thread.Mutex = .{},
    faults: Faults = .{},

    builds: std.StringHashMapUnmanaged(Build) = .empty,
    /// By the build, the text's hash and the part, `<id> <hash> <part>`.
    pieces: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// By the text's hash: the build whose pieces were joined.
    texts: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// By the build and the text's hash: how many of its pieces are hashed.
    hashing: std.StringHashMapUnmanaged(u32) = .empty,
    /// By the build, the path and the text's hash: the facts of each part of a
    /// file whose last is not there.
    parts: std.StringHashMapUnmanaged(std.ArrayListUnmanaged([]const facts.Fact)) = .empty,
    /// By the path and the text's hash: the hash of the facts.
    readings: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// The facts of a reading that is of no file.
    apart: std.StringHashMapUnmanaged([]const facts.Fact) = .empty,
    /// The same: the file, with its own facts.
    files: std.StringHashMapUnmanaged(facts.File) = .empty,

    /// Requests answered, whatever they were told.
    requests: u32 = 0,
    /// Requests being answered, and the most there were.
    active: std.atomic.Value(u32) = .init(0),
    active_max: std.atomic.Value(u32) = .init(0),
    pieces_ok: u32 = 0,
    pieces_known: u32 = 0,
    saves_ok: u32 = 0,
    saves: u32 = 0,
    /// Saves of readings that are of no file, which are in no other count: of
    /// several threads' requests nobody knows which come first.
    saves_apart: u32 = 0,
    /// Parts of facts that are not their file's last.
    parts_ok: u32 = 0,
    /// Texts that came within the request that saves their file.
    sources_within: u32 = 0,
    facts_within: u32 = 0,

    const Build = struct {
        files: u32,
        plans: u32,
        zig: u8,
        /// Each reading named, as `readings` has it.
        named: std.ArrayListUnmanaged([]const u8) = .empty,
        sealed: bool = false,
        made: ?emit.Texts = null,
    };

    const Faults = struct {
        made_by: u64 = 0,
        /// Requests carried before nothing is carried any more.
        sends_max: u32 = std.math.maxInt(u32),
        /// Saves that find a piece missing.
        pieces_lost: u32 = 0,
        /// Saves that find the pieces of the facts' text wrong.
        facts_wrong: u32 = 0,
        /// Every save finds other facts than the sender's.
        facts_other: bool = false,
        /// Texts checked that find a piece missing.
        texts_lost: u32 = 0,
        /// A text is never hashed to its end.
        hashing_endless: bool = false,
        /// The last part of a file's facts is never the last.
        part_endless: bool = false,
        /// Parts kept before nothing is carried any more.
        parts_max: u32 = std.math.maxInt(u32),
        /// What saves a plan is not sent.
        plans_unsent: bool = false,
        /// Sources, or pieces of one, that come in with another first byte.
        pieces_wrong: u32 = 0,
        /// Saves that are forgotten once they were answered `ok`.
        readings_lost: u32 = 0,
        answer: ?[]const u8 = null,
        /// What the seal says, and what is said of an output.
        seal: ?[]const u8 = null,
        output: ?[]const u8 = null,
        /// What is said of it from the second time on.
        output_later: ?[]const u8 = null,
    };

    fn init() StandIn {
        return .{ .arena = std.heap.ArenaAllocator.init(testing.allocator) };
    }

    fn deinit(app: *StandIn) void {
        app.arena.deinit();
    }

    fn sender(app: *StandIn) orchestrator.Sender {
        return .{ .context = app, .send_fn = send };
    }

    fn send(
        context: *anyopaque,
        arena: std.mem.Allocator,
        method: orchestrator.Method,
        path: []const u8,
        body: []const u8,
    ) error{ SendFailed, OutOfMemory }![]const u8 {
        const app: *StandIn = @ptrCast(@alignCast(context));
        const active = app.active.fetchAdd(1, .monotonic) + 1;
        defer _ = app.active.fetchSub(1, .monotonic);

        _ = app.active_max.fetchMax(active, .monotonic);

        app.mutex.lock();
        defer app.mutex.unlock();

        const names = [_][]const u8{ limits.plan_prefix, limits.operations_name };
        if (std.mem.endsWith(u8, path, "/files")) for (names) |name| {
            const start = std.fmt.allocPrint(arena, "{{\"path\":\"{s}", .{name}) catch
                return error.OutOfMemory;
            if (!std.mem.startsWith(u8, body, start)) continue;
            const plan = std.mem.eql(u8, name, limits.plan_prefix);
            if (plan and app.faults.plans_unsent) return error.SendFailed;
            const said = app.answer(path, body) catch |err|
                std.debug.panic("a body that no action reads: {s}", .{@errorName(err)});
            app.saves_apart += 1;
            return std.fmt.allocPrint(arena, "<p id=\"answer\">{s}</p>", .{said});
        };
        if (app.faults.sends_max == 0) return error.SendFailed;
        app.faults.sends_max -= 1;
        app.requests += 1;
        if (method == .GET) return app.output(arena, path);
        const said = app.faults.answer orelse
            app.answer(path, body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.debug.panic("a body that no action reads: {s}", .{@errorName(err)}),
        };
        return std.fmt.allocPrint(arena, "<p id=\"answer\">{s}</p>", .{said});
    }

    fn answer(app: *StandIn, path: []const u8, body: []const u8) ![]const u8 {
        const arena = app.arena.allocator();
        var words = std.mem.tokenizeScalar(u8, path, '/');
        assert(std.mem.eql(u8, words.next().?, "builds"));
        const id = words.next().?;
        const action = words.next() orelse {
            const sent = try parse(struct { files: u32, plans: u32, zig: u8 }, arena, body);
            const made_by = if (app.faults.made_by == 0) facts.made_by() else app.faults.made_by;
            if (app.builds.get(id)) |same| {
                if (same.files != sent.files or same.zig != sent.zig) return "other_build";
                if (same.plans != sent.plans) return "other_build";
                return std.fmt.allocPrint(arena, "exists {d}", .{made_by});
            }
            try app.builds.put(arena, try arena.dupe(u8, id), .{
                .files = sent.files,
                .plans = sent.plans,
                .zig = sent.zig,
            });
            return std.fmt.allocPrint(arena, "ok {d}", .{made_by});
        };
        const build = app.builds.getPtr(id).?;
        if (std.mem.eql(u8, action, "seal")) {
            return app.build_seal(build, try parse(struct {
                options: []const u8,
                held_project: ?[]const u8,
                held_manifest: ?[]const u8,
            }, arena, body));
        }
        if (build.sealed) return "build_sealed";
        if (std.mem.eql(u8, action, "names")) {
            return app.names_answer(build, try parse(struct {
                files: []const [2][]const u8,
            }, arena, body));
        }
        if (std.mem.eql(u8, action, "pieces")) return app.piece_put(id, try parse(struct {
            text_hash: []const u8,
            part: u32,
            parts: u32,
            bytes: u32,
            text: []const u8,
        }, arena, body));
        if (std.mem.eql(u8, action, "texts")) return app.text_check(id, try parse(struct {
            text_hash: []const u8,
            bytes: u32,
            parts: u32,
        }, arena, body));
        assert(std.mem.eql(u8, action, "files"));
        return app.file_save(id, try parse(Saved, arena, body));
    }

    /// Strict, as the application's routes are: an unknown field is refused.
    fn parse(comptime T: type, arena: std.mem.Allocator, body: []const u8) !T {
        return std.json.parseFromSliceLeaky(T, arena, body, .{ .allocate = .alloc_always });
    }

    fn piece_put(app: *StandIn, id: []const u8, sent: anytype) ![]const u8 {
        const arena = app.arena.allocator();
        try testing.expectEqual(limits.parts_of(sent.bytes), sent.parts);
        try testing.expect(sent.part < sent.parts);
        const bytes = try text_decoded(arena, sent.text);
        if (sent.part + 1 < sent.parts) try testing.expectEqual(limits.piece_bytes, bytes.len);
        // A source, whose facts begin with `[` instead.
        if (bytes.len > 0 and bytes[0] != '[') app.piece_spoil(bytes);
        // As the application has it: a text of one piece is compared at once.
        if (sent.parts == 1 and !std.mem.eql(u8, &limits.hash_of(bytes), sent.text_hash)) {
            return "text_differs";
        }
        const key = try piece_key(arena, id, sent.text_hash, sent.part);
        if (app.pieces.get(key)) |there| {
            if (!std.mem.eql(u8, there, bytes)) return "piece_differs";
            app.pieces_known += 1;
            return "known";
        }
        try app.pieces.put(arena, key, bytes);
        app.pieces_ok += 1;
        return "ok";
    }

    fn text_decoded(arena: std.mem.Allocator, base64: []const u8) ![]u8 {
        const decoder = std.base64.standard.Decoder;
        const bytes = try arena.alloc(u8, try decoder.calcSizeForSlice(base64));
        try decoder.decode(bytes, base64);
        return bytes;
    }

    fn piece_spoil(app: *StandIn, bytes: []u8) void {
        if (app.faults.pieces_wrong == 0) return;
        app.faults.pieces_wrong -= 1;
        bytes[0] ^= 1;
    }

    fn piece_key(
        arena: std.mem.Allocator,
        id: []const u8,
        hash: []const u8,
        part: u32,
    ) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s} {s} {d}", .{ id, hash, part });
    }

    fn text_check(app: *StandIn, id: []const u8, sent: anytype) ![]const u8 {
        const arena = app.arena.allocator();
        try testing.expectEqual(limits.parts_of(sent.bytes), sent.parts);
        if (app.texts.contains(sent.text_hash)) return "known";
        if (app.faults.texts_lost > 0) {
            app.faults.texts_lost -= 1;
            return "pieces_missing";
        }
        if (app.faults.hashing_endless) return "more";
        const key = try std.mem.join(arena, " ", &.{ id, sent.text_hash });
        const done = app.hashing.get(key) orelse 0;
        if (sent.parts - done > limits.hash_step_parts) {
            const next = done + limits.hash_step_parts;
            _ = try app.text_of(id, sent.text_hash, next) orelse return "pieces_missing";
            try app.hashing.put(arena, key, next);
            return "more";
        }
        const text = try app.text_of(id, sent.text_hash, sent.parts) orelse
            return "pieces_missing";
        if (!std.mem.eql(u8, &limits.hash_of(text), sent.text_hash)) return "text_differs";
        try testing.expectEqual(sent.bytes, text.len);
        try app.texts.put(arena, sent.text_hash, try arena.dupe(u8, id));
        return "ok";
    }

    fn build_seal(app: *StandIn, build: *Build, sent: anytype) ![]const u8 {
        if (app.faults.seal) |said| return said;
        if (build.sealed) return "exists";
        if (build.named.items.len < build.files + build.plans + 1) return "names_short";
        for (build.named.items) |key| if (!app.readings.contains(key)) return "files_missing";
        const arena = app.arena.allocator();
        const id = app.texts.get(sent.options) orelse return "inputs_missing";
        var options = std.ArrayList(u8).init(arena);
        var part: u32 = 0;
        while (app.pieces.get(try piece_key(arena, id, sent.options, part))) |piece| : (part += 1) {
            try options.appendSlice(piece);
        }
        try testing.expectEqualStrings(sent.options, &limits.hash_of(options.items));

        // They were named in this order.
        const files = try arena.alloc(facts.File, build.files);
        for (files, build.named.items[0..build.files]) |*file, key| file.* = app.files.get(key).?;
        const plans = try arena.alloc(compile_files.Plan, build.plans);
        for (plans, build.named.items[build.files..][0..build.plans]) |*plan, key| {
            const path = key[0..std.mem.indexOfScalar(u8, key, ' ').?];
            // Of the source that this build has of that file, as the seal asks.
            const source_hash = for (files) |*file| {
                if (!std.mem.eql(u8, file.path, path[limits.plan_prefix.len..])) continue;
                break try std.fmt.allocPrint(arena, "{x:0>32}", .{file.text_hash});
            } else unreachable;
            var buffer: [limits.reading_text_max]u8 = undefined;
            const text = limits.reading_text(&buffer, source_hash, app.readings.get(key).?);
            try testing.expectEqualStrings(&limits.hash_of(text), key[path.len + 1 ..]);
            plan.* = .{
                .path = path[limits.plan_prefix.len..],
                .facts = app.apart.get(key).?,
            };
        }
        build.made = switch (try compile_files.files_make(arena, &.{
            .files = files,
            .zig = if (build.zig == 1) .server else .process,
            .operations = app.apart.get(build.named.items[build.files + build.plans]).?,
            .options = options.items,
            .plans = plans,
        })) {
            .made => |texts| texts,
            .not_emittable => return "not_emittable",
            .input_damaged => return "input_damaged",
            .too_large => return "too_large",
        };
        build.sealed = true;
        try testing.expectEqual(sent.held_project == null, sent.held_manifest == null);
        const project = sent.held_project orelse return "ok";
        if (!std.mem.eql(u8, project, &limits.hash_of(build.made.?.project))) return "ok";
        const manifest = sent.held_manifest.?;
        if (!std.mem.eql(u8, manifest, &limits.hash_of(build.made.?.manifest))) return "ok";
        return "ok_held";
    }

    fn output(app: *StandIn, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
        if (app.faults.output) |page| {
            if (app.faults.output_later) |later| app.faults.output = later;
            return page;
        }
        var words = std.mem.tokenizeScalar(u8, path, '/');
        assert(std.mem.eql(u8, words.next().?, "builds"));
        const made = app.builds.get(words.next().?).?.made.?;
        assert(std.mem.eql(u8, words.next().?, "outputs"));
        const project = std.mem.eql(u8, words.next().?, "project");
        const part = std.fmt.parseInt(u32, words.next().?, 10) catch unreachable;
        const text = if (project) made.project else made.manifest;
        var parts: compile_files.PartIterator = .{ .rest = text };
        var count: u32 = 0;
        var wanted: []const u8 = "";
        while (parts.next()) |each| : (count += 1) {
            if (count == part) wanted = each;
        }
        const base64 = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(wanted.len));
        return std.fmt.allocPrint(arena, "<p id=\"answer\">ok {d}</p>\n<p id=\"text\">{s}</p>", .{
            count, std.base64.standard.Encoder.encode(base64, wanted),
        });
    }

    fn names_answer(app: *StandIn, build: *Build, sent: anytype) ![]const u8 {
        const arena = app.arena.allocator();
        try testing.expect(sent.files.len > 0);
        try testing.expect(sent.files.len <= limits.names_max);
        var said = std.ArrayList(u8).init(arena);
        try said.appendSlice("ok");
        for (sent.files, 0..) |named, place| {
            const key = try std.mem.join(arena, " ", &named);
            const again = for (build.named.items) |before| {
                if (std.mem.eql(u8, before, key)) break true;
            } else false;
            if (!again) try build.named.append(arena, key);
            if (app.readings.contains(key)) continue;
            const there = if (app.texts.contains(named[1])) "+" else "";
            try said.writer().print(" {d}{s}", .{ place, there });
        }
        try testing.expect(build.named.items.len <= build.files + build.plans + 1);
        return said.items;
    }

    const Saved = struct {
        path: []const u8,
        text_hash: []const u8,
        bytes: u32,
        parts: u32,
        language: u8,
        facts_text_hash: []const u8,
        facts_parts: u32,
        facts_bytes: u32,
        facts_hash: []const u8,
        source: ?[]const u8,
        facts: ?[]const u8,
        facts_part: u32,
        facts_last: bool,
    };

    /// A text whose pieces are all there, joined.
    fn text_of(app: *StandIn, id: []const u8, hash: []const u8, parts: u32) !?[]const u8 {
        const arena = app.arena.allocator();
        var text = std.ArrayList(u8).init(arena);
        for (0..parts) |part| {
            const key = try piece_key(arena, id, hash, @intCast(part));
            try text.appendSlice(app.pieces.get(key) orelse return null);
        }
        return text.items;
    }

    /// Save a reading that is of no file, in one part.
    fn apart_save(app: *StandIn, of: limits.Reading, sent: *const Saved) ![]const u8 {
        const arena = app.arena.allocator();
        const text = try text_decoded(arena, sent.source.?);
        try testing.expectEqual(0, sent.language);
        try testing.expectEqualStrings(sent.text_hash, &limits.hash_of(text));
        try testing.expect(limits.reading_text_valid(of, text, sent.facts_hash));
        const list = try facts.json_read(arena, &.{try text_decoded(arena, sent.facts.?)});
        const hash = try std.fmt.allocPrint(arena, "{x:0>32}", .{facts.facts_hash(list)});
        try testing.expectEqualStrings(sent.facts_hash, hash);
        const key = try std.mem.join(arena, " ", &.{ sent.path, sent.text_hash });
        if (app.readings.contains(key)) return "known";
        try app.readings.put(arena, key, hash);
        try app.apart.put(arena, key, list);
        return "ok";
    }

    fn file_save(app: *StandIn, id: []const u8, sent: Saved) ![]const u8 {
        const arena = app.arena.allocator();
        const of = limits.reading_of(sent.path).?;
        if (of != .file) return app.apart_save(of, &sent);
        app.saves += 1;
        if (app.faults.pieces_lost > 0) {
            app.faults.pieces_lost -= 1;
            return "pieces_missing";
        }
        if (sent.source) |base64| {
            try testing.expectEqual(0, sent.facts_part);
            app.sources_within += 1;
            const source = try text_decoded(arena, base64);
            if (source.len > 0) app.piece_spoil(source);
            try testing.expectEqual(1, sent.parts);
            try testing.expectEqual(sent.bytes, source.len);
            if (!std.mem.eql(u8, &limits.hash_of(source), sent.text_hash)) return "text_differs";
            if (!app.texts.contains(sent.text_hash)) {
                try app.pieces.put(arena, try piece_key(arena, id, sent.text_hash, 0), source);
                try app.texts.put(arena, sent.text_hash, try arena.dupe(u8, id));
            }
        }
        if (!app.texts.contains(sent.text_hash)) return "pieces_missing";
        if (app.faults.facts_wrong > 0) {
            app.faults.facts_wrong -= 1;
            return "text_differs";
        }
        if (app.faults.facts_other) return "facts_differ";
        const text = if (sent.facts) |base64| within: {
            app.facts_within += 1;
            try testing.expectEqual(1, sent.facts_parts);
            break :within try text_decoded(arena, base64);
        } else try app.text_of(id, sent.facts_text_hash, sent.facts_parts) orelse
            return "pieces_missing";
        try testing.expectEqualStrings(sent.facts_text_hash, &limits.hash_of(text));
        try testing.expectEqual(sent.facts_bytes, text.len);

        const key = try std.mem.join(arena, " ", &.{ sent.path, sent.text_hash });
        if (app.readings.contains(key)) return "known";
        const all = try app.part_keep(id, key, &sent, text) orelse return "more";
        const file: facts.File = .{
            .path = sent.path,
            .language = @enumFromInt(sent.language),
            .bytes = sent.bytes,
            .text_hash = try std.fmt.parseInt(u128, sent.text_hash, 16),
            .made_by = facts.made_by(),
            .facts = all,
        };
        // Its own facts only: no plan is among them.
        try testing.expectEqual(file.facts.len, facts.facts_own(file.facts).len);
        const hash = try std.fmt.allocPrint(arena, "{x:0>32}", .{file.hash()});
        if (!std.mem.eql(u8, hash, sent.facts_hash)) return "facts_differ";

        app.saves_ok += 1;
        if (app.faults.readings_lost > 0) {
            app.faults.readings_lost -= 1;
        } else {
            try app.readings.put(arena, key, hash);
            var kept = file;
            kept.path = try arena.dupe(u8, file.path);
            try app.files.put(arena, key, kept);
        }
        return "ok";
    }

    /// Keep a part of a file's facts. All of the file's, once it is the last;
    /// null before.
    fn part_keep(
        app: *StandIn,
        id: []const u8,
        key: []const u8,
        sent: *const Saved,
        text: []const u8,
    ) !?[]const facts.Fact {
        const arena = app.arena.allocator();
        const of_build = try std.mem.join(arena, " ", &.{ id, key });
        const entry = try app.parts.getOrPutValue(arena, of_build, .empty);
        const before = entry.value_ptr;
        if (app.faults.part_endless) return null;
        // One after the other, and a part that is there is not kept again.
        if (sent.facts_part < before.items.len) {
            try testing.expect(!sent.facts_last);
            return null;
        }
        try testing.expectEqual(before.items.len, sent.facts_part);
        var all = std.ArrayList(facts.Fact).init(arena);
        for (before.items) |part| try all.appendSlice(part);
        const first: u32 = @intCast(all.items.len);

        var lists = std.ArrayList([]const u8).init(arena);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| try lists.append(line);
        const part = try facts.part_json_read(arena, first, lists.items);
        const own = try arena.dupe(facts.Fact, part.facts);
        for (own) |*fact| {
            if (fact.under != facts.none) fact.under += first;
        }
        if (!sent.facts_last) {
            try testing.expect(own.len > 0);
            try before.append(arena, own);
            app.parts_ok += 1;
            if (app.parts_ok == app.faults.parts_max) app.faults.sends_max = 0;
            return null;
        }
        try all.appendSlice(own);
        return all.items;
    }
};

/// A project of Zig files, read as the scan reads one.
const Project = struct {
    arena: std.mem.Allocator,
    files: []const Source,
    reads: u32 = 0,
    /// Files whose facts were asked for.
    files_read: u32 = 0,
    /// How often each file has the facts it has.
    trees: u32 = 1,
    operations: []const u8 = "{\"root\":0,\"a\":1}",
    held: ?orchestrator.Held = null,
    id: ?[32]u8 = null,

    fn read(
        context: *anyopaque,
        arena: std.mem.Allocator,
    ) error{ ReadFailed, OutOfMemory }![]const facts.File {
        const project: *Project = @ptrCast(@alignCast(context));
        project.reads += 1;
        project.files_read += @intCast(project.files.len);
        // A file with text is the prefetch of one action, which all of them
        // share, and its plan, which is not the file's own.
        const read_files = try arena.alloc(facts.File, project.files.len);
        for (project.files, read_files) |source, *file| {
            const size: u32 = @intCast(source.text.len);
            const list: []const facts.Fact = if (size == 0) &.{} else list: {
                const place: facts.Place = .{
                    .lifecycle = .prefetch,
                    .start = 0,
                    .end = size,
                    .line = 1,
                    .action = "a",
                };
                var under = place;
                under.under = 0;
                under.line = 2;
                var under_function = under;
                under_function.under = 1;
                const own = [_]facts.Fact{
                    facts.annotation_fact(place, .{
                        .binds = .function,
                        .comment_refused = false,
                        .function = source.path,
                    }),
                    facts.function_fact(under, .{
                        .name = source.path,
                        .body_start = @min(1, size),
                        .exported = true,
                        .asynchronous = false,
                        .expression = false,
                    }),
                };
                var trees = std.ArrayList(facts.Fact).init(arena);
                for (0..project.trees) |tree| {
                    try trees.appendSlice(&own);
                    trees.items[tree * own.len + 1].under = @intCast(tree * own.len);
                }
                try trees.append(facts.plan_fact(under_function, .one_trip));
                break :list trees.items;
            };
            file.* = .{
                .path = source.path,
                .language = .zig,
                .bytes = size,
                .text_hash = std.fmt.parseInt(u128, &limits.hash_of(source.text), 16) catch
                    unreachable,
                .made_by = facts.made_by(),
                .facts = list,
            };
        }
        return read_files;
    }

    fn build(
        project: *Project,
        app: *StandIn,
        file_refused: *[]const u8,
    ) orchestrator.Error!orchestrator.Result {
        var result = try project.build_by(app.sender(), file_refused);
        // The build it gives back is sealed, and no other was sealed for it.
        const built = app.builds.get(&result.build).?;
        assert(built.sealed);
        assert(std.mem.eql(u8, built.made.?.project, result.project));
        assert(std.mem.eql(u8, built.made.?.manifest, result.manifest));
        result.deinit(testing.allocator);
        result.project = "";
        result.manifest = "";
        return result;
    }

    fn build_by(
        project: *Project,
        sender: orchestrator.Sender,
        file_refused: *[]const u8,
    ) orchestrator.Error!orchestrator.Result {
        return orchestrator.build(testing.allocator, &.{
            .files = project.files,
            .zig = .process,
            .operations = project.operations,
            .body_max = null,
            .folder = "framework",
            .held = project.held,
            .id = project.id,
            .reader = .{ .context = project, .read = read },
            .sender = sender,
        }, file_refused);
    }
};

/// `count` small files, in the order of their paths.
fn project_small(arena: std.mem.Allocator, count: u32, beside: []const Source) !Project {
    const files = try arena.alloc(Source, count + beside.len);
    for (files[0..count], 0..) |*file, index| file.* = .{
        .path = try std.fmt.allocPrint(arena, "src/a{d:0>5}.zig", .{index}),
        .text = try std.fmt.allocPrint(arena, "const a = {d};\n", .{index}),
    };
    for (files[count..], beside) |*file, given| file.* = given;
    return .{ .arena = arena, .files = files };
}

test "compile orchestrator: a file is sent once, and never when it is known" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var app = StandIn.init();
    defer app.deinit();

    var refused: []const u8 = "";
    // More than one request names, and more than are sent at once.
    var project = try project_small(arena, 2 * limits.names_max + 1, &.{});
    const first = try project.build(&app, &refused);
    try testing.expectEqual(301, first.named);
    try testing.expectEqual(301, first.sent);
    try testing.expectEqual(0, first.known);
    try testing.expectEqual(301, app.saves);
    // Each in the one request that saves it: the one piece is the options'.
    // Beside each is its plan, and beside all of them the numbers.
    try testing.expectEqual(302, app.saves_apart);
    try testing.expectEqual(301, app.sources_within);
    try testing.expectEqual(301, app.facts_within);
    try testing.expectEqual(1, app.pieces_ok);
    try testing.expectEqual(0, app.pieces_known);
    try testing.expectEqual(1, project.reads);
    try testing.expect(app.active_max.raw <= orchestrator.sending_max);

    // No file is sent, and nothing of what is beside them, which is the same.
    // The sources are read once more, for what follows from all of them.
    const second = try project.build(&app, &refused);
    try testing.expectEqual(301, second.known);
    try testing.expectEqual(0, second.sent);
    try testing.expectEqual(301, app.saves);
    try testing.expectEqual(302, app.saves_apart);
    try testing.expectEqual(1, app.pieces_ok);
    try testing.expectEqual(2, project.reads);
    try testing.expect(!std.mem.eql(u8, &first.build, &second.build));

    // One file changed, and one is new.
    const files = try arena.dupe(Source, project.files);
    files[170].text = "const changed = true;\n";
    var changed: Project = .{
        .arena = arena,
        .files = try std.mem.concat(arena, Source, &.{
            files, &.{.{ .path = "src/b.zig", .text = "" }},
        }),
    };
    const third = try changed.build(&app, &refused);
    try testing.expectEqual(300, third.known);
    try testing.expectEqual(2, third.sent);
    try testing.expectEqual(303, app.saves);
    // An empty file asks for nothing, and has no plan.
    try testing.expectEqual(303, app.saves_apart);
}

// What a build asks of the application and of the reader, counted: time is
// judged on a machine of its own, and these on every change. A number that
// grows is a build that became slower, and one that falls is written down.
test "compile orchestrator: how many requests a build is, and how many files it reads" {
    // A build's start, and its seal.
    const build_requests = 2;
    // Of a file whose source and facts go in the request that saves it, and
    // of its plan: every file here is an action's prefetch, and has one.
    const file_requests = 2;
    // Of the options, when they are not there: a piece, which is hashed, and
    // then the seal again, which had said so.
    const options_requests = 3;
    for ([_]struct {
        files: u32,
        nothing_known: u32,
        one_changed: u32,
        nothing_changed: u32,
        /// Parts of the two generated files. The manifest has a line for
        /// each annotation, and 900 of them are three parts.
        outputs: u32 = 2,
    }{
        .{ .files = 7, .nothing_known = 23, .one_changed = 5, .nothing_changed = 3 },
        .{ .files = 74, .nothing_known = 157, .one_changed = 5, .nothing_changed = 3 },
        // One more name than a request has room for.
        .{ .files = 75, .nothing_known = 160, .one_changed = 6, .nothing_changed = 4 },
        .{
            .files = 900,
            .nothing_known = 1823,
            .one_changed = 17,
            .nothing_changed = 15,
            .outputs = 4,
        },
    }) |case| {
        // The files, a plan for each, and the numbers.
        const names = try std.math.divCeil(u32, 2 * case.files + 1, limits.names_max);
        const fixed = build_requests + names;
        const first = 1 + options_requests + case.outputs;
        try testing.expectEqual(case.nothing_known, fixed + case.files * file_requests + first);
        try testing.expectEqual(case.one_changed, fixed + file_requests);
        try testing.expectEqual(case.nothing_changed, fixed);

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        var app = StandIn.init();
        defer app.deinit();

        var refused: []const u8 = "";
        var project = try project_small(arena, case.files, &.{});
        const made_first = made: {
            const result = try project.build(&app, &refused);
            break :made app.builds.get(&result.build).?.made.?;
        };
        try testing.expectEqual(case.nothing_known, app.requests + app.saves_apart);
        try testing.expectEqual(case.files, project.files_read);

        const files = try arena.dupe(Source, project.files);
        files[case.files / 2].text = "const changed = true;\n";
        // Neither generated file says anything of what changed, so neither is
        // fetched.
        var changed: Project = .{ .arena = arena, .files = files, .held = .{
            .project = made_first.project,
            .manifest = made_first.manifest,
        } };
        app.requests = 0;
        app.saves_apart = 0;
        _ = try changed.build(&app, &refused);
        try testing.expectEqual(case.one_changed, app.requests + app.saves_apart);
        // All of them, for one: the reader is asked for a project, and not
        // for a file. It is 1 when it can be asked for one.
        try testing.expectEqual(case.files, changed.files_read);

        app.requests = 0;
        app.saves_apart = 0;
        changed.files_read = 0;
        _ = try changed.build(&app, &refused);
        try testing.expectEqual(case.nothing_changed, app.requests + app.saves_apart);
        // All again, though the application knows each: the plans are of the
        // whole project, and are made outside. It is 0 when they are made in
        // the application, from the facts it keeps.
        try testing.expectEqual(case.files, changed.files_read);
    }
}

test "compile orchestrator: a project with no file is a build" {
    var app = StandIn.init();
    defer app.deinit();

    var refused: []const u8 = "";
    var project: Project = .{ .arena = testing.allocator, .files = &.{} };
    const result = try project.build(&app, &refused);
    try testing.expectEqual(0, result.named);
    try testing.expectEqual(1, project.reads);
}

test "compile orchestrator: a large file goes in pieces, and a sending cut short goes on" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var app = StandIn.init();
    defer app.deinit();

    var refused: []const u8 = "";
    // 40,000 bytes, four pieces. The characters are of two bytes after the
    // first, so each cut falls inside one.
    const text = "x" ++ "é" ** 19_999 ++ "\n";
    try testing.expectEqual(4, limits.parts_of(text.len));
    var project = try project_small(arena, 0, &.{.{ .path = "src/large.zig", .text = text }});
    // The build's start, its names, two pieces.
    app.faults.sends_max = 4;
    try testing.expectError(error.SendFailed, project.build(&app, &refused));
    try testing.expectEqualStrings("src/large.zig", refused);
    try testing.expectEqual(2, app.pieces_ok);

    // Pieces are their build's: this one sends all four, and is cut after
    // the text was hashed, before the file is saved.
    app.faults.sends_max = 7;
    try testing.expectError(error.SendFailed, project.build(&app, &refused));
    try testing.expectEqual(6, app.pieces_ok);
    try testing.expectEqual(1, app.texts.count());

    // A text that was hashed in one build is not sent in the next: only the
    // facts are, and then what is beside the files.
    app.faults.sends_max = std.math.maxInt(u32);
    const result = try project.build(&app, &refused);
    try testing.expectEqual(1, result.sent);
    try testing.expectEqual(0, app.sources_within);
    try testing.expectEqual(1, app.facts_within);
    try testing.expectEqual(6 + 1, app.pieces_ok);
    try testing.expectEqual(0, app.pieces_known);
    try testing.expectEqual(1, app.saves_ok);
}

test "compile orchestrator: a build that was cut short is gone on with by its id" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var refused: []const u8 = "";
    const id = limits.hash_of("a build that is kept");
    // Cut before each of its requests in turn: start, names, two files, seal,
    // the options sent and hashed, and seal. Then both outputs.
    for (0..10) |sends| {
        var app = StandIn.init();
        defer app.deinit();

        var project = try project_small(arena, 2, &.{});
        project.id = id;
        app.faults.sends_max = @intCast(sends);
        const sealed = sends >= 8;
        try testing.expectError(error.SendFailed, project.build(&app, &refused));
        if (sends > 0) try testing.expectEqual(sealed, app.builds.get(&id).?.sealed);
        app.faults.sends_max = std.math.maxInt(u32);
        // Whoever gives an id asks first whether that build is sealed.
        if (sealed) {
            try testing.expectError(error.AnswerUnknown, project.build(&app, &refused));
            continue;
        }
        const result = try project.build(&app, &refused);
        try testing.expectEqualStrings(&id, &result.build);
        try testing.expectEqual(1, app.builds.count());
        try testing.expectEqual(2, app.saves_ok);
    }
    // The build after one that ended with a wrong piece has an id of its own.
    var app = StandIn.init();
    defer app.deinit();

    var project = try project_small(arena, 1, &.{});
    project.id = id;
    app.faults.pieces_wrong = 1;
    const result = try project.build(&app, &refused);
    try testing.expect(!std.mem.eql(u8, &id, &result.build));
    try testing.expectEqual(2, app.builds.count());
    try testing.expect(!app.builds.get(&id).?.sealed);
}

test "compile orchestrator: the file an error names is there after the build" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    for ([_]bool{ true, false }) |plan| {
        var app = StandIn.init();
        defer app.deinit();

        var refused: []const u8 = "";
        var project = try project_small(arena, 1, &.{});
        // Of its plan, or of the file itself after the start and the names.
        if (plan) app.faults.plans_unsent = true else app.faults.sends_max = 2;
        try testing.expectError(error.SendFailed, project.build(&app, &refused));
        // The caller's own, and no copy the build had, which is gone with it.
        try testing.expectEqual(project.files[0].path.ptr, refused.ptr);
        try testing.expectEqual(project.files[0].path.len, refused.len);
    }
}

test "compile orchestrator: the longest file is hashed in steps" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var refused: []const u8 = "";
    for ([_]struct { parts: u32, steps: u32 }{
        .{ .parts = 16, .steps = 1 },
        .{ .parts = 17, .steps = 2 },
        .{ .parts = 32, .steps = 2 },
        .{ .parts = 88, .steps = 6 },
    }) |case| {
        var app = StandIn.init();
        defer app.deinit();

        const bytes = @min(case.parts * limits.piece_bytes, limits.source_bytes_max);
        const text = try arena.alloc(u8, bytes);
        @memset(text, 'x');
        var project = try project_small(arena, 0, &.{.{ .path = "src/large.zig", .text = text }});
        const result = try project.build(&app, &refused);
        try testing.expectEqual(1, result.sent);
        // Beside what a file of one piece takes, which goes alone.
        try testing.expectEqual(6 + 2 + case.parts + case.steps + 1, app.requests);
    }
    // It asks as often as there can be steps, and no more.
    var app = StandIn.init();
    defer app.deinit();

    const text = "x" ** (limits.hash_step_parts * limits.piece_bytes + 1);
    var project = try project_small(arena, 0, &.{.{ .path = "src/large.zig", .text = text }});
    app.faults.hashing_endless = true;
    try testing.expectError(error.AnswerUnknown, project.build(&app, &refused));
    try testing.expectEqualStrings("src/large.zig", refused);
    try testing.expectEqual(2 + 17 + 2, app.requests);
}

/// A project of one file, whose facts are too long for one action. It can be
/// saved, and not be sealed: what is made of them is too long as well.
fn project_many(arena: std.mem.Allocator) Project {
    return .{
        .arena = arena,
        .files = &.{.{ .path = "src/" ++ "many" ** 25 ++ ".zig", .text = "const a = 1;\n" }},
        .trees = 2000,
    };
}

test "compile orchestrator: facts too long for one action are sent in parts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var refused: []const u8 = "";
    var parts: u32 = 0;
    {
        var app = StandIn.init();
        defer app.deinit();

        var project = project_many(arena);
        try testing.expectError(error.ProjectTooLarge, project.build(&app, &refused));
        try testing.expectEqual(1, app.files.count());
        try testing.expectEqual(1, app.saves_ok);
        try testing.expect(app.parts_ok >= 2);
        parts = app.parts_ok;
        // The source goes with the first, and never again.
        try testing.expectEqual(1, app.sources_within);
        try testing.expectEqual(0, app.pieces_known);
        // It is there whole, and not sent a second time.
        try testing.expectError(error.ProjectTooLarge, project.build(&app, &refused));
        try testing.expectEqual(parts + 1, app.saves);
    }
    // Cut short after each of them, it is gone on with by its id.
    for (1..parts + 1) |kept| {
        var app = StandIn.init();
        defer app.deinit();

        var project = project_many(arena);
        project.id = "0123456789abcdef".* ** 2;
        app.faults.parts_max = @intCast(kept);
        try testing.expectError(error.SendFailed, project.build(&app, &refused));
        try testing.expectEqual(0, app.files.count());
        app.faults = .{};
        try testing.expectError(error.ProjectTooLarge, project.build(&app, &refused));
        try testing.expectEqual(1, app.files.count());
        try testing.expectEqual(parts, app.parts_ok);
        try testing.expectEqual(1, app.saves_ok);
    }
    // An answer that the last part is not the last is none.
    var app = StandIn.init();
    defer app.deinit();

    app.faults.part_endless = true;
    var project = project_many(arena);
    try testing.expectError(error.AnswerUnknown, project.build(&app, &refused));
    try testing.expectEqualStrings(project.files[0].path, refused);
}

test "compile orchestrator: what fits goes within the request that saves a file" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const encoder = std.base64.standard.Encoder;
    var facts_size: usize = 0;
    {
        // The facts of a file whose size has five digits, as those below.
        const file: Source = .{ .path = "src/a.zig", .text = "x" ** 10_000 };
        var project = try project_small(arena, 0, &.{file});
        const read = try Project.read(&project, arena);
        var own = read[0];
        own.facts = facts.facts_own(own.facts);
        const lists = try facts.json_lists(arena, &own, 65_535);
        facts_size = encoder.calcSize(lists[0].len);
    }
    const room = limits.save_text_bytes_max;
    const source_max = room / 4 * 3;
    const both_max = (room - facts_size) / 4 * 3;
    try testing.expect(both_max > 10_000);
    for ([_]struct { bytes: usize, source: u32, facts: u32, pieces: u32, requests: u32 }{
        .{ .bytes = both_max, .source = 1, .facts = 1, .pieces = 0, .requests = 1 },
        .{ .bytes = both_max + 1, .source = 1, .facts = 0, .pieces = 1, .requests = 2 },
        .{ .bytes = source_max, .source = 1, .facts = 0, .pieces = 1, .requests = 2 },
        // A piece, whether it is whole, and the save with the facts.
        .{ .bytes = source_max + 1, .source = 0, .facts = 1, .pieces = 1, .requests = 3 },
        .{ .bytes = limits.piece_bytes + 1, .source = 0, .facts = 1, .pieces = 2, .requests = 4 },
    }) |case| {
        errdefer std.debug.print("a source of {d} bytes\n", .{case.bytes});
        var app = StandIn.init();
        defer app.deinit();

        var refused: []const u8 = "";
        const text = try arena.alloc(u8, case.bytes);
        @memset(text, 'x');
        var project = try project_small(arena, 0, &.{.{ .path = "src/a.zig", .text = text }});
        _ = try project.build(&app, &refused);
        try testing.expectEqual(case.source, app.sources_within);
        try testing.expectEqual(case.facts, app.facts_within);
        try testing.expectEqual(case.pieces + 1, app.pieces_ok);
        // Beside the file: start, names, seal twice, two outputs, and the
        // options, sent and hashed.
        try testing.expectEqual(6 + 2 + case.requests, app.requests);

        // The same text at another path is there already: only the facts
        // are sent, which have the room to themselves.
        project = try project_small(arena, 0, &.{.{ .path = "src/b.zig", .text = text }});
        _ = try project.build(&app, &refused);
        try testing.expectEqual(2, app.saves_ok);
        try testing.expectEqual(case.source, app.sources_within);
        try testing.expectEqual(case.facts + 1, app.facts_within);
    }
}

test "compile orchestrator: a wrong piece ends its build, and the next one is right" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var refused: []const u8 = "";
    for ([_][]const u8{ "const a = 1;\n", "x" ** (limits.piece_bytes + 1) }) |text| {
        const parts = limits.parts_of(@intCast(text.len));
        for (1..orchestrator.builds_max + 1) |wrong| {
            var app = StandIn.init();
            defer app.deinit();

            var project = try project_small(arena, 0, &.{.{ .path = "src/a.zig", .text = text }});
            app.faults.pieces_wrong = @intCast(wrong);
            const failed = wrong == orchestrator.builds_max and parts == 1;
            const result = project.build(&app, &refused);
            if (failed) {
                try testing.expectError(error.FilesMissing, result);
                try testing.expectEqualStrings("src/a.zig", refused);
                try testing.expectEqual(orchestrator.builds_max, app.builds.count());
                try testing.expectEqual(0, app.texts.count());
                try testing.expectEqual(0, app.saves_ok);
                continue;
            }
            // Of two pieces the first two faults are of one build.
            const builds = 1 + (std.math.divCeil(usize, wrong, parts) catch unreachable);
            const built = try result;
            try testing.expectEqual(1, built.sent);
            try testing.expectEqualStrings("", refused);
            try testing.expectEqual(builds, app.builds.count());
            try testing.expectEqual(1, project.reads);
            try testing.expectEqual(1, app.saves_ok);
            // The text that counts is of the build that ended well.
            const joined = app.texts.get(&limits.hash_of(text)).?;
            try testing.expectEqualStrings(&built.build, joined);
        }
    }
}

test "compile orchestrator: facts that came in wrong are sent again, and other facts are not" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    for (1..orchestrator.builds_max + 1) |wrong| {
        var app = StandIn.init();
        defer app.deinit();

        var refused: []const u8 = "";
        var project = try project_small(arena, 1, &.{});
        app.faults.facts_wrong = @intCast(wrong);
        const result = project.build(&app, &refused);
        if (wrong == orchestrator.builds_max) {
            try testing.expectError(error.FilesMissing, result);
            try testing.expectEqualStrings("src/a00000.zig", refused);
            try testing.expectEqual(orchestrator.builds_max, app.builds.count());
            try testing.expectEqual(0, app.saves_ok);
            continue;
        }
        try testing.expectEqual(1, (try result).sent);
        try testing.expectEqual(1 + wrong, app.builds.count());
        try testing.expectEqual(1, app.saves_ok);
    }

    // No second build mends a disagreement about what a text says.
    var app = StandIn.init();
    defer app.deinit();

    var refused: []const u8 = "";
    var project = try project_small(arena, 1, &.{});
    app.faults.facts_other = true;
    try testing.expectError(error.FactsDiffer, project.build(&app, &refused));
    try testing.expectEqualStrings("src/a00000.zig", refused);
    try testing.expectEqual(1, app.builds.count());
}

test "compile orchestrator: each limit of trying, and the one before it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var refused: []const u8 = "";
    for ([_]struct { lost: u32, failed: bool }{
        .{ .lost = orchestrator.file_tries_max - 1, .failed = false },
        .{ .lost = orchestrator.file_tries_max, .failed = true },
    }) |case| {
        var app = StandIn.init();
        defer app.deinit();

        var project = try project_small(arena, 1, &.{});
        app.faults.pieces_lost = case.lost;
        const result = project.build(&app, &refused);
        try testing.expectEqual(orchestrator.file_tries_max, app.saves);
        if (case.failed) {
            try testing.expectError(error.PiecesMissing, result);
            try testing.expectEqualStrings("src/a00000.zig", refused);
        } else try testing.expectEqual(1, (try result).sent);
    }
    // The same when it is a source in pieces that is not whole. It is asked
    // for after each sending.
    const texts_lost_max = orchestrator.file_tries_max;
    for ([_]struct { lost: u32, failed: bool }{
        .{ .lost = texts_lost_max - 1, .failed = false },
        .{ .lost = texts_lost_max, .failed = true },
    }) |case| {
        var app = StandIn.init();
        defer app.deinit();

        const large: Source = .{ .path = "src/large.zig", .text = "x" ** (limits.piece_bytes + 1) };
        var project = try project_small(arena, 0, &.{large});
        app.faults.texts_lost = case.lost;
        const result = project.build(&app, &refused);
        try testing.expectEqual(0, app.faults.texts_lost);
        if (case.failed) {
            try testing.expectError(error.PiecesMissing, result);
            try testing.expectEqual(0, app.saves);
        } else try testing.expectEqual(1, (try result).sent);
    }
    for ([_]struct { lost: u32, failed: bool }{
        .{ .lost = orchestrator.builds_max - 1, .failed = false },
        .{ .lost = orchestrator.builds_max, .failed = true },
    }) |case| {
        var app = StandIn.init();
        defer app.deinit();

        var project = try project_small(arena, 1, &.{});
        app.faults.readings_lost = case.lost;
        const result = project.build(&app, &refused);
        try testing.expectEqual(orchestrator.builds_max, app.builds.count());
        // The sources were read once, whatever the builds.
        try testing.expectEqual(1, project.reads);
        // A build that misses a file is never sealed.
        var sealed: u32 = 0;
        var builds = app.builds.valueIterator();
        while (builds.next()) |each| sealed += @intFromBool(each.sealed);
        try testing.expectEqual(@intFromBool(!case.failed), sealed);
        if (case.failed) {
            try testing.expectError(error.FilesMissing, result);
        } else try testing.expectEqual(1, (try result).sent);
    }
}

test "compile orchestrator: what stops a build, and what an answer may say" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var refused: []const u8 = "";
    var app = StandIn.init();
    defer app.deinit();

    var project = try project_small(arena, 1, &.{});
    app.faults.made_by = facts.made_by() ^ 1;
    try testing.expectError(error.MadeByOther, project.build(&app, &refused));
    for ([_]struct { []const u8, orchestrator.Error }{
        .{ "made_by_other", error.MadeByOther },
        .{ "ok", error.AnswerUnknown }, // With no number.
        .{ "ok 1x", error.AnswerUnknown },
        .{ "OK 1", error.AnswerUnknown },
        .{ "fine", error.AnswerUnknown },
        .{ "", error.AnswerUnknown },
        .{ "exists 1", error.AnswerUnknown },
    }) |case| {
        app.faults.answer = case[0];
        try testing.expectError(case[1], project.build(&app, &refused));
    }
    app.faults = .{};
    try testing.expectEqual(0, app.pieces.count());

    // What the application would not take is never sent.
    for ([_]struct { Source, orchestrator.Error }{
        .{ .{ .path = "../a.zig", .text = "" }, error.PathRefused },
        .{
            .{ .path = "src/b.zig", .text = "x" ** (limits.source_bytes_max + 1) },
            error.FileTooLarge,
        },
    }) |case| {
        var other: Project = .{ .arena = arena, .files = &.{case[0]} };
        const builds = app.builds.count();
        try testing.expectError(case[1], other.build(&app, &refused));
        try testing.expectEqualStrings(case[0].path, refused);
        try testing.expectEqual(builds, app.builds.count());
    }
}

/// A server for one connection, which reads each request once: what came in
/// that read is what was written at once.
const OneRead = struct {
    listener: std.net.Server,
    requests: u32,
    failed: ?anyerror = null,

    const answer = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";

    fn serve(server: *OneRead) void {
        server.serve_all() catch |err| {
            server.failed = err;
        };
    }

    fn serve_all(server: *OneRead) !void {
        const connection = try server.listener.accept();
        // Closed when a request is not whole: the client is not left waiting.
        defer connection.stream.close();

        for (0..server.requests) |_| {
            var buffer: [64 * 1024]u8 = undefined;
            const text = buffer[0..try connection.stream.read(&buffer)];
            const head_end = std.mem.indexOf(u8, text, "\r\n\r\n") orelse return error.HeadCut;
            const length_name = "Content-Length: ";
            const body_len = if (std.mem.indexOf(u8, text[0..head_end], length_name)) |at| length: {
                const value = text[at + length_name.len .. head_end];
                break :length try std.fmt.parseInt(usize, value, 10);
            } else 0;
            if (text.len != head_end + 4 + body_len) return error.BodyInAnotherWrite;
            try connection.stream.writeAll(answer);
        }
        var buffer: [1]u8 = undefined;
        if (try connection.stream.read(&buffer) != 0) return error.MoreCame;
    }
};

test "compile orchestrator: the largest request fits what the application takes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const settings = try std.fs.cwd().readFileAlloc(arena, "packages/compiler/.framework", 4096);
    const key = "\nbody_max = ";
    const start = std.mem.indexOf(u8, settings, key).? + key.len;
    const end = std.mem.indexOfScalarPos(u8, settings, start, '\n').?;
    const body_max = try std.fmt.parseInt(u32, settings[start..end], 10);

    const number = std.math.maxInt(u32);
    const piece = try std.json.stringifyAlloc(arena, .{
        .text_hash = "f" ** 32,
        .part = number,
        .parts = number,
        .bytes = number,
        .text = "x" ** limits.piece_text_bytes,
    }, .{});
    try testing.expect(piece.len <= body_max);
    // A file whose two texts are within the request that saves it.
    const save = try std.json.stringifyAlloc(arena, .{
        .path = "p" ** limits.path_bytes_max,
        .text_hash = "f" ** 32,
        .bytes = number,
        .parts = number,
        .language = number,
        .facts_text_hash = "f" ** 32,
        .facts_parts = number,
        .facts_bytes = number,
        .facts_hash = "f" ** 32,
        .source = "x" ** (limits.save_text_bytes_max / 2),
        .facts = "x" ** (limits.save_text_bytes_max / 2),
    }, .{});
    try testing.expect(save.len <= body_max);
    // Not twice as much either: nothing larger is ever sent.
    try testing.expect(body_max < 2 * piece.len);
}

test "compile orchestrator: a request is one write, and all go over one connection" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const requests = [_]struct { orchestrator.Method, []const u8 }{
        .{ .POST, "" },
        .{ .POST, "{\"files\": 1}" },
        .{ .GET, "" },
        // The largest there is: a piece of a text.
        .{ .POST, "x" ** (16 * 1024) },
        .{ .POST, "{}" },
    };
    var server: OneRead = .{
        .listener = try std.net.Address.initIp4(.{ 127, 0, 0, 1 }, 0).listen(.{}),
        .requests = requests.len,
    };
    defer server.listener.deinit();

    const thread = try std.Thread.spawn(.{}, OneRead.serve, .{&server});
    const sent = sent: {
        // Joined once the client has closed its connection, whatever it met.
        defer thread.join();

        const port = server.listener.listen_address.getPort();
        var http = orchestrator.Http.init(testing.allocator, port);
        defer http.deinit();

        const sender = http.sender();
        for (requests, 0..) |request, count| {
            const method, const body = request;
            const said = sender.send_fn(sender.context, arena, method, "/builds/a", body) catch
                break :sent count;
            try testing.expectEqualStrings("ok", said);
        }
        break :sent requests.len;
    };
    if (server.failed) |err| return err;
    try testing.expectEqual(requests.len, sent);
}

test "compile orchestrator: the options are sent as they are" {
    var refused: []const u8 = "";
    for ([_]struct { wrong: u32, lost: u32, builds: u32, failed: ?orchestrator.Error }{
        .{ .wrong = 1, .lost = 0, .builds = 2, .failed = null },
        .{ .wrong = orchestrator.builds_max, .lost = 0, .builds = 3, .failed = error.FilesMissing },
        .{ .wrong = 0, .lost = 1, .builds = 1, .failed = null },
        .{ .wrong = 0, .lost = 2, .builds = 1, .failed = error.PiecesMissing },
    }) |case| {
        var app = StandIn.init();
        defer app.deinit();

        // With no file the first piece there is is of these.
        var project: Project = .{ .arena = testing.allocator, .files = &.{} };
        app.faults.pieces_wrong = case.wrong;
        app.faults.texts_lost = case.lost;
        const result = project.build(&app, &refused);
        if (case.failed) |failed| {
            try testing.expectError(failed, result);
        } else try testing.expectEqual(0, (try result).named);
        try testing.expectEqual(case.builds, app.builds.count());
    }
}

test "compile orchestrator: a generated file of more than one part comes back whole" {
    var app = StandIn.init();
    defer app.deinit();

    var refused: []const u8 = "";
    var project: Project = .{
        .arena = testing.allocator,
        .files = &.{},
        .operations = "{\"root\":0,\"last\":400}",
    };
    // `Project.build` compares it with what was made.
    const result = try project.build(&app, &refused);
    const made = app.builds.get(&result.build).?.made.?;
    try testing.expect(made.project.len > limits.output_part_bytes);

    // Of an action with no number nothing is written, nor of too many.
    project.operations = "{\"root\":1}";
    try testing.expectError(error.ProjectRefused, project.build(&app, &refused));
    project.operations = "{\"root\":0,";
    try testing.expectError(error.ProjectRefused, project.build(&app, &refused));
    project.operations = "{\"root\":0,\"last\":1000}";
    try testing.expectError(error.ProjectTooLarge, project.build(&app, &refused));
}

test "compile orchestrator: a generated file is fetched unless it is the one held" {
    var app = StandIn.init();
    defer app.deinit();

    var refused: []const u8 = "";
    var project: Project = .{ .arena = testing.allocator, .files = &.{} };
    const first = try project.build(&app, &refused);
    const made = app.builds.get(&first.build).?.made.?;
    for ([_]struct { project: []const u8, manifest: []const u8, fetched: u32 }{
        .{ .project = made.project, .manifest = made.manifest, .fetched = 0 },
        // `Project.build` compares what it is given with what was made.
        .{ .project = made.manifest, .manifest = made.manifest, .fetched = 2 },
        .{ .project = made.project, .manifest = "", .fetched = 2 },
    }) |case| {
        project.held = .{ .project = case.project, .manifest = case.manifest };
        app.requests = 0;
        _ = try project.build(&app, &refused);
        // Start, names and seal: with no file there are the numbers.
        try testing.expectEqual(3 + case.fetched, app.requests);
    }
}

test "compile orchestrator: what a seal and a generated file may say" {
    var app = StandIn.init();
    defer app.deinit();

    var refused: []const u8 = "";
    var project: Project = .{ .arena = testing.allocator, .files = &.{} };
    for ([_]struct { []const u8, orchestrator.Error, u32 }{
        .{ "inputs_missing", error.AnswerUnknown, 6 }, // And so after they were sent.
        .{ "ok_held", error.AnswerUnknown, 3 }, // Nothing was said to be held.
        .{ "inputs_differ", error.AnswerUnknown, 3 },
        .{ "made_by_other", error.MadeByOther, 3 },
        .{ "names_short", error.AnswerUnknown, 3 },
        .{ "files_missing", error.FilesMissing, 9 },
        .{ "input_damaged", error.ProjectRefused, 3 },
        .{ "not_emittable", error.ProjectRefused, 3 },
        .{ "too_large", error.ProjectTooLarge, 3 },
        .{ "fine", error.AnswerUnknown, 3 },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        app.faults.seal = case[0];
        app.requests = 0;
        try testing.expectError(case[1], project.build(&app, &refused));
        // Start, names and seal. An answer it does not know sends nothing; the
        // options are two requests and a seal; three builds are begun.
        try testing.expectEqual(case[2], app.requests);
    }
    app.faults.seal = null;
    const text = "<p id=\"text\">";
    for ([_][]const u8{
        "<p id=\"answer\">not_sealed</p>",
        "<p id=\"answer\">not_found 1</p>" ++ text ++ "YQ==</p>",
        "<p id=\"answer\">ok 1</p>", // With no text.
        "<p id=\"answer\">ok</p>" ++ text ++ "YQ==</p>",
        "<p id=\"answer\">ok 0</p>" ++ text ++ "YQ==</p>",
        "<p id=\"answer\">ok 5</p>" ++ text ++ "YQ==</p>",
        "<p id=\"answer\">ok 1</p>" ++ text ++ "</p>",
        "<p id=\"answer\">ok 1</p>" ++ text ++ "YQ</p>",
        "<p id=\"answer\">ok 1</p>" ++ text ++ "Y!==</p>",
    }) |page| {
        errdefer std.debug.print("{s}\n", .{page});
        app.faults.output = page;
        try testing.expectError(error.AnswerUnknown, project.build(&app, &refused));
    }
    // How many parts a file has is said with each, and is always the same.
    app.faults.output = "<p id=\"answer\">ok 2</p>" ++ text ++ "YQ==</p>";
    app.faults.output_later = "<p id=\"answer\">ok 3</p>" ++ text ++ "YQ==</p>";
    try testing.expectError(error.AnswerUnknown, project.build(&app, &refused));
}

/// The repository's own Zig projects whose actions run beside the server.
const projects = [_][]const u8{ "examples/first-app-zig/src", "packages/compiler/src" };

/// A project as `scan` reads it: its files are read from the disk once, and
/// named, sent and read for their facts from that.
const Scanned = struct {
    reading: scan_test.Reading,

    fn read(
        context: *anyopaque,
        arena: std.mem.Allocator,
    ) error{ ReadFailed, OutOfMemory }![]const facts.File {
        const scanned: *Scanned = @ptrCast(@alignCast(context));
        const scan = scanned.reading.scan(.process) catch return error.ReadFailed;
        const compile_facts_scan = @import("compile_facts_scan.zig");
        return (try compile_facts_scan.project_of_scan(arena, &scan)).files;
    }

    fn sources(scanned: *const Scanned, arena: std.mem.Allocator) ![]const Source {
        const files = try arena.alloc(Source, scanned.reading.files.items.len);
        for (scanned.reading.files.items, files) |file, *source| {
            source.* = .{ .path = file.path, .text = file.content };
        }
        std.mem.sort(Source, files, {}, struct {
            fn less(_: void, a: Source, b: Source) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.less);
        return files;
    }
};

/// The `body_max` the projects are built with.
const project_body_max = 16_384;

/// An `operations.json` for these annotations, which not every project here
/// has: a number for each action, with a number nobody has before them and an
/// action that is gone after.
fn operations_text(
    arena: std.mem.Allocator,
    annotations: []const scanner.Annotation,
) ![]const u8 {
    var text = std.ArrayList(u8).init(arena);
    try text.appendSlice("{\n  \"root\": 0");
    var value: u16 = 2;
    for (annotations, 0..) |*ann, index| {
        const there = for (annotations[0..index]) |*before| {
            if (std.mem.eql(u8, before.operation, ann.operation)) break true;
        } else false;
        if (there) continue;
        try text.writer().print(",\n  \"{s}\": {d}", .{ ann.operation, value });
        value += 1;
    }
    try text.writer().print(",\n  \"gone\": {d}\n}}\n", .{value});
    return text.items;
}

/// Both generated files as `scan` writes them of the same sources.
fn texts_of_scan(
    arena: std.mem.Allocator,
    reading: *scan_test.Reading,
    path: []const u8,
    operations: []const u8,
) !emit.Texts {
    const scan = try reading.scan(.process);
    var registry = std.ArrayList(scanner.OperationEntry).init(arena);
    try scanner.registry_parse(arena, "", operations, &registry, std.io.null_writer);
    scanner.registry_derive_mutations(registry.items, scan.annotations, scan.reads, scan.targets);
    const statuses = try annotation_emit.statuses_collect(
        arena,
        &reading.diagnostics,
        scan.annotations,
        scan.statuses,
    );
    const project = try annotation_emit.project_zig_text(
        arena,
        scan.annotations,
        registry.items,
        scan.targets,
        statuses.items,
        project_body_max,
        try std.fs.path.join(arena, &.{ path, "../framework" }),
    );
    return .{
        .project = try std.mem.concat(arena, u8, &.{
            project, try emit.operation_statuses_text(arena, scan.statuses, registry.items),
        }),
        .manifest = try annotation_emit.manifest_text(
            arena,
            scan.annotations,
            scan.targets,
            scan.statuses,
            project_body_max,
        ),
    };
}

/// Build the project twice. Both times the generated files that come back are
/// the scan's, byte for byte.
fn project_build_twice(
    arena: std.mem.Allocator,
    path: []const u8,
    sender: orchestrator.Sender,
) ![2]orchestrator.Result {
    const folder = std.fs.path.dirname(path).?;
    var reading = scan_test.Reading.init(arena);
    try reading.folder_add(path);
    const operations = try operations_text(arena, reading.annotations.items);
    const texts = try texts_of_scan(arena, &reading, path, operations);
    var results: [2]orchestrator.Result = undefined;
    for (&results, 0..) |*result, index| {
        var scanned: Scanned = .{ .reading = scan_test.Reading.init(arena) };
        try scanned.reading.folder_add(path);
        var refused: []const u8 = "";
        result.* = orchestrator.build(testing.allocator, &.{
            .files = try scanned.sources(arena),
            .zig = .process,
            .operations = operations,
            .body_max = project_body_max,
            .folder = try std.fs.path.join(arena, &.{ folder, "framework" }),
            // The second build is given what the first gave back.
            .held = if (index == 0) null else .{
                .project = texts.project,
                .manifest = texts.manifest,
            },
            .reader = .{ .context = &scanned, .read = Scanned.read },
            .sender = sender,
        }, &refused) catch |err| {
            std.debug.print("{s}: {s} {s}\n", .{ path, @errorName(err), refused });
            return err;
        };
        try testing.expectEqualStrings(texts.project, result.project);
        try testing.expectEqualStrings(texts.manifest, result.manifest);
        try testing.expectEqual(index == 1, result.held);
        result.deinit(testing.allocator);
        result.project = "";
        result.manifest = "";
    }
    return results;
}

test "compile orchestrator: the repository's Zig projects, and the compiler itself" {
    var app = StandIn.init();
    defer app.deinit();

    for (projects) |path| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        const first, const second = try project_build_twice(
            arena_state.allocator(),
            path,
            app.sender(),
        );
        try testing.expect(first.named > 1);
        try testing.expectEqual(first.named, first.sent);
        try testing.expectEqual(first.named, second.known);
        try testing.expectEqual(0, second.sent);
    }
}

/// The same by the application itself, listening on `port` with an empty
/// database (`compiler_app_test.zig`). Each save is refused unless the facts
/// it read have the scanner's hash, and each build is sealed and then shown.
pub fn application_check(port: u16) !void {
    assert(port != 0);
    var http = orchestrator.Http.init(testing.allocator, port);
    defer http.deinit();

    for (projects) |path| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();

        const first, const second = try project_build_twice(
            arena_state.allocator(),
            path,
            http.sender(),
        );
        try testing.expect(first.named > 1);
        try testing.expectEqual(first.named, first.sent);
        try testing.expectEqual(0, second.sent);
        try testing.expectEqual(first.named, second.known);
        const arena = arena_state.allocator();
        for ([_]orchestrator.Result{ first, second }) |result| {
            const sender = http.sender();
            const address = try std.fmt.allocPrint(arena, "/builds/{s}", .{&result.build});
            const page = try sender.send_fn(sender.context, arena, .GET, address, "");
            const files = result.named;
            const shown = try std.fmt.allocPrint(arena, ">{d} files, 0 errors<", .{files});
            try testing.expect(std.mem.indexOf(u8, page, shown) != null);
        }
    }

    // The longest file there is, which no test of the application's own can
    // send: its 88 pieces are more than a `.test` holds.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const large: Source = .{ .path = "src/large.zig", .text = "x" ** limits.source_bytes_max };
    var project = try project_small(arena_state.allocator(), 0, &.{large});
    var refused: []const u8 = "";
    var result = try project.build_by(http.sender(), &refused);
    defer result.deinit(testing.allocator);

    try testing.expectEqual(1, result.sent);

    // Each part of the longest there are is saved. Its build is not sealed:
    // one action takes no more facts than one part holds.
    var many = project_many(arena_state.allocator());
    try testing.expectError(error.ProjectTooLarge, many.build_by(http.sender(), &refused));
}
