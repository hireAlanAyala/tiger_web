//! A build of a project by the compiler's own application
//! (`packages/compiler`), from outside of it: every file's text is hashed
//! and named, and what the application has not read yet is read here and
//! sent. The application holds no file and no clock; what it is told comes
//! from here.
//!
//! `compile_way.zig` calls it, for a build that is asked to be made this way.
//! What it leaves is a sealed build: every file's facts, in the application's
//! database, each with the hash the scanner gives them, and the generated
//! files made of them, whose text it gives back. It writes nothing to the
//! project.
//!
//! - **The bytes hashed are the bytes sent.** A file's text is given once,
//!   read by whoever calls. It is hashed, cut in pieces and read for its
//!   facts from that one buffer, and hashed again before it is sent.
//! - **A source counts once the application has hashed it** (`check_text`,
//!   or `save_file` when it came within that request). One it has hashed for
//!   any build is not sent again: it says which when the files are named.
//! - **A small file is one request**: the one that saves it has its source
//!   and its facts. Only what does not fit goes before it, in pieces.
//! - **Facts too long for one request's action go in parts** of whole trees,
//!   one after the other. Only the last makes the file one that is known.
//! - **A file is sent or is known**, and none is both.
//! - **Every loop has a bound.** Each is a constant below, with its reason.
//! - **An answer that is not known is an error**, and never taken for `ok`.

const std = @import("std");
const assert = std.debug.assert;

const compile_files = @import("compile").files;
const facts = @import("compile").facts;
const limits = @import("compile").limits;

/// The files sent at the same time. Their pieces do not hang on each
/// other, and the server saves one at a time whatever we do, so more would
/// win only the trips.
pub const sending_max = 4;

/// How often one file is sent in one build. The application forgets no
/// piece, so one that is missing after it was sent was lost on the way,
/// once; twice is a fault that a third time does not mend.
pub const file_tries_max = 2;

/// How many builds are begun: another when files that were sent are missing,
/// or when a piece came in wrong. A piece is its build's alone and is never
/// changed, so a wrong one is left behind with its build.
pub const builds_max = 3;

/// The bytes of one request's names. They are counted twice against the
/// application's `body_max` of 16,384: as its body, and as the data its
/// route gives, where the list is a text within JSON and each of a file's
/// four quotes is escaped.
const names_bytes_max = 16_000;

/// What a file's name takes of that beside its path: the hash, four
/// escaped quotes, two brackets and two commas.
const name_bytes_beside = 32 + 4 * 2 + 2 + 2;

/// The longest answer read: a build's page, which no request here asks for,
/// is the longest the application has.
pub const answer_bytes_max = 130_560;

/// The longest request: a piece as base64, and its numbers.
pub const request_bytes_max = 16_384;

comptime {
    assert(names_bytes_max < request_bytes_max);
    assert(limits.piece_text_bytes + 256 < request_bytes_max);
    assert(limits.save_text_bytes_max + limits.path_bytes_max + 512 < request_bytes_max);
    // A request names one file at the least.
    assert(limits.path_bytes_max + name_bytes_beside < names_bytes_max);
}

/// A file of the project: its path from the project's folder, and its text,
/// which nobody changes until the build has ended.
pub const Source = struct { path: []const u8, text: []const u8 };

/// What reads the sources for their facts, asked once however many builds
/// are begun, and when every file is known too: what follows from more than
/// one file (the plans, after each file's own facts) is worked out outside
/// of the application for every build, and sent when it is not there. It reads the texts of
/// `Options.files` and never the disk again: a file saved during the build
/// would be another one than was hashed (`Run.sources_read` asserts it).
pub const Reader = struct {
    context: *anyopaque,
    read: *const fn (
        context: *anyopaque,
        arena: std.mem.Allocator,
    ) error{ ReadFailed, OutOfMemory }![]const facts.File,
};

pub const Method = enum { GET, POST };

/// What carries a request to the application. It is called by
/// `sending_max` threads at once.
pub const Sender = struct {
    context: *anyopaque,
    send_fn: *const fn (
        context: *anyopaque,
        arena: std.mem.Allocator,
        method: Method,
        path: []const u8,
        body: []const u8,
    ) error{ SendFailed, OutOfMemory }![]const u8,

    /// The body of the answer, of `arena`.
    fn send(
        sender: Sender,
        arena: std.mem.Allocator,
        method: Method,
        path: []const u8,
        body: []const u8,
    ) error{ SendFailed, OutOfMemory }![]const u8 {
        assert(path[0] == '/');
        assert(body.len <= request_bytes_max);
        const answer = try sender.send_fn(sender.context, arena, method, path, body);
        assert(answer.len <= answer_bytes_max);
        return answer;
    }
};

