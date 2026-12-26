//! `tiger-web failures <db> [<reference>] [--calls] [--call=<n>] [--raw]`:
//! reads the failure record (`framework/failure_record.zig`) and prints
//! it.
//!
//! With no reference: every failure, newest first, one line each; with
//! `--calls`, the call records too (`--failures-calls`), each marked
//! `call <n>`. With a reference (all 32 digits, or a prefix of at least
//! 8 that only one reference begins with): every record of it, oldest
//! first, each in full, every field of its header by name, its failure
//! text and, when its frames were kept, the CALL decoded and the
//! answer's size. A request of two round trips has a record per CALL;
//! `--call=<n>` shows only its CALL `n`'s. `--raw` writes one record's
//! CALL bytes and then its answer's to stdout, for a later replay tool,
//! and the description to stderr: the reference's one record, or the
//! one `--call` names (`raw_pick`).
//!
//! Only reads. A slot the server is writing is skipped by its checksum,
//! so the command runs beside a running server, and on a file that was
//! moved aside. It needs no project: an operation is printed as its wire
//! value, with its name when the record's registry is the one this
//! binary was built with (`Names`).

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const failure_record = @import("framework/failure_record.zig");
const protocol = @import("framework/protocol.zig");
const http = @import("framework/http.zig");

const SlotHeader = failure_record.SlotHeader;
const Target = failure_record.Target;

/// The shortest prefix a reference is looked up by: 8 hex digits, one
/// chance in 4 billion that two references share it.
pub const prefix_min = 8;

/// The operations' names, for a record of this binary's registry.
pub const Names = struct {
    registry_checksum: u32,
    name_of: *const fn (operation: u16) ?[]const u8,

    fn of(names: Names, header: *const SlotHeader) ?[]const u8 {
        if (header.registry_checksum != names.registry_checksum) return null;
        return names.name_of(header.operation);
    }
};

const Found = failure_record.Found;

fn newer(_: void, a: Found, b: Found) bool {
    return a.sequence > b.sequence;
}

/// The slots whose header checks, newest first, in `found`.
fn records_find(source: Target, slot_count: u32, found: []Found) []Found {
    assert(found.len >= slot_count);
    var header: SlotHeader = undefined;
    var count: u32 = 0;
    for (0..slot_count) |index| {
        const read = failure_record.slot_header_read(source, slot_count, @intCast(index), &header);
        if (read != .valid) continue;
        found[count] = .{ .index = @intCast(index), .sequence = header.sequence };
        count += 1;
    }
    std.mem.sort(Found, found[0..count], {}, newer);
    return found[0..count];
}

/// Every failure, newest first, one line each: when, its reference, its
/// kind and cause, the operation, what its user was told, and how long
/// its CALL took (`call_duration_write`). With
/// `calls`, the call records too, marked `call <n>` and the stage its
/// CALL waited in where a failure has its kind and cause. Returns how
/// many lines.
pub fn list(
    allocator: std.mem.Allocator,
    source: Target,
    slot_count: u32,
    names: Names,
    calls: bool,
    out: anytype,
) !u32 {
    assert(slot_count > 0);
    assert(slot_count <= failure_record.slots_max);
    const found_buffer = try allocator.alloc(Found, slot_count);
    defer allocator.free(found_buffer);

    const found = records_find(source, slot_count, found_buffer);
    var header: SlotHeader = undefined;
    var listed: u32 = 0;
    for (found) |record| {
        const read = failure_record.slot_header_read(source, slot_count, record.index, &header);
        // Written over since it was found: the server is running.
        if (read != .valid or header.sequence != record.sequence) continue;
        if (header.answered() and !calls) continue;
        try time_write(out, header.time_ms);
        if (header.answered()) {
            try out.print("  {x:0>32}  call {d}  {s}  ", .{
                header.reference,
                header.call_number,
                stage_name(header.stage),
            });
        } else {
            try out.print("  {x:0>32}  {s}  {s}  ", .{
                header.reference,
                enum_name(failure_record.Kind, header.kind),
                enum_name(failure_record.Cause, header.cause),
            });
        }
        try operation_write(out, names, &header);
        try out.print("  {s}  {s}  ", .{
            enum_name(failure_record.SlotKind, header.slot_kind),
            enum_name(failure_record.Outcome, header.outcome),
        });
        try call_duration_write(out, &header);
        try out.writeAll("\n");
        listed += 1;
    }
    return listed;
}

/// Every record of `reference`, oldest first, each in full with its
/// frames when they check; with `call_number`, only that CALL's.
/// Returns how many were shown.
pub fn show_reference(
    allocator: std.mem.Allocator,
    out: anytype,
    source: Target,
    slot_count: u32,
    reference: u128,
    call_number: ?u8,
    names: Names,
) !u32 {
    assert(reference != 0);
    const found_buffer = try allocator.alloc(Found, slot_count);
    defer allocator.free(found_buffer);

    const frames = try allocator.create([failure_record.frames_size]u8);
    defer allocator.destroy(frames);

    var header: SlotHeader = undefined;
    var shown: u32 = 0;
    for (failure_record.find_all(source, slot_count, reference, found_buffer)) |record| {
        const read = failure_record.slot_header_read(source, slot_count, record.index, &header);
        // Written over since it was found: the server is running.
        if (read != .valid or header.sequence != record.sequence) continue;
        if (call_number) |number| if (header.call_number != number) continue;
        if (shown > 0) try out.writeAll("\n");
        const bytes = frames_checked(source, slot_count, record.index, &header, frames);
        try show(allocator, out, &header, names, bytes);
        shown += 1;
    }
    return shown;
}

/// A record's frames when they check, read into `frames`.
pub fn frames_checked(
    source: Target,
    slot_count: u32,
    index: u32,
    header: *const SlotHeader,
    frames: *[failure_record.frames_size]u8,
) ?[]const u8 {
    const len = header.call_len + header.answer_len;
    if (len == 0) return null;
    if (!failure_record.slot_frames_read(source, slot_count, index, header, frames)) return null;
    return frames[0..len];
}

pub const PickError = error{ NotFound, CallNeeded };

/// The one record `--raw` writes: the reference's record, or, when it
/// has more than one (a CALL each), the one of CALL `call_number`. Its
/// slot, with its header read into `header`. `CallNeeded` when the
/// reference has several and no CALL was named.
pub fn raw_pick(
    allocator: std.mem.Allocator,
    source: Target,
    slot_count: u32,
    reference: u128,
    call_number: ?u8,
    header: *SlotHeader,
) !u32 {
    assert(reference != 0);
    const found_buffer = try allocator.alloc(Found, slot_count);
    defer allocator.free(found_buffer);

    const found = failure_record.find_all(source, slot_count, reference, found_buffer);
    var picked: ?u32 = null;
    for (found) |record| {
        const read = failure_record.slot_header_read(source, slot_count, record.index, header);
        if (read != .valid or header.sequence != record.sequence) continue;
        if (call_number) |number| {
            if (header.call_number != number) continue;
        } else if (found.len > 1) {
            return error.CallNeeded;
        }
        // A reference has one record per CALL: a call record, or the
        // failure of the operation that held it.
        assert(picked == null);
        picked = record.index;
    }
    const index = picked orelse return error.NotFound;
    const read = failure_record.slot_header_read(source, slot_count, index, header);
    if (read != .valid or header.reference != reference) return error.NotFound;
    return index;
}

pub const ExportError = error{ NotFound, FramesDamaged };

