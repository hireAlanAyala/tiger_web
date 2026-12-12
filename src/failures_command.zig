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
/// kind and cause, the operation, and what its user was told. With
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
        try out.print("  {s}  {s}\n", .{
            enum_name(failure_record.SlotKind, header.slot_kind),
            enum_name(failure_record.Outcome, header.outcome),
        });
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
        try show(out, &header, names, bytes);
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
pub fn show(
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
    try out.writeAll("operation         ");
    try operation_write(out, names, header);
    try out.print("\nstage             {s}\n", .{stage_name(header.stage)});
    try out.print("call number       {d}\n", .{header.call_number});
    if (header.answered() and header.cause == 0) {
        try out.writeAll("kind              none: a call answered, not a failure\n");
        try out.writeAll("cause             none\n");
    } else {
        try out.print("kind              {s}\n", .{enum_name(failure_record.Kind, header.kind)});
        try out.print("cause             {s}\n", .{enum_name(failure_record.Cause, header.cause)});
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
    try answer_write(out, bytes[header.call_len..]);
}

fn answer_write(out: anytype, answer: []const u8) !void {
    try out.print("answer frame      {d} bytes", .{answer.len});
    if (answer.len >= protocol.result_prefix_size) {
        try out.print(", flag {d}", .{answer[protocol.result_prefix_size - 1]});
    }
    try out.writeAll("\n");
}

/// A CALL, decoded: its function, the operation's context and, by the
/// function, what it carries. Anything cut short is said, not trusted.
fn call_write(out: anytype, call: []const u8, names: Names, registry: u32) !void {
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
    var reader = Reader{ .bytes = args, .pos = protocol.operation_context_size };
    const decoded = if (std.mem.eql(u8, function, "handle_render"))
        handle_render_write(out, &reader, names, registry)
    else if (std.mem.eql(u8, function, "route_prefetch"))
        route_prefetch_write(out, &reader)
    else if (std.mem.eql(u8, function, "worker_completion"))
        worker_completion_write(out, &reader, names, registry)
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
    try out.print("call operation    {d}", .{operation});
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

/// `[operation][id][outcome][body_len][body]`.
fn worker_completion_write(out: anytype, reader: *Reader, names: Names, registry: u32) !void {
    try operation_value_write(out, reader, names, registry);
    const outcome = (try reader.take(1))[0];
    try out.print("call outcome      {s}\n", .{enum_name(protocol.WorkerOutcome, outcome)});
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

fn operation_write(out: anytype, names: Names, header: *const SlotHeader) !void {
    if (names.of(header)) |name| return out.print(".{s}({d})", .{ name, header.operation });
    try out.print("({d})", .{header.operation});
}

/// An enum's name, or its number when the file holds one this binary
/// does not know (a later format's, or damage the checksum let by).
fn enum_name(comptime E: type, value: anytype) []const u8 {
    const e = std.meta.intToEnum(E, value) catch return "(unknown)";
    return @tagName(e);
}

fn stage_name(value: u8) []const u8 {
    if (value == 0) return "(none: a worker's run)";
    return enum_name(failure_record.Stage, value);
}

/// Milliseconds since the Unix epoch, as UTC: `2026-12-12T07:29:47.123Z`.
/// A time outside the years 1970 to 9999 is printed as its number: the
/// file is read whatever its bytes, and the calendar's arithmetic holds
/// only within its years (`failure_record_fuzz.zig` found it).
fn time_write(out: anytype, time_ms: i64) !void {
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
        try testing.expect(std.mem.indexOf(u8, line, ".create_thing(7)  request  failed") != null);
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

    try show(output.writer(), &header, test_names, null);
    try expect_has(output.items, "cause             sidecar_failed");
    try expect_has(output.items, "operation         .create_thing(7)");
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
    try expect_has(output.items, "call operation    7 .create_thing");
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
    var handle_trip = test_record(reference, 1_765_524_587_000);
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
        "call 1  route_prefetch_pending  .create_thing(7)  request  answered",
    );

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