pub const Options = struct {
    /// In the order of their paths, none twice.
    files: []const Source,
    /// Where the project's Zig runs: some facts of a Zig file follow from
    /// it, so it is part of a reading's name.
    zig: @FieldType(facts.Options, "zig"),
    /// The project's `operations.json`, in which every action has its number.
    operations: []const u8,
    /// As `.framework` has it, or null.
    body_max: ?u32,
    /// Where the project file is written, from the project's folder.
    folder: []const u8,
    /// The id of the first build that is begun, when whoever calls will ask
    /// for it by that: after a process was killed, whether its build was
    /// sealed. One that was begun and not sealed is gone on with, of the same
    /// files. A build begun after it, when a file was missing, has a random
    /// id, as all have when this is null.
    id: ?[32]u8 = null,
    /// The two generated files of an earlier build, when whoever calls has
    /// them: they are fetched only when this build's are others.
    held: ?Held = null,
    reader: Reader,
    sender: Sender,
};

pub const Held = struct { project: []const u8, manifest: []const u8 };

pub const Result = struct {
    /// The build's id, as it is in the application's addresses.
    build: [32]u8,
    named: u32,
    sent: u32,
    known: u32,
    /// The project file and the manifest, of the allocator `build` was given.
    project: []const u8,
    manifest: []const u8,
    /// Both are the ones of `Options.held`, and were not fetched.
    held: bool,

    pub fn deinit(result: *const Result, gpa: std.mem.Allocator) void {
        gpa.free(result.project);
        gpa.free(result.manifest);
    }
};

pub const Error = error{
    OutOfMemory,
    SendFailed,
    ReadFailed,
    ThreadsExhausted,
    /// The application is of another Kissly: its facts are not ours.
    MadeByOther,
    /// These name a file, in `file_refused`: the scanner takes the project.
    PathRefused,
    FileTooLarge,
    FactsTooLarge,
    TextNotUtf8,
    /// Sent `file_tries_max` times, and pieces of it are still missing.
    PiecesMissing,
    /// The application made other facts of what it was sent.
    FactsDiffer,
    /// What beside the files a build is made of is not what it is to be, or
    /// no generated file can be written from it: the scanner takes the
    /// project, or says what is wrong.
    ProjectRefused,
    /// More facts or longer files than one action has room for.
    ProjectTooLarge,
    /// `builds_max` builds were begun, and each missed a file, or had a
    /// wrong piece of one.
    FilesMissing,
    /// It said what this version does not know, or what cannot be.
    AnswerUnknown,
};

/// Why a file was not sent.
const SendError = Error || error{
    /// The application holds another piece of this text than ours. This
    /// build cannot end well, and the next one has pieces of its own.
    PieceWrong,
};

/// A text and its name. Made by `of` alone.
const Text = struct {
    bytes: []const u8,
    hash: [32]u8,

    fn of(bytes: []const u8) Text {
        return .{ .bytes = bytes, .hash = limits.hash_of(bytes) };
    }

    fn parts(text: *const Text) u32 {
        return limits.parts_of(@intCast(text.bytes.len));
    }

    fn part(text: *const Text, index: u32) []const u8 {
        assert(index < text.parts());
        const start = index * limits.piece_bytes;
        const end = @min(start + limits.piece_bytes, text.bytes.len);
        // Every piece but the last is whole (the application's rule 3).
        if (index + 1 < text.parts()) assert(end - start == limits.piece_bytes);
        return text.bytes[start..end];
    }
};

/// What a build names: a file, or a reading that is of none
/// (`limits.Reading`), which has the same life.
const Reading = struct {
    of: limits.Reading,
    path: []const u8,
    /// The file it is of, as the caller named it, or `path` when it is of
    /// none. It is there after the build too (`file_refused`).
    file: []const u8,
    text: Text,
    /// Only what is kept under this name.
    facts: []const facts.Fact,
    /// Null: it is of no file.
    language: ?facts.Language,
    state: enum { named, unread, known, sent } = .named,
    /// Of an unread file: the application has its text, and lacks its facts.
    text_there: bool = false,
};

/// Build the project: when this returns, the application holds the facts of
/// every file, and the build is sealed. `gpa` is used by several threads at
/// once. For an error that names a file, `file_refused` is its path, and the
/// slice is the caller's own: nothing of this build is left to point at.
pub fn build(
    gpa: std.mem.Allocator,
    options: *const Options,
    file_refused: *[]const u8,
) Error!Result {
    assert(options.files.len <= limits.files_max);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const texts = try arena.alloc(Text, options.files.len);
    for (options.files, texts, 0..) |source, *text, index| {
        if (index > 0) {
            assert(std.mem.lessThan(u8, options.files[index - 1].path, source.path));
        }
        file_refused.* = source.path;
        if (!limits.path_valid(source.path)) return error.PathRefused;
        if (source.text.len > limits.source_bytes_max) return error.FileTooLarge;
        text.* = Text.of(source.text);
    }
    file_refused.* = "";

    const read = try sources_read(arena, options, texts);
    var run: Run = .{
        .gpa = gpa,
        .arena = arena,
        .options = options,
        .readings = try readings_of(arena, options, texts, read),
        .file_refused = file_refused,
        .options_text = Text.of(try json(arena, compile_files.Options{
            .body_max = options.body_max,
            .folder = options.folder,
        })),
    };
    if (options.id) |*id| assert(limits.hash_valid(id));
    for (0..builds_max) |index| {
        for (run.readings) |*reading| reading.state = .named;
        const id = if (index == 0) options.id else null;
        if (try run.build_once(id)) |result| return result;
    }
    return error.FilesMissing;
}