/// Copy the records of `reference`, or of its CALL `call_number`,
/// oldest first, into a new file at `path` with as many slots
/// (`failure_record.record_copy`): the failure record's own format, so
/// `failures` and `replay` read it as they read `<db>.failures`, and
/// it outlives the ring. A record whose frames do not check is not
/// copied: the export is refused whole. Returns how many were copied.
pub fn export_records(
    allocator: std.mem.Allocator,
    source: Target,
    slot_count: u32,
    reference: u128,
    call_number: ?u8,
    path: [:0]const u8,
) !u32 {
    assert(reference != 0);
    const found_buffer = try allocator.alloc(Found, slot_count);
    defer allocator.free(found_buffer);

    var headers = std.ArrayList(SlotHeader).init(allocator);
    defer headers.deinit();

    var indexes = std.ArrayList(u32).init(allocator);
    defer indexes.deinit();

    var header: SlotHeader = undefined;
    for (failure_record.find_all(source, slot_count, reference, found_buffer)) |record| {
        const read = failure_record.slot_header_read(source, slot_count, record.index, &header);
        // Written over since it was found: the server is running.
        if (read != .valid or header.sequence != record.sequence) continue;
        if (call_number) |number| if (header.call_number != number) continue;
        try headers.append(header);
        try indexes.append(record.index);
    }
    if (headers.items.len == 0) return error.NotFound;
    const count: u32 = @intCast(headers.items.len);
    assert(count <= slot_count);

    const frames = try allocator.alloc([failure_record.frames_size]u8, count);
    defer allocator.free(frames);

    for (headers.items, indexes.items, frames) |*kept, index, *bytes| {
        if (kept.call_len + kept.answer_len == 0) continue;
        _ = frames_checked(source, slot_count, index, kept, bytes) orelse
            return error.FramesDamaged;
    }
    const fd = try failure_record.file_create_new(path, count);
    defer std.posix.close(fd);
    errdefer std.fs.cwd().deleteFileZ(path) catch {};

    for (headers.items, frames, 0..) |*kept, *bytes, index| {
        const len = kept.call_len + kept.answer_len;
        try failure_record.record_copy(
            .{ .file = fd },
            count,
            @intCast(index),
            kept,
            bytes[0..len],
        );
    }
    return count;
}

pub const LookupError = error{ PrefixInvalid, NotFound, Ambiguous };

/// The slot of the newest record whose reference begins with `prefix`
/// (hex, `prefix_min` to 32 digits), read into `header`. `Ambiguous`
/// when two records of different references begin with it.
pub fn lookup(
    source: Target,
    slot_count: u32,
    prefix: []const u8,
    header: *SlotHeader,
) LookupError!u32 {
    if (prefix.len < prefix_min or prefix.len > 32) return error.PrefixInvalid;
    for (prefix) |digit| {
        if (!std.ascii.isHex(digit)) return error.PrefixInvalid;
    }
    var found: ?u32 = null;
    var found_reference: u128 = 0;
    var found_sequence: u64 = 0;
    for (0..slot_count) |index| {
        const read = failure_record.slot_header_read(source, slot_count, @intCast(index), header);
        if (read != .valid) continue;
        if (!reference_begins(header.reference, prefix)) continue;
        if (found != null and header.reference != found_reference) return error.Ambiguous;
        if (found == null or header.sequence > found_sequence) {
            found = @intCast(index);
            found_reference = header.reference;
            found_sequence = header.sequence;
        }
    }
    const index = found orelse return error.NotFound;
    const read = failure_record.slot_header_read(source, slot_count, index, header);
    // Written over between the two reads, by a running server.
    if (read != .valid or header.reference != found_reference) return error.NotFound;
    return index;
}

fn reference_begins(reference: u128, prefix: []const u8) bool {
    assert(prefix.len <= 32);
    var digits: [32]u8 = undefined;
    _ = std.fmt.bufPrint(&digits, "{x:0>32}", .{reference}) catch unreachable;
    return std.ascii.eqlIgnoreCase(digits[0..prefix.len], prefix);
}

/// One record in full: its header's fields by name, then, when it kept
/// them, its frames (`frames` holds them, read and checked).
/// The fingerprint of the handlers that answered a CALL
/// (`SlotHeader.handlers_fingerprint`), short: its first 12 hex digits,
/// 48 bits, enough to tell a few edits apart by eye; replay compares all
/// 128. `unknown` for 0.
/// How long a record's CALL took (`failure_record.Duration`), or that
/// none was sent.
pub fn call_duration_write(out: anytype, header: *const SlotHeader) !void {
    const duration = header.duration() orelse return out.writeAll("no call");
    try duration.write(out);
}

pub fn fingerprint_write(out: anytype, fingerprint: u128) !void {
    if (fingerprint == 0) return out.writeAll("unknown");
    try out.print("{x:0>12}", .{@as(u48, @intCast(fingerprint >> 80))});
}

pub fn show(
    allocator: std.mem.Allocator,
    out: anytype,
    header: *const SlotHeader,
    names: Names,
    frames: ?[]const u8,
) !void {
    try out.print("reference         {x:0>32}\n", .{header.reference});
    try out.print("sequence          {d}\n", .{header.sequence});
    try out.writeAll("time              ");
    try time_write(out, header.time_ms);
    try out.print("\nslot kind         {s}\n", .{
        enum_name(failure_record.SlotKind, header.slot_kind),
    });
    try out.writeAll("action            ");
    try operation_write(out, names, header);
    try out.print("\nstage             {s}\n", .{stage_name(header.stage)});
    try out.print("call number       {d}\n", .{header.call_number});
    try out.writeAll("call took         ");
    try call_duration_write(out, header);
    try out.writeAll("\n");
    try out.writeAll("handlers          ");
    try fingerprint_write(out, header.handlers_fingerprint);
    try out.writeAll("\n");
    if (header.answered() and header.cause == 0) {
        try out.writeAll("kind              none: a call answered, not a failure\n");
        try out.writeAll("cause             none\n");
    } else {
        try out.print("kind              {s}\n", .{enum_name(failure_record.Kind, header.kind)});
        try out.print("cause             {s}\n", .{enum_name(failure_record.Cause, header.cause)});
        try class_write(out, header);
    }
    try out.print("outcome           {s}\n", .{enum_name(failure_record.Outcome, header.outcome)});
    try out.print("applied op        {d}\n", .{header.applied_op});
    try out.print("applied checksum  {x:0>32}\n", .{header.applied_checksum});
    try out.print("dispatch op       {d}\n", .{header.dispatch_op});
    try out.print("dispatch index    {d}\n", .{header.dispatch_index});
    try out.print("attempt           {d}\n", .{header.attempt});
    try out.print("registry          {x:0>8} ({s})\n", .{
        header.registry_checksum,
        if (header.registry_checksum == names.registry_checksum) "this server's" else "another",
    });
    try out.print("protocol version  {d}\n", .{header.protocol_version});
    try out.print("call              {d} bytes\n", .{header.call_len});
    try out.print("answer            {d} bytes\n", .{header.answer_len});
    try out.print("checksum          {x:0>32}\n", .{header.checksum});
    try out.print("checksum frames   {x:0>32}\n", .{header.checksum_frames});
    try out.print("failure text      {}\n", .{std.zig.fmtEscapes(header.text())});
    if (header.call_len + header.answer_len == 0) {
        try out.writeAll("frames            not kept (--failures-inputs)\n");
        return;
    }
    const bytes = frames orelse {
        try out.writeAll("frames            do not check: written over, or damaged\n");
        return;
    };
    assert(bytes.len == header.call_len + header.answer_len);
    try call_write(out, bytes[0..header.call_len], names, header.registry_checksum);
    try answer_write(
        allocator,
        out,
        bytes[0..header.call_len],
        bytes[header.call_len..],
        header.protocol_version,
    );
}

/// A failure the sidecar answered: its class (`protocol.FailureClass`),
/// which its cause says (`Cause.failure_class`). A record of a protocol before
/// 26, which had no class, says so: its `sidecar_failed` or
/// `worker_failed` was any failure the sidecar answered. Nothing for
/// any other cause.
fn class_write(out: anytype, header: *const SlotHeader) !void {
    const cause = std.meta.intToEnum(failure_record.Cause, header.cause) catch return;
    const class = cause.failure_class() orelse return;
    if (header.protocol_version < protocol_failure_class) {
        return out.print("class             none: protocol {d} had no failure classes\n", .{
            header.protocol_version,
        });
    }
    try out.print("class             {s}\n", .{@tagName(class)});
}

/// The protocol whose failures carry their class (`protocol.FailureClass`):
/// a RESULT with the failure flag is `[class][text]` from it on, and was
/// `[text]` before it.
pub const protocol_failure_class: u16 = 26;

comptime {
    assert(protocol.protocol_version >= protocol_failure_class);
}

/// The answer, decoded field by field (`answer_decode`), as the
/// protocol it was written in (`protocol_version`, the record's).
fn answer_write(
    allocator: std.mem.Allocator,
    out: anytype,
    call: []const u8,
    answer: []const u8,
    protocol_version: u16,
) !void {
    try out.print("answer frame      {d} bytes\n", .{answer.len});
    var arena_instance = std.heap.ArenaAllocator.init(allocator);
    defer arena_instance.deinit();

    const decoded = try answer_decode(
        arena_instance.allocator(),
        call_function(call),
        answer,
        protocol_version,
    );
    for (decoded.fields) |field| try out.print("answer {s: <11}{s}\n", .{
        field.label,
        field.value,
    });
}

// =====================================================================
// Answers, decoded: what `show` prints, and what replay compares.
// =====================================================================

/// One part of an answer, decoded: its name and its value as text.
pub const Field = struct {
    label: []const u8,
    value: []const u8,
};

/// An answer decoded: its fields in the order the frame holds them
/// (each label once: `write 2`, not `write`), and its page, when it has
/// one, for a comparison line by line.
pub const Decoded = struct {
    fields: []const Field,
    page: ?[]const u8,

    fn field(decoded: *const Decoded, label: []const u8) ?[]const u8 {
        for (decoded.fields) |candidate| {
            if (std.mem.eql(u8, candidate.label, label)) return candidate.value;
        }
        return null;
    }
};

/// The function a CALL frame names, or "" when the bytes are not a CALL.
pub fn call_function(call: []const u8) []const u8 {
    if (call.len < 11 or call[0] != @intFromEnum(protocol.CallTag.call)) return "";
    const name_len = std.mem.readInt(u16, call[9..11], .big);
    if (11 + name_len > call.len) return "";
    return call[11..][0..name_len];
}

/// An answer to a CALL of `function`, decoded: its flag, and by the
/// flag, the failure's text, the handle's answer (status, session,
/// writes, dispatches, the render's items) or the route's (operation, id, body,
/// queries, the names they are read under). Anything cut short is said
/// as a field, not trusted. Read as the protocol `protocol_version` (a
/// record's own: `failures` shows records of earlier protocols): a
/// failure's first byte is its class from protocol 26 on
/// (`protocol_failure_class`), and part of its text before. Allocates
/// from `arena`.
pub fn answer_decode(
    arena: std.mem.Allocator,
    function: []const u8,
    answer: []const u8,
    protocol_version: u16,
) !Decoded {
    var fields = std.ArrayList(Field).init(arena);
    if (answer.len < protocol.result_prefix_size or
        answer[0] != @intFromEnum(protocol.CallTag.result))
    {
        try fields.append(.{ .label = "frame", .value = try std.fmt.allocPrint(
            arena,
            "not a RESULT ({d} bytes)",
            .{answer.len},
        ) });
        return .{ .fields = fields.items, .page = null };
    }
    const flag = answer[protocol.result_prefix_size - 1];
    var reader = Reader{ .bytes = answer[protocol.result_prefix_size..], .pos = 0 };
    try fields.append(.{ .label = "flag", .value = enum_name(protocol.ResultFlag, flag) });
    var page: ?[]const u8 = null;
    const route = std.mem.eql(u8, function, "route_prefetch");
    const submitted = std.mem.eql(u8, function, "submitted_prefetch");
    assert(!(route and submitted));
    const decoded = switch (std.meta.intToEnum(protocol.ResultFlag, flag) catch {
        try fields.append(.{ .label = "data", .value = try bytes_text(arena, reader.bytes) });
        return .{ .fields = fields.items, .page = null };
    }) {
        .failure => failure_decode(arena, &fields, &reader, protocol_version),
        .route_declined => {},
        .rerouted => route_answer_decode(arena, &fields, &reader),
        .success => if (route)
            route_answer_decode(arena, &fields, &reader)
        else if (submitted)
            declarations_decode(arena, &fields, &reader)
        else
            handle_answer_decode(arena, &fields, &reader, &page),
    };
    decoded catch |err| switch (err) {
        error.CutShort => {
            try fields.append(.{
                .label = "cut short",
                .value = try std.fmt.allocPrint(arena, "at byte {d} of its data", .{reader.pos}),
            });
            return .{ .fields = fields.items, .page = null };
        },
        else => |e| return e,
    };
    const failure = flag == @intFromEnum(protocol.ResultFlag.failure);
    if (reader.pos < reader.bytes.len and !failure) {
        try fields.append(.{ .label = "trailing", .value = try std.fmt.allocPrint(
            arena,
            "{d} bytes after the answer",
            .{reader.bytes.len - reader.pos},
        ) });
    }
    return .{ .fields = fields.items, .page = page };
}

/// A failure's data: `[class][text]` from protocol 26, `[text]` before
/// (`answer_decode`).
fn failure_decode(
    arena: std.mem.Allocator,
    fields: *std.ArrayList(Field),
    reader: *Reader,
    protocol_version: u16,
) !void {
    if (protocol_version >= protocol_failure_class) {
        const class_byte = (try reader.take(1))[0];
        try fields.append(.{ .label = "class", .value = enum_name(
            protocol.FailureClass,
            class_byte,
        ) });
    }
    try fields.append(.{ .label = "text", .value = try quoted(arena, reader.bytes[reader.pos..]) });
}