/// The files, and after them what is of none: the plans of those that have
/// any, and the numbers.
fn readings_of(
    arena: std.mem.Allocator,
    options: *const Options,
    texts: []const Text,
    read: []const facts.File,
) error{ OutOfMemory, ProjectRefused }![]Reading {
    var readings = std.ArrayList(Reading).init(arena);
    for (texts, read, options.files) |*text, *file, *source| {
        assert(std.mem.eql(u8, file.path, source.path));
        try readings.append(.{
            .of = .file,
            .path = source.path,
            .file = source.path,
            .text = text.*,
            // What follows from another file is never kept under this one.
            .facts = facts.facts_own(file.facts),
            .language = file.language,
        });
    }
    for (texts, read, options.files) |*text, *file, *source| {
        const apart = try facts.plan_apart(arena, file.facts);
        if (apart.len == 0) continue;
        const path = try std.mem.concat(arena, u8, &.{ limits.plan_prefix, source.path });
        var plan = try reading_apart(arena, .plan, path, &text.hash, apart);
        plan.file = source.path;
        try readings.append(plan);
    }
    const operations = compile_files.operations_read(arena, options.operations) catch |err| {
        return switch (err) {
            error.InputDamaged => error.ProjectRefused,
            error.OutOfMemory => error.OutOfMemory,
        };
    };
    try readings.append(
        try reading_apart(arena, .operations, limits.operations_name, null, operations),
    );
    assert(readings.items.len > options.files.len);
    return readings.items;
}

/// A reading that is of no file: its text says what its facts are known by.
fn reading_apart(
    arena: std.mem.Allocator,
    of: limits.Reading,
    path: []const u8,
    source_hash: ?[]const u8,
    list: []const facts.Fact,
) error{OutOfMemory}!Reading {
    assert(limits.reading_of(path) == of);
    const buffer = try arena.create([limits.reading_text_max]u8);
    const text = limits.reading_text(buffer, source_hash, &hash_text(facts.facts_hash(list)));
    return .{
        .of = of,
        .path = path,
        .file = path,
        .text = Text.of(text),
        .facts = list,
        .language = null,
    };
}

fn sources_read(
    arena: std.mem.Allocator,
    options: *const Options,
    texts: []const Text,
) error{ ReadFailed, OutOfMemory }![]const facts.File {
    const read = try options.reader.read(options.reader.context, arena);
    // The reader read what we hashed, every file of it, and no other.
    facts.files_check(read);
    assert(read.len == texts.len);
    for (read, options.files, texts) |*file, *ours, *text| {
        assert(std.mem.eql(u8, file.path, ours.path));
        assert(file.bytes == text.bytes.len);
        assert(std.mem.eql(u8, &hash_text(file.text_hash), &text.hash));
    }
    return read;
}

const Run = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    options: *const Options,
    /// What a build names: every file, and then what is of none.
    readings: []Reading,
    file_refused: *[]const u8,
    /// What a build is made of beside them.
    options_text: Text,

    /// One build, sealed, or null when the application says at its end that
    /// it lacks a file, or a piece of one came in wrong. `id_given` is of a
    /// build that may have been begun.
    fn build_once(run: *Run, id_given: ?[32]u8) Error!?Result {
        run.file_refused.* = "";
        const id = id_given orelse std.fmt.bytesToHex(random: {
            var bytes: [16]u8 = undefined;
            std.crypto.random.bytes(&bytes);
            break :random bytes;
        }, .lower);
        try run.start(&id, id_given != null);
        try run.name(&id);

        var unread = std.ArrayList(*Reading).init(run.arena);
        for (run.readings) |*file| switch (file.state) {
            .unread => try unread.append(file),
            .known => {},
            .named, .sent => unreachable, // `name` was told of each.
        };
        if (unread.items.len > 0) {
            if (!try run.files_send(&id, unread.items)) return null;
        }

        const same = switch (try run.seal_whole(&id) orelse return null) {
            .sealed => false,
            .sealed_held => true,
            .options_missing => unreachable, // They were sent.
        };
        const held = run.options.held;
        const project = if (same)
            try run.gpa.dupe(u8, held.?.project)
        else
            try run.output(&id, "project");
        errdefer run.gpa.free(project);

        const manifest = if (same)
            try run.gpa.dupe(u8, held.?.manifest)
        else
            try run.output(&id, "manifest");
        errdefer comptime unreachable;

        var result: Result = .{
            .build = id,
            .named = @intCast(run.options.files.len),
            .sent = 0,
            .known = 0,
            .project = project,
            .manifest = manifest,
            .held = same,
        };
        for (run.readings) |*reading| {
            const counted = reading.of == .file;
            switch (reading.state) {
                .sent => result.sent += @intFromBool(counted),
                .known => result.known += @intFromBool(counted),
                .named, .unread => unreachable,
            }
        }
        // Every file was sent or known, once.
        assert(result.sent + result.known == result.named);
        assert(result.sent <= unread.items.len);
        return result;
    }

    /// Send the text of the options. False: a piece came in wrong.
    fn options_send(run: *Run, id: *const [32]u8) Error!bool {
        var next = std.atomic.Value(u32).init(0);
        const sender: FileSender = .{ .run = run, .id = id, .files = &.{}, .next = &next };
        const whole = sender.text_ensure(run.arena, &run.options_text) catch |err| switch (err) {
            error.PieceWrong => return false,
            else => |cause| return cause,
        };
        if (!whole) return error.PiecesMissing;
        return true;
    }

    /// A generated file, of `gpa`: every part of it, in order.
    fn output(run: *Run, id: *const [32]u8, output_name: []const u8) Error![]const u8 {
        var text = std.ArrayList(u8).init(run.gpa);
        errdefer text.deinit();

        var parts: u32 = 1;
        var part: u32 = 0;
        while (part < parts) : (part += 1) {
            const path = try std.fmt.allocPrint(
                run.arena,
                "/builds/{s}/outputs/{s}/{d}",
                .{ id, output_name, part },
            );
            const page = try run.options.sender.send(run.arena, .GET, path, "");
            const answer = try Answer.read(enum { ok, not_found, not_sealed }, page);
            // It was sealed above, with both files.
            if (answer.status != .ok) return error.AnswerUnknown;
            const said = std.fmt.parseInt(u32, answer.rest, 10) catch return error.AnswerUnknown;
            if (said == 0 or said > limits.output_parts_max) return error.AnswerUnknown;
            if (part > 0 and said != parts) return error.AnswerUnknown;
            parts = said;
            const base64 = try Answer.text(page);
            const decoder = std.base64.standard.Decoder;
            const size = decoder.calcSizeForSlice(base64) catch return error.AnswerUnknown;
            if (size == 0 or size > limits.output_part_bytes) return error.AnswerUnknown;
            decoder.decode(try text.addManyAsSlice(size), base64) catch
                return error.AnswerUnknown;
        }
        assert(part == parts);
        assert(text.items.len > 0);
        return text.toOwnedSlice();
    }

    const Sealed = union(enum) {
        sealed,
        /// And both generated files are the ones given in `Options.held`. The
        /// application says so, of what it made: nothing here concludes it.
        sealed_held,
        /// The text of the options is not there yet.
        options_missing,
    };

    /// End the build. Of the options' text the application is asked nothing
    /// first: most builds have the one of the build before. Null
    /// when a file it named has no reading, or a piece came in wrong.
    fn seal_whole(run: *Run, id: *const [32]u8) Error!?Sealed {
        const first = try run.seal(id) orelse return null;
        switch (first) {
            .sealed, .sealed_held => return first,
            .options_missing => if (!try run.options_send(id)) return null,
        }
        const second = try run.seal(id) orelse return null;
        // It was hashed there, and no text is ever taken away.
        if (second == .options_missing) return error.AnswerUnknown;
        return second;
    }

    /// End the build, which is then shown and takes nothing more. Null when
    /// a file it named has no reading.
    fn seal(run: *Run, id: *const [32]u8) Error!?Sealed {
        const held = run.options.held;
        const held_project: ?[32]u8 = if (held) |files| limits.hash_of(files.project) else null;
        const held_manifest: ?[32]u8 = if (held) |files| limits.hash_of(files.manifest) else null;
        const path = try std.fmt.allocPrint(run.arena, "/builds/{s}/seal", .{id});
        const answer = try Answer.read(
            enum {
                ok,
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
            },
            try run.options.sender.send(run.arena, .POST, path, try json(run.arena, .{
                .options = @as([]const u8, &run.options_text.hash),
                .held_project = if (held_project) |*hash| @as([]const u8, hash) else null,
                .held_manifest = if (held_manifest) |*hash| @as([]const u8, hash) else null,
            })),
        );
        switch (answer.status) {
            // Sealed already is as good: the id is ours alone.
            .ok, .exists => return .sealed,
            .ok_held => {
                if (held == null) return error.AnswerUnknown;
                return .sealed_held;
            },
            .files_missing => return null,
            .inputs_missing => return .options_missing,
            .made_by_other => return error.MadeByOther,
            // Every file was named, or `name` had failed.
            .build_unknown, .names_short => return error.AnswerUnknown,
            // The id is ours alone, and the hashes are hashes.
            .malformed, .inputs_differ => return error.AnswerUnknown,
            .input_damaged, .not_emittable => return error.ProjectRefused,
            .too_large => return error.ProjectTooLarge,
        }
    }

    fn start(run: *Run, id: *const [32]u8, begun: bool) Error!void {
        var plans: u32 = 0;
        for (run.readings) |*reading| plans += @intFromBool(reading.of == .plan);
        assert(run.readings.len == run.options.files.len + plans + 1);
        const body = try json(run.arena, .{
            .files = run.options.files.len,
            .plans = plans,
            .zig = @as(u8, switch (run.options.zig) {
                .server => 1,
                .process => 2,
            }),
        });
        const path = try std.fmt.allocPrint(run.arena, "/builds/{s}", .{id});
        const answer = try Answer.read(
            enum { ok, exists, made_by_other, other_build, malformed, too_many },
            try run.options.sender.send(run.arena, .POST, path, body),
        );
        switch (answer.status) {
            .ok => {},
            // Of as many files. That they are the same ones is asked where
            // they are named.
            .exists => if (!begun) return error.AnswerUnknown,
            .made_by_other => return error.MadeByOther,
            // The id is 128 random bits, or was given to one project, and the
            // rest was checked.
            .other_build, .malformed, .too_many => return error.AnswerUnknown,
        }
        const made_by = std.fmt.parseInt(u64, answer.rest, 10) catch return error.AnswerUnknown;
        if (made_by != facts.made_by()) return error.MadeByOther;
    }

    /// Name every reading, and learn which of them nobody has read.
    fn name(run: *Run, id: *const [32]u8) Error!void {
        const path = try std.fmt.allocPrint(run.arena, "/builds/{s}/names", .{id});
        var from: usize = 0;
        // Ends: each turn names one file at the least.
        while (from < run.readings.len) {
            var to = from;
            var bytes: usize = 0;
            while (to < run.readings.len and to - from < limits.names_max) : (to += 1) {
                bytes += run.readings[to].path.len + name_bytes_beside;
                if (bytes > names_bytes_max) break;
            }
            assert(to > from);
            try run.name_some(path, run.readings[from..to]);
            from = to;
        }
        assert(from == run.readings.len);
    }

    fn name_some(run: *Run, path: []const u8, files: []Reading) Error!void {
        assert(files.len > 0);
        assert(files.len <= limits.names_max);
        const list = try run.arena.alloc([2][]const u8, files.len);
        for (files, list) |*file, *named| named.* = .{ file.path, &file.text.hash };
        const answer = try Answer.read(
            enum {
                ok,
                build_unknown,
                build_sealed,
                too_many,
                malformed,
                path_refused,
                path_twice,
                named_other,
            },
            try run.options.sender.send(
                run.arena,
                .POST,
                path,
                try json(run.arena, .{ .files = list }),
            ),
        );
        switch (answer.status) {
            .ok => {},
            .path_refused => return error.AnswerUnknown, // `build` asked the same rule.
            .build_unknown, .build_sealed, .too_many => return error.AnswerUnknown,
            .malformed, .path_twice, .named_other => return error.AnswerUnknown,
        }
        for (files) |*file| file.state = .known;
        var places = std.mem.tokenizeScalar(u8, answer.rest, ' ');
        while (places.next()) |said| {
            const text_there = std.mem.endsWith(u8, said, "+");
            const text = if (text_there) said[0 .. said.len - 1] else said;
            const place = std.fmt.parseInt(u32, text, 10) catch return error.AnswerUnknown;
            if (place >= files.len) return error.AnswerUnknown;
            if (files[place].state == .unread) return error.AnswerUnknown;
            files[place].state = .unread;
            files[place].text_there = text_there;
        }
    }

    /// Send the files, `sending_max` at once. False: a piece came in wrong.
    fn files_send(run: *Run, id: *const [32]u8, files: []const *Reading) Error!bool {
        var next = std.atomic.Value(u32).init(0);
        var senders: [sending_max]FileSender = undefined;
        for (&senders) |*sender| sender.* = .{
            .run = run,
            .id = id,
            .files = files,
            .next = &next,
        };
        var threads: [sending_max - 1]std.Thread = undefined;
        var started: u32 = 0;
        for (&threads, senders[1..]) |*thread, *sender| {
            // With fewer threads the rest send the same files.
            thread.* = std.Thread.spawn(.{}, FileSender.work, .{sender}) catch break;
            started += 1;
        }
        assert(started <= threads.len);
        senders[0].work();
        for (threads[0..started]) |thread| thread.join();

        var wrong = false;
        for (&senders) |*sender| if (sender.failed) |failed| {
            run.file_refused.* = failed.file;
            switch (failed.cause) {
                error.PieceWrong => wrong = true,
                // What another build does not mend goes first.
                else => |cause| return cause,
            }
        };
        if (wrong) return false;
        for (files) |file| assert(file.state == .sent);
        return true;
    }
};