/// `[status_len][status][session][user, when it names one][keep]
/// [write_count][rows][writes][dispatch_count][dispatches][items]`
/// (`answer.ts`, `handleAnswerEncode`).
fn handle_answer_decode(
    arena: std.mem.Allocator,
    fields: *std.ArrayList(Field),
    reader: *Reader,
    page: *?[]const u8,
) !void {
    const status = try reader.take(try reader.int(u16, .big));
    try fields.append(.{ .label = "status", .value = try quoted(arena, status) });
    const session_byte = (try reader.take(1))[0];
    const session = std.meta.intToEnum(protocol.SessionByte, session_byte) catch {
        try fields.append(.{ .label = "session", .value = "(unknown)" });
        return error.CutShort;
    };
    try fields.append(.{ .label = "session", .value = if (session.names_user())
        try std.fmt.allocPrint(arena, "{s} {x:0>32}", .{
            @tagName(session),
            try reader.int(u128, .little),
        })
    else
        @tagName(session) });
    // The keep byte (protocol 17): shown only when a refusal keeps its
    // writes, the one case it changes what was applied.
    const keep = (try reader.take(1))[0];
    if (keep > 1) {
        try fields.append(.{ .label = "keep", .value = "(unknown)" });
        return error.CutShort;
    }
    if (keep == 1) try fields.append(.{ .label = "keep", .value = "true" });
    const write_count = (try reader.take(1))[0];
    try fields.append(.{
        .label = "writes",
        .value = try std.fmt.allocPrint(arena, "{d}", .{write_count}),
    });
    // The rows each write expects (protocol 18), before the writes.
    const rows = try reader.take(@as(usize, write_count) * protocol.rows_expectation_size);
    for (0..write_count) |index| {
        const expectation = rows[index * protocol.rows_expectation_size ..];
        const count = std.mem.readInt(u32, expectation[1..5], .big);
        const kind = std.meta.intToEnum(protocol.RowsKind, expectation[0]) catch
            return error.CutShort;
        const statement = try statement_decode(arena, reader);
        try fields.append(.{
            .label = try std.fmt.allocPrint(arena, "write {d}", .{index + 1}),
            .value = switch (kind) {
                .unstated => statement,
                .exactly => try std.fmt.allocPrint(arena, "{s}  .expectRows({d})", .{
                    statement,
                    count,
                }),
                .any => try std.fmt.allocPrint(arena, "{s}  .expectRows(\"any\")", .{statement}),
            },
        });
    }
    const dispatch_count = (try reader.take(1))[0];
    try fields.append(.{
        .label = "dispatches",
        .value = try std.fmt.allocPrint(arena, "{d}", .{dispatch_count}),
    });
    for (0..dispatch_count) |index| {
        const name = try reader.take((try reader.take(1))[0]);
        const args = try reader.take(try reader.int(u16, .big));
        if (args.len < 16) return error.CutShort;
        try fields.append(.{
            .label = try std.fmt.allocPrint(arena, "dispatch {d}", .{index + 1}),
            .value = try std.fmt.allocPrint(arena, "{s} {x:0>32} {s}", .{
                name,
                std.mem.readInt(u128, args[0..16], .little),
                try bytes_text(arena, args[16..]),
            }),
        });
    }
    try items_decode(arena, fields, reader, page);
}

/// The render's list (protocol 19): `[item_count]` then per item
/// `[kind][len: u32 BE][bytes]`. Each item a field: an html item by its
/// size, a js or signals item as its JSON, which is one line, a
/// placement by its selector and the size of its markup, a removal by
/// its selector. The page,
/// for a comparison line by line, is the html items joined, as the
/// server sends them.
fn items_decode(
    arena: std.mem.Allocator,
    fields: *std.ArrayList(Field),
    reader: *Reader,
    page: *?[]const u8,
) !void {
    const item_count = (try reader.take(1))[0];
    try fields.append(.{
        .label = "items",
        .value = try std.fmt.allocPrint(arena, "{d}", .{item_count}),
    });
    var joined = std.ArrayList(u8).init(arena);
    for (0..item_count) |index| {
        const kind_byte = (try reader.take(1))[0];
        const bytes = try reader.take(try reader.int(u32, .big));
        const label = try std.fmt.allocPrint(arena, "item {d}", .{index + 1});
        const kind = std.meta.intToEnum(protocol.ItemKind, kind_byte) catch {
            try fields.append(.{ .label = label, .value = try std.fmt.allocPrint(
                arena,
                "(kind {d}) {d} bytes",
                .{ kind_byte, bytes.len },
            ) });
            continue;
        };
        // A placement's selector ends at its line feed; a list the
        // server refused may lack one, and is shown as it is.
        const selector_end = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
        try fields.append(.{ .label = label, .value = switch (kind) {
            .html => try std.fmt.allocPrint(arena, "html {d} bytes", .{bytes.len}),
            .js, .signals, .remove => try std.fmt.allocPrint(arena, "{s} {s}", .{
                @tagName(kind),
                try bytes_text(arena, bytes),
            }),
            .append, .prepend, .before, .after => try std.fmt.allocPrint(
                arena,
                "{s} {s}, {d} bytes of html",
                .{
                    @tagName(kind),
                    try bytes_text(arena, bytes[0..selector_end]),
                    bytes.len - @min(bytes.len, selector_end + 1),
                },
            ),
        } });
        if (kind == .html) try joined.appendSlice(bytes);
    }
    page.* = joined.items;
}

/// `[operation][id][body_len][body][query_count][queries][key_count]
/// [keys]` (`answer.ts`, `routeAnswerEncode`).
fn route_answer_decode(
    arena: std.mem.Allocator,
    fields: *std.ArrayList(Field),
    reader: *Reader,
) !void {
    const operation = try reader.int(protocol.OperationValue, .big);
    try fields.append(.{
        .label = "operation",
        .value = try std.fmt.allocPrint(arena, "{d}", .{operation}),
    });
    try fields.append(.{ .label = "id", .value = try std.fmt.allocPrint(arena, "{x:0>32}", .{
        try reader.int(u128, .little),
    }) });
    const body = try reader.take(try reader.int(u16, .big));
    try fields.append(.{ .label = "data", .value = try bytes_text(arena, body) });
    try declarations_decode(arena, fields, reader);
}

/// A prefetch's declarations: the end of a route's answer, and the
/// whole of a submitted_prefetch's (`declarationsEncode`, `answer.ts`).
fn declarations_decode(
    arena: std.mem.Allocator,
    fields: *std.ArrayList(Field),
    reader: *Reader,
) !void {
    const query_count = (try reader.take(1))[0];
    try fields.append(.{
        .label = "queries",
        .value = try std.fmt.allocPrint(arena, "{d}", .{query_count}),
    });
    for (0..query_count) |index| {
        const mode = (try reader.take(1))[0];
        try fields.append(.{
            .label = try std.fmt.allocPrint(arena, "query {d}", .{index + 1}),
            .value = try std.fmt.allocPrint(arena, "{s} {s}", .{
                mode_name(mode),
                try statement_decode(arena, reader),
            }),
        });
    }
    const key_count = (try reader.take(1))[0];
    for (0..key_count) |index| {
        const key = try reader.take((try reader.take(1))[0]);
        const mode = (try reader.take(1))[0];
        try fields.append(.{
            .label = try std.fmt.allocPrint(arena, "key {d}", .{index + 1}),
            .value = try std.fmt.allocPrint(arena, "{s} {s}", .{
                try bytes_text(arena, key),
                mode_name(mode),
            }),
        });
    }
}

fn mode_name(mode: u8) []const u8 {
    const value = std.meta.intToEnum(protocol.QueryMode, mode) catch return "(mode?)";
    return switch (value) {
        .query => "query",
        .query_all => "queryAll",
    };
}

/// `[sql_len][sql][param_count][params]`: the SQL quoted, then its
/// parameters as SQL would write them.
fn statement_decode(arena: std.mem.Allocator, reader: *Reader) ![]const u8 {
    const sql = try reader.take(try reader.int(u16, .big));
    const param_count = (try reader.take(1))[0];
    var text = std.ArrayList(u8).init(arena);
    try text.writer().print("{s} (", .{try quoted(arena, sql)});
    for (0..param_count) |index| {
        const value = protocol.read_value(reader.bytes, reader.pos) orelse return error.CutShort;
        reader.pos = value.pos;
        if (index > 0) try text.appendSlice(", ");
        switch (value.value) {
            .integer => |integer| try text.writer().print("{d}", .{integer}),
            .float => |float| try text.writer().print("{d}", .{float}),
            .text => |bytes| try text.writer().print("{s}", .{try quoted(arena, bytes)}),
            .blob => |bytes| try text.writer().print("x'{x}'", .{bytes}),
            .null => try text.appendSlice("NULL"),
        }
    }
    try text.append(')');
    return text.items;
}

/// Text as text, anything else by its size.
fn bytes_text(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    if (bytes.len == 0) return "empty";
    if (text_is(bytes)) return bytes;
    return std.fmt.allocPrint(arena, "{d} bytes, not text", .{bytes.len});
}

/// In double quotes, with what is not printable escaped.
fn quoted(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "\"{}\"", .{std.zig.fmtEscapes(bytes)});
}

/// How `now` differs from `recorded`, field by field: each field whose
/// value is not the same, with both values, and, when the pages differ,
/// the first line of each that does. Returns how many parts differ: 0
/// when every decoded part is the same.
pub fn answers_compare(out: anytype, recorded: *const Decoded, now: *const Decoded) !u32 {
    var differ: u32 = 0;
    for (recorded.fields) |field| {
        const value = now.field(field.label) orelse "(none)";
        if (std.mem.eql(u8, value, field.value)) continue;
        try difference_write(out, field.label, field.value, value);
        differ += 1;
    }
    for (now.fields) |field| {
        if (recorded.field(field.label) != null) continue;
        try difference_write(out, field.label, "(none)", field.value);
        differ += 1;
    }
    const recorded_page = recorded.page orelse return differ;
    const now_page = now.page orelse return differ;
    if (std.mem.eql(u8, recorded_page, now_page)) return differ;
    try page_difference_write(out, recorded_page, now_page);
    return differ + 1;
}

fn difference_write(out: anytype, label: []const u8, recorded: []const u8, now: []const u8) !void {
    try out.print("  {s}\n    recorded      {s}\n    now           {s}\n", .{
        label,
        recorded,
        now,
    });
}

/// The most of a page's line shown: a page is often one long line.
const page_line_shown_max = 160;

fn page_difference_write(out: anytype, recorded: []const u8, now: []const u8) !void {
    assert(!std.mem.eql(u8, recorded, now));
    const at = std.mem.indexOfDiff(u8, recorded, now).?;
    const line_number = std.mem.count(u8, recorded[0..@min(at, recorded.len)], "\n") + 1;
    const before = recorded[0..@min(at, recorded.len)];
    const line_start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |newline|
        newline + 1
    else
        0;
    try out.print("  page differs from line {d}, column {d}\n", .{
        line_number,
        at - line_start + 1,
    });
    try page_line_write(out, "recorded", recorded, line_start, at);
    try page_line_write(out, "now", now, line_start, at);
}

/// The line of `page` that starts at `line_start`, from a little before
/// `at`, cut at `page_line_shown_max` bytes.
fn page_line_write(
    out: anytype,
    label: []const u8,
    page: []const u8,
    line_start: usize,
    at: usize,
) !void {
    assert(line_start <= at);
    if (line_start >= page.len) {
        return out.print("    {s: <14}(the page ends before it)\n", .{label});
    }
    const line_end = std.mem.indexOfScalarPos(u8, page, line_start, '\n') orelse page.len;
    const start = @max(line_start, at -| 40);
    const end = @min(line_end, start + page_line_shown_max);
    try out.print("    {s: <14}{s}{}{s}\n", .{
        label,
        if (start > line_start) "..." else "",
        std.zig.fmtEscapes(page[@min(start, end)..end]),
        if (end < line_end) "..." else "",
    });
}

/// A CALL, decoded: its function, the operation's context and, by the
/// function, what it carries. Anything cut short is said, not trusted.
pub fn call_write(out: anytype, call: []const u8, names: Names, registry: u32) !void {
    if (call.len < 11 or call[0] != @intFromEnum(protocol.CallTag.call)) {
        return out.print("call frame        not a CALL ({d} bytes)\n", .{call.len});
    }
    const name_len = std.mem.readInt(u16, call[9..11], .big);
    if (11 + name_len > call.len) return out.writeAll("call frame        cut short\n");
    const function = call[11..][0..name_len];
    const args = call[11 + name_len ..];
    try out.print("call function     {s}\n", .{function});
    const context = protocol.operation_context_read(args) orelse
        return out.writeAll("call context      cut short\n");
    try out.writeAll("call time         ");
    try time_write(out, context.now_ms);
    try out.print("\ncall visitor      {x:0>32}\ncall user         {x:0>32}\n", .{
        context.visitor,
        context.user,
    });
    if (context.dispatch.page == 0) {
        try out.writeAll("call dispatch     none\n");
    } else {
        try out.print("call dispatch     page {x:0>32} order {d}\n", .{
            context.dispatch.page,
            context.dispatch.order,
        });
    }
    var reader = Reader{ .bytes = args, .pos = protocol.operation_context_size };
    const decoded = if (std.mem.eql(u8, function, "handle_render"))
        handle_render_write(out, &reader, names, registry)
    else if (std.mem.eql(u8, function, "route_prefetch"))
        route_prefetch_write(out, &reader)
    else if (std.mem.eql(u8, function, "submitted_prefetch"))
        submitted_prefetch_write(out, &reader, names, registry)
    else
        out.writeAll("call args         not read: an unknown function\n");
    decoded catch |err| switch (err) {
        error.CutShort => try out.print("call args         cut short at byte {d}\n", .{reader.pos}),
        else => |e| return e,
    };
}

/// The CALL's arguments, read with every length checked.
const Reader = struct {
    bytes: []const u8,
    pos: usize,

    fn take(reader: *Reader, len: usize) error{CutShort}![]const u8 {
        if (reader.pos + len > reader.bytes.len) return error.CutShort;
        defer reader.pos += len;

        return reader.bytes[reader.pos..][0..len];
    }

    fn int(reader: *Reader, comptime T: type, endian: std.builtin.Endian) error{CutShort}!T {
        const bytes = try reader.take(@sizeOf(T));
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], endian);
    }
};

fn operation_value_write(out: anytype, reader: *Reader, names: Names, registry: u32) !void {
    const operation = try reader.int(protocol.OperationValue, .big);
    try out.print("call action       {d}", .{operation});
    if (registry == names.registry_checksum) {
        if (names.name_of(operation)) |name| try out.print(" .{s}", .{name});
    }
    try out.print("\ncall id           {x:0>32}\n", .{try reader.int(u128, .little)});
}

/// `[operation][id][route_len][method][path][params_len][params]
/// [body_len][body][row_set_count][row sets]` (`sidecar_dispatch.zig`).
fn handle_render_write(out: anytype, reader: *Reader, names: Names, registry: u32) !void {
    try operation_value_write(out, reader, names, registry);
    const route_len = try reader.int(u16, .big);
    if (route_len > 0) {
        const route = try reader.take(route_len);
        try out.print("call route        {s} {s}\n", .{ method_name(route[0]), route[1..] });
    }
    _ = try reader.take(try reader.int(u16, .big));
    try body_write(out, try reader.take(try reader.int(u16, .big)));
    const row_set_count = (try reader.take(1))[0];
    try out.print("call row sets     {d}\n", .{row_set_count});
    for (0..row_set_count) |index| {
        const header = protocol.read_row_set_header(reader.bytes, reader.pos) orelse
            return error.CutShort;
        const rows = protocol.read_row_count(reader.bytes, header.pos) orelse
            return error.CutShort;
        reader.pos = rows.pos;
        for (0..rows.count) |_| {
            for (0..header.count) |_| {
                const value = protocol.read_value(reader.bytes, reader.pos) orelse
                    return error.CutShort;
                reader.pos = value.pos;
            }
        }
        try out.print("call row set {d}    {d} rows, {d} columns\n", .{
            index + 1,
            rows.count,
            header.count,
        });
    }
}