/// One of the threads that send files: it takes the next until there is
/// none, or one could not be sent.
const FileSender = struct {
    run: *const Run,
    id: *const [32]u8,
    files: []const *Reading,
    /// The next file nobody has taken, for all of the threads.
    next: *std.atomic.Value(u32),
    /// `file`: as `Reading` has it.
    failed: ?struct { file: []const u8, cause: SendError } = null,

    fn work(sender: *FileSender) void {
        var arena_state = std.heap.ArenaAllocator.init(sender.run.gpa);
        defer arena_state.deinit();

        // Ends: `next` only grows.
        while (true) {
            const index = sender.next.fetchAdd(1, .monotonic);
            if (index >= sender.files.len) return;
            const file = sender.files[index];
            assert(file.state == .unread);
            sender.file_send(arena_state.allocator(), file) catch |err| {
                sender.failed = .{ .file = file.file, .cause = err };
                // No thread takes another.
                sender.next.store(@intCast(sender.files.len), .monotonic);
                return;
            };
            file.state = .sent;
            _ = arena_state.reset(.retain_capacity);
        }
    }

    fn file_send(
        sender: *const FileSender,
        arena: std.mem.Allocator,
        file: *const Reading,
    ) SendError!void {
        const parts = facts.parts_cut(arena, file.facts, limits.facts_part_bytes_max) catch |err| {
            return switch (err) {
                error.TreeTooLong => error.FactsTooLarge,
                error.TextNotUtf8 => error.TextNotUtf8,
                error.OutOfMemory => error.OutOfMemory,
            };
        };
        assert(parts.len > 0);
        if (parts.len > limits.facts_file_parts_max) return error.FactsTooLarge;
        const said: FileSaid = .{
            .file = file,
            .facts_hash = hash_text(facts.facts_hash(file.facts)),
        };
        // Each after the one before it: only the last makes the file one
        // that builds read.
        for (parts, 0..) |*part, index| {
            const last = index + 1 == parts.len;
            switch (try sender.part_send(arena, &said, part, @intCast(index), last)) {
                .more => if (last) return error.AnswerUnknown,
                .ok => if (!last) return error.AnswerUnknown,
                .known => return,
            }
        }
    }

    /// What is said of a file with each part of its facts.
    const FileSaid = struct {
        file: *const Reading,
        facts_hash: [32]u8,
    };

    const Saved = enum { ok, more, known };

    fn part_send(
        sender: *const FileSender,
        arena: std.mem.Allocator,
        said: *const FileSaid,
        part: *const facts.Part,
        index: u32,
        last: bool,
    ) SendError!Saved {
        const facts_text = Text.of(facts_text: {
            const lists = facts.part_json_lists(arena, part, facts_list_bytes_max) catch |err| {
                return switch (err) {
                    error.FactTooLong => error.FactsTooLarge,
                    error.TextNotUtf8 => error.TextNotUtf8,
                    error.OutOfMemory => error.OutOfMemory,
                };
            };
            if (lists.len > limits.facts_lists_max) return error.FactsTooLarge;
            break :facts_text try std.mem.join(arena, "\n", lists);
        });
        assert(facts_text.bytes.len <= limits.facts_bytes_max);

        // A source is there when the first part is. The text of a reading that
        // is of no file says what its facts are known by, and always goes.
        const source_there = said.file.of == .file and (said.file.text_there or index > 0);
        const within = Within.of(&said.file.text, source_there, &facts_text);
        if (said.file.of != .file) assert(within.source);
        if (!source_there and !within.source) {
            if (!try sender.text_ensure(arena, &said.file.text)) return error.PiecesMissing;
        }
        for (0..file_tries_max) |_| {
            // Joined and hashed by `save_file`, which reads them.
            if (!within.facts) try sender.text_send(arena, &facts_text);
            const place: PartPlace = .{ .index = index, .last = last };
            if (try sender.part_save(arena, said, &facts_text, within, place)) |saved| {
                return saved;
            }
        }
        return error.PiecesMissing;
    }

    const PartPlace = struct { index: u32, last: bool };

    /// Which of a file's two texts go within the request that saves it. The
    /// source first: in pieces it takes a request more, to be hashed.
    const Within = struct {
        source: bool,
        facts: bool,

        fn of(source_text: *const Text, source_there: bool, facts_text: *const Text) Within {
            const encoder = std.base64.standard.Encoder;
            var room: usize = limits.save_text_bytes_max;
            const source_size = encoder.calcSize(source_text.bytes.len);
            const source = !source_there and source_size <= room;
            if (source) room -= source_size;
            return .{ .source = source, .facts = encoder.calcSize(facts_text.bytes.len) <= room };
        }
    };

    /// Send a text the application lacks, until it holds it whole. False:
    /// after every try a piece of it is missing.
    fn text_ensure(
        sender: *const FileSender,
        arena: std.mem.Allocator,
        text: *const Text,
    ) SendError!bool {
        for (0..file_tries_max) |_| {
            try sender.text_send(arena, text);
            if (try sender.text_check(arena, text)) return true;
        }
        return false;
    }

    /// Whether the application has the text whole: it joined the pieces and
    /// they hash to its name, now or for an earlier build. False when a
    /// piece is missing. A long text it hashes in steps, one a request.
    fn text_check(
        sender: *const FileSender,
        arena: std.mem.Allocator,
        text: *const Text,
    ) SendError!bool {
        const path = try std.fmt.allocPrint(arena, "/builds/{s}/texts", .{sender.id});
        const body = try json(arena, .{
            .text_hash = @as([]const u8, &text.hash),
            .bytes = text.bytes.len,
            .parts = text.parts(),
        });
        for (0..limits.hash_steps_of(text.parts())) |_| {
            const answer = try Answer.read(
                enum {
                    ok,
                    more,
                    known,
                    build_unknown,
                    build_sealed,
                    malformed,
                    too_large,
                    pieces_missing,
                    text_differs,
                },
                try sender.run.options.sender.send(arena, .POST, path, body),
            );
            switch (answer.status) {
                .ok, .known => return true,
                .more => {},
                .pieces_missing => return false,
                .text_differs => return error.PieceWrong,
                .build_unknown, .build_sealed => return error.AnswerUnknown,
                .malformed, .too_large => return error.AnswerUnknown,
            }
        }
        // It said there is more after the last step there can be.
        return error.AnswerUnknown;
    }

    /// Send a text in its pieces. One that is there already is `known`.
    fn text_send(
        sender: *const FileSender,
        arena: std.mem.Allocator,
        text: *const Text,
    ) SendError!void {
        const path = try std.fmt.allocPrint(arena, "/builds/{s}/pieces", .{sender.id});
        // The bytes hashed are the bytes sent.
        assert(std.mem.eql(u8, &limits.hash_of(text.bytes), &text.hash));
        var sent: usize = 0;
        for (0..text.parts()) |index| {
            const piece = text.part(@intCast(index));
            const answer = try Answer.read(
                enum {
                    ok,
                    known,
                    build_unknown,
                    build_sealed,
                    malformed,
                    too_large,
                    text_differs,
                    piece_differs,
                },
                try sender.run.options.sender.send(arena, .POST, path, try json(arena, .{
                    .text_hash = @as([]const u8, &text.hash),
                    .part = index,
                    .parts = text.parts(),
                    .bytes = text.bytes.len,
                    .text = try base64_of(arena, piece),
                })),
            );
            switch (answer.status) {
                .ok, .known => {},
                // Another piece is there, or this one changed on the way.
                .piece_differs, .text_differs => return error.PieceWrong,
                .build_unknown, .build_sealed => return error.AnswerUnknown,
                .malformed, .too_large => return error.AnswerUnknown,
            }
            sent += piece.len;
        }
        assert(sent == text.bytes.len);
    }

    /// Whether a part of the file's facts is saved. Null when pieces are
    /// missing.
    fn part_save(
        sender: *const FileSender,
        arena: std.mem.Allocator,
        said: *const FileSaid,
        facts_text: *const Text,
        within: Within,
        place: PartPlace,
    ) SendError!?Saved {
        const file = said.file;
        const path = try std.fmt.allocPrint(arena, "/builds/{s}/files", .{sender.id});
        const body = try json(arena, .{
            .path = file.path,
            .text_hash = @as([]const u8, &file.text.hash),
            .bytes = file.text.bytes.len,
            .parts = file.text.parts(),
            .language = if (file.language) |language| @intFromEnum(language) else 0,
            .facts_text_hash = @as([]const u8, &facts_text.hash),
            .facts_parts = facts_text.parts(),
            .facts_bytes = facts_text.bytes.len,
            .facts_hash = @as([]const u8, &said.facts_hash),
            .source = if (within.source) try text_within(arena, &file.text) else null,
            .facts = if (within.facts) try text_within(arena, facts_text) else null,
            .facts_part = place.index,
            .facts_last = place.last,
        });
        const answer = try Answer.read(
            enum {
                ok,
                more,
                known,
                build_unknown,
                build_sealed,
                made_by_other,
                pieces_missing,
                part_missing,
                text_differs,
                facts_differ,
                facts_damaged,
                too_large,
                malformed,
                path_refused,
            },
            try sender.run.options.sender.send(arena, .POST, path, body),
        );
        switch (answer.status) {
            // Another build at the same time may have been the first. What is
            // saved has the hash that was sent, which the application worked
            // out again from the facts it read.
            .known => return .known,
            .ok => return .ok,
            .more => return .more,
            .pieces_missing => return null,
            .part_missing => return error.AnswerUnknown, // It said it had it.
            .made_by_other => return error.MadeByOther,
            .too_large => return error.FactsTooLarge, // More lists than one action writes.
            // A text came in wrong: within this request, or a piece of the facts'.
            .text_differs => return error.PieceWrong,
            .facts_differ, .facts_damaged => return error.FactsDiffer,
            .build_unknown, .build_sealed => return error.AnswerUnknown,
            .malformed, .path_refused => return error.AnswerUnknown,
        }
    }
};