/// `[method][path_len][path][body_len][body]`.
fn route_prefetch_write(out: anytype, reader: *Reader) !void {
    const method = (try reader.take(1))[0];
    const path = try reader.take(try reader.int(u16, .big));
    try out.print("call route        {s} {s}\n", .{ method_name(method), path });
    try body_write(out, try reader.take(try reader.int(u16, .big)));
}

/// `[operation][id][body_len][body]` (`sidecar_dispatch.zig`): the
/// operation the server submitted for a worker's run, and what it gave
/// it. A file of a server before protocol 16 may hold a
/// `worker_completion`, which is not read (an unknown function).
fn submitted_prefetch_write(out: anytype, reader: *Reader, names: Names, registry: u32) !void {
    try operation_value_write(out, reader, names, registry);
    try body_write(out, try reader.take(try reader.int(u16, .big)));
}

fn body_write(out: anytype, body: []const u8) !void {
    if (body.len == 0) return out.writeAll("call body         empty\n");
    if (text_is(body)) return out.print("call body         {s}\n", .{body});
    try out.print("call body         {d} bytes, not text\n", .{body.len});
}

/// Valid UTF-8 with no control character but tab and line breaks.
fn text_is(bytes: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(bytes)) return false;
    for (bytes) |byte| {
        if (byte < 0x20 and byte != '\t' and byte != '\n' and byte != '\r') return false;
        if (byte == 0x7f) return false;
    }
    return true;
}

fn method_name(value: u8) []const u8 {
    const method = std.meta.intToEnum(http.Method, value) catch return "(method?)";
    return switch (method) {
        .get => "GET",
        .put => "PUT",
        .post => "POST",
        .delete => "DELETE",
    };
}

pub fn operation_write(out: anytype, names: Names, header: *const SlotHeader) !void {
    if (names.of(header)) |name| return out.print(".{s}({d})", .{ name, header.operation });
    try out.print("({d})", .{header.operation});
}

/// An enum's name, or its number when the file holds one this binary
/// does not know (a later format's, or damage the checksum let by).
pub fn enum_name(comptime E: type, value: anytype) []const u8 {
    const e = std.meta.intToEnum(E, value) catch return "(unknown)";
    return @tagName(e);
}

pub fn stage_name(value: u8) []const u8 {
    if (value == 0) return "(none: a worker's run)";
    return enum_name(failure_record.Stage, value);
}

/// Milliseconds since the Unix epoch, as UTC: `2026-12-12T07:29:47.123Z`.
/// A time outside the years 1970 to 9999 is printed as its number: the
/// file is read whatever its bytes, and the calendar's arithmetic holds
/// only within its years (`failure_record_fuzz.zig` found it).
pub fn time_write(out: anytype, time_ms: i64) !void {
    const year_10000_ms: i64 = 253_402_300_800_000;
    if (time_ms < 0 or time_ms >= year_10000_ms) return out.print("({d} ms)", .{time_ms});
    const ms: u64 = @intCast(time_ms);
    const seconds = std.time.epoch.EpochSeconds{ .secs = ms / std.time.ms_per_s };
    const day = seconds.getEpochDay().calculateYearDay();
    const month_day = day.calculateMonthDay();
    const day_seconds = seconds.getDaySeconds();
    try out.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
        ms % std.time.ms_per_s,
    });
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;
const test_registry: u32 = 0x5eed_0001;

fn test_name_of(operation: u16) ?[]const u8 {
    return switch (operation) {
        7 => "create_thing",
        else => null,
    };
}

const test_names = Names{ .registry_checksum = test_registry, .name_of = &test_name_of };

fn test_record(reference: u128, time_ms: i64) failure_record.Record {
    return .{
        .reference = reference,
        .time_ms = time_ms,
        .slot_kind = .request,
        .operation = 7,
        .stage = .handle_pending,
        .cause = .sidecar_failed,
        .outcome = .failed,
        .failure_text = "[handle] .create_thing: boom",
    };
}

/// `test_record`, its CALL sent and answered after `ticks`.
fn test_record_timed(reference: u128, time_ms: i64, ticks: u32) failure_record.Record {
    var record = test_record(reference, time_ms);
    record.call_number = 1;
    record.call_duration = .{ .ticks = ticks, .tick_ms = 10 };
    return record;
}

fn test_writer(memory: []u8) failure_record.Writer {
    return failure_record.Writer.init_memory(memory, .{
        .slot_count = 4,
        .inputs = true,
        .calls = true,
        .registry_checksum = test_registry,
    });
}

fn expect_has(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("not found: {s}\nin: {s}\n", .{ part, text });
        return error.TestUnexpectedResult;
    }
}

test "failures command: the listing is newest first, one line each" {
    const memory = try testing.allocator.alloc(u8, failure_record.file_size(4));
    defer testing.allocator.free(memory);

    @memset(memory, 0);
    var writer = test_writer(memory);
    const references = [_]u128{ 0xaaaa, 0xbbbb, 0xcccc, 0xdddd, 0xeeee };
    // Five into four slots: the oldest is written over.
    for (references, 0..) |reference, index| {
        _ = writer.write(&test_record(reference, 1_765_524_587_123 + @as(i64, @intCast(index))));
        _ = writer.tick();
    }
    var output = std.ArrayList(u8).init(testing.allocator);
    defer output.deinit();

    const count = try list(testing.allocator, writer.target, 4, test_names, false, output.writer());
    try testing.expectEqual(@as(u32, 4), count);
    var lines = std.mem.splitScalar(u8, output.items, '\n');
    for ([_]u128{ 0xeeee, 0xdddd, 0xcccc, 0xbbbb }) |reference| {
        const line = lines.next().?;
        var hex: [32]u8 = undefined;
        _ = try std.fmt.bufPrint(&hex, "{x:0>32}", .{reference});
        try testing.expect(std.mem.indexOf(u8, line, &hex) != null);
        try testing.expect(std.mem.startsWith(u8, line, "2025-12-12T07:29:47.12"));
        try testing.expect(std.mem.indexOf(u8, line, "application  sidecar_failed") != null);
        try expect_has(line, ".create_thing(7)  request  failed  no call");
    }
    try testing.expectEqualStrings("", lines.next().?);
    try testing.expect(std.mem.indexOf(u8, output.items, "aaaa") == null);

    // Another registry's records name their operation by number only.
    const other = Names{ .registry_checksum = test_registry + 1, .name_of = &test_name_of };
    output.clearRetainingCapacity();
    _ = try list(testing.allocator, writer.target, 4, other, false, output.writer());
    try testing.expect(std.mem.indexOf(u8, output.items, "create_thing") == null);
    try expect_has(output.items, "  (7)  request");
}