/// What one value of a write holds, in the application's database.
const facts_list_bytes_max = 65_535;

/// A text as it goes within the request that saves its file.
fn text_within(arena: std.mem.Allocator, text: *const Text) error{OutOfMemory}![]const u8 {
    assert(text.parts() == 1);
    // The bytes hashed are the bytes sent.
    assert(std.mem.eql(u8, &limits.hash_of(text.bytes), &text.hash));
    return base64_of(arena, text.bytes);
}

fn base64_of(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    const encoder = std.base64.standard.Encoder;
    return encoder.encode(try arena.alloc(u8, encoder.calcSize(bytes.len)), bytes);
}

fn hash_text(hash: u128) [32]u8 {
    return std.fmt.bytesToHex(std.mem.toBytes(std.mem.nativeToBig(u128, hash)), .lower);
}

fn json(arena: std.mem.Allocator, value: anytype) error{OutOfMemory}![]const u8 {
    return std.json.stringifyAlloc(arena, value, .{});
}

/// What an action says: `<p id="answer">` holds its status, and after it
/// what goes with it.
const Answer = struct {
    fn SaidType(comptime Status: type) type {
        return struct { status: Status, rest: []const u8 };
    }

    fn read(comptime Status: type, page: []const u8) error{AnswerUnknown}!SaidType(Status) {
        const said = try between(page, "<p id=\"answer\">");
        const word = said[0 .. std.mem.indexOfScalar(u8, said, ' ') orelse said.len];
        return .{
            .status = std.meta.stringToEnum(Status, word) orelse return error.AnswerUnknown,
            .rest = std.mem.trimLeft(u8, said[word.len..], " "),
        };
    }

    /// The text a page has beside its answer, as base64.
    fn text(page: []const u8) error{AnswerUnknown}![]const u8 {
        return between(page, "<p id=\"text\">");
    }

    fn between(page: []const u8, mark: []const u8) error{AnswerUnknown}![]const u8 {
        const start = (std.mem.indexOf(u8, page, mark) orelse return error.AnswerUnknown) +
            mark.len;
        const end = std.mem.indexOfScalarPos(u8, page, start, '<') orelse
            return error.AnswerUnknown;
        return page[start..end];
    }
};