test "failures command: a reference is found by its prefix, and only when it names one" {
    const memory = try testing.allocator.alloc(u8, failure_record.file_size(4));
    defer testing.allocator.free(memory);

    @memset(memory, 0);
    var writer = test_writer(memory);
    const first: u128 = 0x1234_5678_9abc_0000_0000_0000_0000_0001;
    const second: u128 = 0x1234_5678_9abd_0000_0000_0000_0000_0002;
    _ = writer.write(&test_record(first, 1_000));
    _ = writer.write(&test_record(second, 2_000));
    var header: SlotHeader = undefined;
    const source = writer.target;

    try testing.expectError(error.PrefixInvalid, lookup(source, 4, "1234567", &header));
    try testing.expectError(error.PrefixInvalid, lookup(source, 4, "1234567g", &header));
    try testing.expectError(error.Ambiguous, lookup(source, 4, "12345678", &header));
    try testing.expectError(error.NotFound, lookup(source, 4, "ffffffff", &header));
    _ = try lookup(source, 4, "123456789abc", &header);
    try testing.expectEqual(first, header.reference);
    _ = try lookup(source, 4, "123456789ABD", &header);
    try testing.expectEqual(second, header.reference);
    var full: [32]u8 = undefined;
    _ = try std.fmt.bufPrint(&full, "{x:0>32}", .{first});
    _ = try lookup(source, 4, &full, &header);
    try testing.expectEqual(first, header.reference);

    var output = std.ArrayList(u8).init(testing.allocator);
    defer output.deinit();

    try show(testing.allocator, output.writer(), &header, test_names, null);
    try expect_has(output.items, "cause             sidecar_failed");
    try expect_has(output.items, "action            .create_thing(7)");
    try expect_has(output.items, "[handle] .create_thing: boom");
    try expect_has(output.items, "frames            not kept");
}

test "failures command: a CALL is decoded, and one cut short is said" {
    const sd = @import("framework/sidecar_dispatch.zig").HandleRenderType(1024);
    var frame: [protocol.frame_max]u8 = undefined;
    const body = "{\"name\":\"a thing\"}";
    const len = sd.build_frame(&frame, 9, &.{
        .context = .{
            .now_ms = 1_765_524_587_123,
            .visitor = 0xabc,
            .user = 0,
            .seed = @splat(0x5e),
            .dispatch = .{ .page = 0xd15, .order = 3 },
        },
        .operation = 7,
        .id = 0xfeed,
        .route = null,
        .body = body,
        .rows_data = "",
        .row_set_count = 0,
    });
    var output = std.ArrayList(u8).init(testing.allocator);
    defer output.deinit();

    try call_write(output.writer(), frame[0..len], test_names, test_registry);
    try expect_has(output.items, "call function     handle_render");
    try expect_has(output.items, "call action       7 .create_thing");
    try expect_has(output.items, "call dispatch     page " ++ "0" ** 29 ++ "d15 order 3\n");
    try expect_has(output.items, "call body         " ++ body);
    try expect_has(output.items, "call row sets     0");

    output.clearRetainingCapacity();
    try call_write(output.writer(), frame[0 .. len - 3], test_names, test_registry);
    try expect_has(output.items, "cut short");
}

test "failures command: call records are listed with --calls, and shown by their reference" {
    const memory = try testing.allocator.alloc(u8, failure_record.file_size(4));
    defer testing.allocator.free(memory);

    @memset(memory, 0);
    var writer = test_writer(memory);
    const reference: u128 = 0xc0ff_ee00_0000_0000_0000_0000_0000_0001;
    // A request of two round trips: its route trip answered, its handle
    // trip failed. And a failure of another request.
    var route_trip = test_record(reference, 1_765_524_587_000);
    route_trip.stage = .route_prefetch_pending;
    route_trip.cause = null;
    route_trip.outcome = .answered;
    route_trip.call_number = 1;
    route_trip.failure_text = "";
    route_trip.call = "route-call";
    route_trip.call_duration = .{ .ticks = 0, .tick_ms = 10 };
    var handle_trip = test_record_timed(reference, 1_765_524_587_000, 500);
    handle_trip.call_number = 2;
    handle_trip.call = "handle-call";
    _ = writer.write(&route_trip);
    _ = writer.write(&handle_trip);
    _ = writer.write(&test_record(0xbbbb, 1_765_524_588_000));

    var output = std.ArrayList(u8).init(testing.allocator);
    defer output.deinit();

    const source = writer.target;
    try testing.expectEqual(@as(u32, 2), try list(
        testing.allocator,
        source,
        4,
        test_names,
        false,
        output.writer(),
    ));
    try testing.expect(std.mem.indexOf(u8, output.items, "call 1") == null);
    output.clearRetainingCapacity();
    try testing.expectEqual(@as(u32, 3), try list(
        testing.allocator,
        source,
        4,
        test_names,
        true,
        output.writer(),
    ));
    try expect_has(
        output.items,
        "call 1  route_prefetch_pending  .create_thing(7)  request  answered  under 10 ms\n",
    );
    try expect_has(output.items, ".create_thing(7)  request  failed  about 5000 ms (500 ticks)\n");

    output.clearRetainingCapacity();
    try testing.expectEqual(@as(u32, 2), try show_reference(
        testing.allocator,
        output.writer(),
        source,
        4,
        reference,
        null,
        test_names,
    ));
    // Oldest first: the route trip, then the failure.
    const route_at = std.mem.indexOf(u8, output.items, "call number       1").?;
    const handle_at = std.mem.indexOf(u8, output.items, "call number       2").?;
    try testing.expect(route_at < handle_at);
    try expect_has(output.items, "kind              none: a call answered, not a failure");
    try expect_has(output.items, "call took         under 10 ms\n");
    try expect_has(output.items, "call took         about 5000 ms (500 ticks)\n");
    try expect_has(output.items, "cause             sidecar_failed");

    var header: SlotHeader = undefined;
    try testing.expectError(
        error.CallNeeded,
        raw_pick(testing.allocator, source, 4, reference, null, &header),
    );
    try testing.expectError(
        error.NotFound,
        raw_pick(testing.allocator, source, 4, reference, 3, &header),
    );
    const frames = try testing.allocator.create([failure_record.frames_size]u8);
    defer testing.allocator.destroy(frames);

    for ([_]u8{ 1, 2 }, [_][]const u8{ "route-call", "handle-call" }) |number, call| {
        const index = try raw_pick(testing.allocator, source, 4, reference, number, &header);
        try testing.expectEqual(number, header.call_number);
        const bytes = frames_checked(source, 4, index, &header, frames).?;
        try testing.expect(std.mem.startsWith(u8, bytes, call));
    }
    _ = try raw_pick(testing.allocator, source, 4, 0xbbbb, null, &header);
    try testing.expectEqual(@as(u128, 0xbbbb), header.reference);
}

/// A handle's answer frame, as `answer.ts` (`handleAnswerEncode`)
/// builds one: a status, no session, one write of two parameters, no
/// dispatch, and a page: a list of one html item.
fn test_handle_answer(buffer: []u8, status: []const u8, page: []const u8) []const u8 {
    var stream = std.io.fixedBufferStream(buffer);
    const writer = stream.writer();
    writer.writeByte(@intFromEnum(protocol.CallTag.result)) catch unreachable;
    writer.writeInt(u64, 9, .big) catch unreachable;
    writer.writeByte(@intFromEnum(protocol.ResultFlag.success)) catch unreachable;
    writer.writeInt(u16, @intCast(status.len), .big) catch unreachable;
    writer.writeAll(status) catch unreachable;
    writer.writeByte(@intFromEnum(protocol.SessionByte.none)) catch unreachable;
    writer.writeByte(0) catch unreachable; // keep: nothing kept
    writer.writeByte(1) catch unreachable;
    writer.writeByte(@intFromEnum(protocol.RowsKind.exactly)) catch unreachable;
    writer.writeInt(u32, 1, .big) catch unreachable;
    const sql = "INSERT INTO things (id, n) VALUES (?1, ?2)";
    writer.writeInt(u16, sql.len, .big) catch unreachable;
    writer.writeAll(sql) catch unreachable;
    writer.writeByte(2) catch unreachable;
    writer.writeByte(@intFromEnum(protocol.TypeTag.text)) catch unreachable;
    writer.writeInt(u16, 4, .big) catch unreachable;
    writer.writeAll("pear") catch unreachable;
    writer.writeByte(@intFromEnum(protocol.TypeTag.integer)) catch unreachable;
    writer.writeInt(i64, -3, .little) catch unreachable;
    writer.writeByte(0) catch unreachable;
    writer.writeByte(1) catch unreachable; // One item: the page.
    writer.writeByte(@intFromEnum(protocol.ItemKind.html)) catch unreachable;
    writer.writeInt(u32, @intCast(page.len), .big) catch unreachable;
    writer.writeAll(page) catch unreachable;
    return stream.getWritten();
}