/// The application at an address of this machine.
pub const Http = struct {
    client: std.http.Client,
    port: u16,

    /// How long one request is waited for. The application's server gives an
    /// action's program five seconds, and a request may wait behind those of
    /// the other threads.
    const wait_seconds = 5 * sending_max + 10;

    pub fn init(gpa: std.mem.Allocator, port: u16) Http {
        assert(port > 0);
        return .{ .client = .{ .allocator = gpa }, .port = port };
    }

    pub fn deinit(http: *Http) void {
        http.client.deinit();
    }

    pub fn sender(http: *Http) Sender {
        return .{ .context = http, .send_fn = send };
    }

    fn send(
        context: *anyopaque,
        arena: std.mem.Allocator,
        method: Method,
        path: []const u8,
        body: []const u8,
    ) error{ SendFailed, OutOfMemory }![]const u8 {
        const http: *Http = @ptrCast(@alignCast(context));
        return http.request(arena, method, path, body) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.SendFailed,
        };
    }

    /// A whole request, as it is written.
    fn request_text(
        arena: std.mem.Allocator,
        method: Method,
        path: []const u8,
        body: []const u8,
    ) error{OutOfMemory}![]const u8 {
        // Ours: an id in hex, and the names of actions.
        for (path) |byte| assert(byte > ' ' and byte < 0x7f);
        assert(path[0] == '/');
        if (method == .GET) assert(body.len == 0);
        return switch (method) {
            .GET => std.fmt.allocPrint(
                arena,
                "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
                .{path},
            ),
            .POST => std.fmt.allocPrint(
                arena,
                "POST {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ path, body.len, body },
            ),
        };
    }

    fn request(
        http: *Http,
        arena: std.mem.Allocator,
        method: Method,
        path: []const u8,
        body: []const u8,
    ) ![]const u8 {
        const connection = try http.client.connectTcp("127.0.0.1", http.port, .plain);
        const wait: std.posix.timeval = .{ .sec = wait_seconds, .usec = 0 };
        for ([_]u32{ std.posix.SO.RCVTIMEO, std.posix.SO.SNDTIMEO }) |option| {
            try std.posix.setsockopt(
                connection.stream.handle,
                std.posix.SOL.SOCKET,
                option,
                std.mem.asBytes(&wait),
            );
        }
        var headers: [16 * 1024]u8 = undefined;
        var sent = try http.client.open(switch (method) {
            .GET => .GET,
            .POST => .POST,
        }, .{
            .scheme = "http",
            .host = .{ .raw = "127.0.0.1" },
            .port = http.port,
            .path = .{ .raw = path },
        }, .{
            .server_header_buffer = &headers,
            .connection = connection,
            .redirect_behavior = .not_allowed,
        });
        defer sent.deinit();

        // The head and the body in one write, which the library's own `send`
        // does not do. Of several, the kernel holds each back until the
        // one before is acknowledged, and the other side acknowledges on a timer
        // when it has nothing to say: that wait was nearly all of a build.
        // With one there is nothing to hold, whatever the connection's
        // options are.
        try connection.stream.writeAll(try request_text(arena, method, path, body));
        try sent.wait();
        if (sent.response.status != .ok) return error.StatusUnknown;
        return sent.reader().readAllAlloc(arena, answer_bytes_max);
    }
};