test "failures command: an answer is decoded, and two are compared by what they say" {
    var arena_instance = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    var recorded_buffer: [256]u8 = undefined;
    var now_buffer: [256]u8 = undefined;
    const recorded_bytes = test_handle_answer(&recorded_buffer, "ok", "<p>a</p>\n<p>seen=1</p>");
    const version = protocol.protocol_version;
    const recorded = try answer_decode(arena, "handle_render", recorded_bytes, version);
    var output = std.ArrayList(u8).init(testing.allocator);
    defer output.deinit();

    for (recorded.fields) |field| try output.writer().print("{s}={s}\n", .{
        field.label,
        field.value,
    });
    try expect_has(output.items, "flag=success\n");
    try expect_has(output.items, "status=\"ok\"\n");
    try expect_has(output.items, "session=none\n");
    try expect_has(output.items, "write 1=\"INSERT INTO things (id, n) VALUES (?1, ?2)\" " ++
        "(\"pear\", -3)  .expectRows(1)\n");
    try expect_has(output.items, "dispatches=0\n");
    try expect_has(output.items, "items=1\n");
    try expect_has(output.items, "item 1=html 22 bytes\n");

    // The same answer: nothing differs.
    output.clearRetainingCapacity();
    try testing.expectEqual(@as(u32, 0), try answers_compare(
        output.writer(),
        &recorded,
        &recorded,
    ));
    try testing.expectEqualStrings("", output.items);

    // Another status and another page of the same size: both said, the
    // page by its first line that differs.
    const now = try answer_decode(
        arena,
        "handle_render",
        test_handle_answer(&now_buffer, "sold_out", "<p>a</p>\n<p>seen=2</p>"),
        version,
    );
    try testing.expectEqual(@as(u32, 2), try answers_compare(output.writer(), &recorded, &now));
    try expect_has(
        output.items,
        "  status\n    recorded      \"ok\"\n    now           \"sold_out\"\n",
    );
    try expect_has(output.items, "  page differs from line 2, column 9\n");
    try expect_has(
        output.items,
        "    recorded      <p>seen=1</p>\n    now           <p>seen=2</p>\n",
    );

    // A failure where an answer was: the flag and what each held.
    output.clearRetainingCapacity();
    var failure_buffer: [64]u8 = undefined;
    const failure_data = [_]u8{@intFromEnum(protocol.FailureClass.threw)} ++ "[handle] .x: boom".*;
    const failure_len = protocol.build_result(&failure_buffer, 9, .failure, &failure_data).?;
    const failure_frame = failure_buffer[0..failure_len];
    const failed = try answer_decode(arena, "handle_render", failure_frame, version);
    _ = try answers_compare(output.writer(), &recorded, &failed);
    try expect_has(output.items, "  flag\n    recorded      success\n    now           failure\n");
    try expect_has(
        output.items,
        "  text\n    recorded      (none)\n    now           \"[handle] .x: boom\"\n",
    );

    // Cut short: said, not trusted.
    const cut = try answer_decode(arena, "handle_render", recorded_bytes[0..20], version);
    try testing.expectEqualStrings("cut short", cut.fields[cut.fields.len - 1].label);
}

test "failures command: a failure is read by its record's own protocol, an old one's text whole" {
    var call: [32]u8 = undefined;
    const call_len = protocol.build_call(&call, 9, "handle_render", "").?;
    var frames: [96]u8 = undefined;
    stdx.copy_disjoint(.exact, u8, frames[0..call_len], call[0..call_len]);
    const text = "[handle] .create_thing: boom";

    var output = std.ArrayList(u8).init(testing.allocator);
    defer output.deinit();

    // A record of protocol 25: its answer is `[flag][text]`, no class.
    // Its first byte, `[`, is its text's, never taken for a class.
    const old_len = protocol.build_result(frames[call_len..], 9, .failure, text).?;
    var header = SlotHeader{
        .reference = 0xabc,
        .registry_checksum = test_registry,
        .protocol_version = protocol_failure_class - 1,
        .operation = 7,
        .slot_kind = @intFromEnum(failure_record.SlotKind.request),
        .stage = @intFromEnum(failure_record.Stage.handle_pending),
        .kind = @intFromEnum(failure_record.Kind.application),
        .cause = @intFromEnum(failure_record.Cause.sidecar_failed),
        .outcome = @intFromEnum(failure_record.Outcome.failed),
        .call_number = 1,
        .call_len = @intCast(call_len),
        .answer_len = @intCast(old_len),
    };
    const old_frames = frames[0 .. call_len + old_len];
    try show(testing.allocator, output.writer(), &header, test_names, old_frames);
    try expect_has(output.items, "cause             sidecar_failed\n");
    try expect_has(output.items, "class             none: protocol 25 had no failure classes\n");
    try expect_has(output.items, "answer text       \"" ++ text ++ "\"\n");
    try testing.expect(std.mem.indexOf(u8, output.items, "answer class") == null);

    // The same bytes read as protocol 26 would lose the `[`: what the
    // record's version is for.
    var arena_instance = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_instance.deinit();

    const as_new = try answer_decode(
        arena_instance.allocator(),
        "handle_render",
        frames[call_len..][0..old_len],
        protocol_failure_class,
    );
    try testing.expectEqualStrings("(unknown)", as_new.field("class").?);

    // A record of this protocol: `[flag][class][text]`, its class shown
    // from its cause and from its answer.
    output.clearRetainingCapacity();
    const data = [_]u8{@intFromEnum(protocol.FailureClass.assertion)} ++ text.*;
    const new_len = protocol.build_result(frames[call_len..], 9, .failure, &data).?;
    header.protocol_version = protocol.protocol_version;
    header.cause = @intFromEnum(failure_record.Cause.sidecar_assertion);
    header.answer_len = @intCast(new_len);
    const new_frames = frames[0 .. call_len + new_len];
    try show(testing.allocator, output.writer(), &header, test_names, new_frames);
    try expect_has(output.items, "cause             sidecar_assertion\n");
    try expect_has(output.items, "class             assertion\n");
    try expect_has(output.items, "answer class      assertion\n");
    try expect_has(output.items, "answer text       \"" ++ text ++ "\"\n");

    // A worker's run that threw, of this protocol: class threw.
    output.clearRetainingCapacity();
    header.slot_kind = @intFromEnum(failure_record.SlotKind.worker_run);
    header.cause = @intFromEnum(failure_record.Cause.worker_failed);
    try show(testing.allocator, output.writer(), &header, test_names, null);
    try expect_has(output.items, "class             threw\n");
}
