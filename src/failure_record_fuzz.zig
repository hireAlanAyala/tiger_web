//! Failure record fuzzer: the file `framework/failure_record.zig` writes,
//! damaged, then opened and read.
//!
//! Each run writes random records into a file of a few slots (with and
//! without frames, call records among failures when the writer keeps
//! them, past the end of the slots and round again, from a random first
//! number, now and then past a tick's most), then damages
//! the file: torn writes at any offset, slot headers zeroed, filled at
//! random or copied from another slot, the file cut short, its header
//! damaged. The bytes written are kept apart (`pristine`), so what the
//! damage changed is known exactly. Then the readers run on the damaged
//! file (`slot_header_read`, `slot_frames_read`, `find`, `find_all`,
//! `count_valid`, and the command's `list`, with and without call
//! records, `lookup` and `raw_pick`), and `Writer.open` opens it.
//!
//! What must hold:
//! - Nothing crashes, whatever the bytes.
//! - A slot read as a record is one the writer wrote, byte for byte: a
//!   header whose checksum does not hold, or one copied from another
//!   slot, is never returned.
//! - Every record whose header the damage did not touch is returned
//!   exactly, with its frames when their bytes are whole too, and only
//!   then.
//! - `open` takes the number after the newest record not damaged, or,
//!   with the file's header damaged, moves the file aside (where the
//!   readers still find every record not damaged) and begins a new one.
//!   A record written after it is the newest. Without call records
//!   `open` reserves the file's size on the disk, and the readers after
//!   it still find every record: the reservation keeps the file's bytes.

const std = @import("std");
const assert = std.debug.assert;
const failure_record = @import("framework/failure_record.zig");
const failures_command = @import("failures_command.zig");
const checksum = @import("framework/checksum.zig").checksum;
const protocol = @import("framework/protocol.zig");
const FuzzArgs = @import("fuzz_lib.zig").FuzzArgs;
const PRNG = @import("stdx").PRNG;

const log = std.log.scoped(.fuzz);

const SlotHeader = failure_record.SlotHeader;
const header_size = failure_record.header_size;
const slot_size = failure_record.slot_size;

/// Few slots, so that records go round them, and the file stays small:
/// a slot is 516 KiB, so a file reserved on the disk (no call records)
/// is at most 6.1 MiB, made again each run.
const slots_most = 12;

const registry: u32 = 0x5eed_f00d;

const Stats = struct {
    runs: u64 = 0,
    records: u64 = 0,
    dropped: u64 = 0,
    returned: u64 = 0,
    calls_returned: u64 = 0,
    damaged: u64 = 0,
    frames_damaged: u64 = 0,
    file_header_damaged: u64 = 0,
    truncated: u64 = 0,
    wrapped: u64 = 0,
    /// Opens that reserved the file's size on the disk (`Writer.open`
    /// without call records, on a file system that can).
    reserved: u64 = 0,
};

/// What the writer put in each slot, as the reader must give it back.
/// Its bytes are in `pristine`; the record's slices are emptied, as the
/// buffers they named are written again for later records.
const Expected = struct {
    sequence: u64,
    record: failure_record.Record,
    text_len: u16,
    call_len: u32,
    answer_len: u32,
};

const Run = struct {
    prng: *PRNG,
    dir: []const u8,
    path: [:0]const u8,
    slot_count: u32,
    inputs: bool,
    /// Call records kept (`Options.calls`): implies `inputs`.
    calls: bool,
    /// The file's bytes as written, before any damage.
    pristine: []u8,
    /// The newest record in each slot, null for a slot never written.
    expected: [slots_most]?Expected,
    /// The frames written, a record's own copy: `Record` holds slices.
    frames: [slots_most][]u8,
    texts: [slots_most][protocol.failure_text_max]u8,
};

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    const events_max = args.events_max orelse 2_000;
    var prng = PRNG.from_seed(args.seed);

    var dir_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "/tmp/tiger_failure_record_fuzz.{d}.{x}", .{
        std.os.linux.getpid(),
        args.seed,
    });
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};

    var path_buf: [160]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, "{s}/app.db.failures", .{dir});

    const pristine = try allocator.alloc(u8, failure_record.file_size(slots_most));
    defer allocator.free(pristine);

    const frames = try allocator.alloc(u8, slots_most * failure_record.frames_size);
    defer allocator.free(frames);

    var stats: Stats = .{};
    for (0..events_max) |_| {
        const calls = prng.chance(PRNG.ratio(1, 3));
        var run: Run = .{
            .prng = &prng,
            .dir = dir,
            .path = path,
            .slot_count = prng.range_inclusive(u32, 1, slots_most),
            .inputs = calls or prng.chance(PRNG.ratio(1, 2)),
            .calls = calls,
            .pristine = undefined,
            .expected = @splat(null),
            .frames = undefined,
            .texts = undefined,
        };
        run.pristine = pristine[0..failure_record.file_size(run.slot_count)];
        @memset(run.pristine, 0);
        for (&run.frames, 0..) |*slot_frames, index| {
            const frames_size = failure_record.frames_size;
            slot_frames.* = frames[index * frames_size ..][0..frames_size];
        }
        try run_once(allocator, &run, &stats);
    }
    log.info("failure record fuzz: runs={d} records={d} dropped={d} returned={d} " ++
        "calls_returned={d} damaged={d} frames_damaged={d} file_header_damaged={d} " ++
        "truncated={d} wrapped={d} reserved={d}", .{
        stats.runs,           stats.records,             stats.dropped,
        stats.returned,       stats.calls_returned,      stats.damaged,
        stats.frames_damaged, stats.file_header_damaged, stats.truncated,
        stats.wrapped,        stats.reserved,
    });
    if (events_max >= 200) {
        // The runs reached what they are for.
        assert(stats.returned > 0);
        assert(stats.calls_returned > 0);
        assert(stats.damaged > 0);
        assert(stats.frames_damaged > 0);
        assert(stats.file_header_damaged > 0);
        assert(stats.truncated > 0);
        assert(stats.wrapped > 0);
        assert(stats.dropped > 0);
    }
}

fn run_once(allocator: std.mem.Allocator, run: *Run, stats: *Stats) !void {
    stats.runs += 1;
    records_write(run, stats);
    try file_write(run);
    const damage = try damage_apply(run, stats);

    // The damaged file, read as it is.
    {
        const file = try std.fs.cwd().openFile(run.path, .{});
        defer file.close();

        _ = try readers_check(allocator, run, file.handle, stats);
    }
    try open_check(allocator, run, damage, stats);
    try files_remove(run.dir);
}

fn records_write(run: *Run, stats: *Stats) void {
    const prng = run.prng;
    var writer = failure_record.Writer.init_memory(run.pristine, .{
        .slot_count = run.slot_count,
        .inputs = run.inputs,
        .calls = run.calls,
        .registry_checksum = registry,
    });
    // From a random first number now and then, as a file written by many
    // starts is.
    if (prng.boolean()) writer.sequence_next = prng.int_inclusive(u64, 1 << 48);
    const count = switch (prng.chances(.{ .few = 4, .round = 4, .many = 1 })) {
        .few => prng.int_inclusive(u32, run.slot_count),
        .round => prng.range_inclusive(u32, run.slot_count, 3 * run.slot_count),
        .many => prng.range_inclusive(u32, 0, 40),
    };
    if (count > run.slot_count) stats.wrapped += 1;
    // Usually a tick ends before its most; now and then records are
    // given past it and dropped.
    const per_tick_max = failure_record.failure_records_per_tick_max;
    const tick_every = prng.range_inclusive(u32, 1, per_tick_max + 3);
    for (0..count) |number| {
        if (number % tick_every == 0) _ = writer.tick();
        const sequence = writer.sequence_next;
        const index: u32 = @intCast(sequence % run.slot_count);
        const record = record_random(run, index);
        switch (writer.write(&record)) {
            .written => {
                stats.records += 1;
                assert(writer.sequence_next == sequence + 1);
                var kept = record;
                kept.failure_text = "";
                kept.call = "";
                kept.answer = "";
                run.expected[index] = .{
                    .sequence = sequence,
                    .record = kept,
                    .text_len = @intCast(record.failure_text.len),
                    .call_len = if (run.inputs) @intCast(record.call.len) else 0,
                    .answer_len = if (run.inputs) @intCast(record.answer.len) else 0,
                };
            },
            .dropped => {
                stats.dropped += 1;
                assert(writer.sequence_next == sequence);
            },
            .unwritten => unreachable,
        }
    }
    writer.deinit();
}

/// A record of random fields that `Writer.write` takes, its text and
/// frames in slot `index`'s buffers (the slot it is written to).
fn record_random(run: *Run, index: u32) failure_record.Record {
    const prng = run.prng;
    // A call record only from a writer that keeps them, and never of a
    // worker's run.
    const answered = run.calls and prng.boolean();
    const slot_kinds_answered = [_]failure_record.SlotKind{
        .request,
        .worker_completion,
        .cron,
        .stream,
    };
    const outcomes_failed = [_]failure_record.Outcome{
        .nothing_applied,
        .failed,
        .saved_not_shown,
    };
    const slot_kind = if (answered)
        slot_kinds_answered[prng.index(&slot_kinds_answered)]
    else
        prng.enum_uniform(failure_record.SlotKind);
    const outcome: failure_record.Outcome =
        if (answered) .answered else outcomes_failed[prng.index(&outcomes_failed)];
    const stage: ?failure_record.Stage = if (answered)
        (if (prng.boolean()) .route_prefetch_pending else .handle_pending)
    else if (slot_kind == .worker_run)
        null
    else
        prng.enum_uniform(failure_record.Stage);
    const names_dispatch = slot_kind == .worker_run or
        (slot_kind == .worker_completion and prng.boolean());
    const dispatch_op: u64 = if (names_dispatch) prng.range_inclusive(u64, 1, 1 << 40) else 0;

    const text_len = if (answered) 0 else prng.int_inclusive(usize, protocol.failure_text_max);
    const text = run.texts[index][0..text_len];
    prng.fill(text);
    const call_len = frame_len_random(prng);
    const answer_len = frame_len_random(prng);
    const frames = run.frames[index];
    prng.fill(frames[0 .. call_len + answer_len]);
    const call_number: u8 = if (answered)
        prng.range_inclusive(u8, 1, 2)
    else if (slot_kind == .worker_run) 0 else prng.int_inclusive(u8, 2);
    return .{
        .reference = prng.range_inclusive(u128, 1, std.math.maxInt(u128)),
        .time_ms = @intCast(prng.range_inclusive(u64, 1, std.math.maxInt(i64))),
        .slot_kind = slot_kind,
        .operation = prng.int(u16),
        .stage = stage,
        .cause = if (answered) null else prng.enum_uniform(failure_record.Cause),
        .outcome = outcome,
        .call_number = call_number,
        // Unknown (0) now and then, as from a sidecar that does not say.
        .handlers_fingerprint = if (call_number > 0 and prng.boolean()) prng.int(u128) else 0,
        // Every CALL sent is timed, a worker's run's too, and only those.
        .call_duration = if (call_number > 0 or slot_kind == .worker_run)
            .{
                .ticks = prng.int(u32),
                .tick_ms = prng.range_inclusive(u16, 1, std.math.maxInt(u16)),
            }
        else
            null,
        .applied_op = if (outcome == .saved_not_shown or answered) prng.int(u64) else 0,
        .applied_checksum = prng.int(u128),
        .dispatch_op = dispatch_op,
        .dispatch_index = prng.int(u32),
        .attempt = if (dispatch_op > 0) prng.int(u32) else 0,
        .failure_text = text,
        .call = frames[0..call_len],
        .answer = frames[call_len..][0..answer_len],
    };
}

fn frame_len_random(prng: *PRNG) usize {
    return switch (prng.chances(.{ .none = 2, .small = 6, .most = 1 })) {
        .none => 0,
        .small => prng.int_inclusive(usize, 2048),
        .most => prng.range_inclusive(usize, protocol.frame_max - 64, protocol.frame_max),
    };
}

/// The pristine bytes into the file: its header and what each slot holds,
/// the rest a hole, as the server's file is.
fn file_write(run: *const Run) !void {
    const file = try std.fs.cwd().createFile(run.path, .{ .truncate = true });
    defer file.close();

    try file.setEndPos(run.pristine.len);
    try file.pwriteAll(run.pristine[0..header_size], 0);
    for (0..run.slot_count) |index| {
        const expected = run.expected[index] orelse continue;
        const offset = header_size + index * slot_size;
        const len = header_size + expected.call_len + expected.answer_len;
        try file.pwriteAll(run.pristine[offset..][0..len], offset);
    }
}

const Damage = struct {
    file_header: bool,
    /// The file's size after the damage: 0 is a new file to `open`.
    size: u64,
};

fn damage_apply(run: *Run, stats: *Stats) !Damage {
    const prng = run.prng;
    const file = try std.fs.cwd().openFile(run.path, .{ .mode = .read_write });
    defer file.close();

    const weights = .{
        .torn = 6,
        .zeroed = 2,
        .random = 2,
        .copied = 2,
        .truncated = 1,
        .file_header = 1,
    };
    const count = prng.int_inclusive(u32, 4);
    var bytes: [header_size]u8 = undefined;
    for (0..count) |_| {
        const index = prng.int_inclusive(u32, run.slot_count - 1);
        const slot_offset: u64 = header_size + @as(u64, index) * slot_size;
        switch (prng.chances(weights)) {
            .torn => {
                // A write cut short: some bytes, anywhere in a slot,
                // most often in or just past its header; new or zero.
                const offset = slot_offset + if (prng.boolean())
                    prng.int_inclusive(u64, header_size + 4096)
                else
                    prng.int_inclusive(u64, slot_size - 1);
                const torn = bytes[0..prng.range_inclusive(usize, 1, header_size)];
                if (prng.boolean()) prng.fill(torn) else @memset(torn, 0);
                try file.pwriteAll(torn, offset);
            },
            .zeroed => {
                @memset(&bytes, 0);
                try file.pwriteAll(&bytes, slot_offset);
            },
            .random => {
                prng.fill(&bytes);
                try file.pwriteAll(&bytes, slot_offset);
            },
            .copied => {
                // A whole header, its checksum good, in another slot.
                const from = prng.int_inclusive(u32, run.slot_count - 1);
                const from_offset = header_size + @as(usize, from) * slot_size;
                try file.pwriteAll(run.pristine[from_offset..][0..header_size], slot_offset);
            },
            .truncated => {
                stats.truncated += 1;
                try file.setEndPos(prng.int_inclusive(u64, run.pristine.len));
            },
            .file_header => {
                const offset = prng.int_inclusive(u64, header_size - 1);
                var byte: [1]u8 = .{0};
                _ = try file.preadAll(&byte, offset);
                byte[0] +%= prng.range_inclusive(u8, 1, 255);
                try file.pwriteAll(&byte, offset);
            },
        }
    }
    var head: [header_size]u8 = undefined;
    const head_len = try file.preadAll(&head, 0);
    const file_header_damaged = head_len < header_size or
        !std.mem.eql(u8, &head, run.pristine[0..header_size]);
    if (file_header_damaged) stats.file_header_damaged += 1;
    return .{ .file_header = file_header_damaged, .size = (try file.stat()).size };
}

/// Whether the file holds `expected` bytes at `offset`, all of them.
fn bytes_whole(fd: std.posix.fd_t, expected: []const u8, offset: u64) bool {
    var buffer: [header_size]u8 = undefined;
    var done: usize = 0;
    while (done < expected.len) {
        const len = @min(buffer.len, expected.len - done);
        const read = std.posix.pread(fd, buffer[0..len], offset + done) catch return false;
        if (read != len) return false;
        if (!std.mem.eql(u8, buffer[0..len], expected[done..][0..len])) return false;
        done += len;
    }
    return true;
}

/// Every reader on the file `fd`, against what was written. Returns the
/// newest record not damaged.
fn readers_check(
    allocator: std.mem.Allocator,
    run: *const Run,
    fd: std.posix.fd_t,
    stats: *Stats,
) !?u64 {
    const source: failure_record.Target = .{ .file = fd };
    var whole_count: u32 = 0;
    var whole_answered: u32 = 0;
    var newest: ?u64 = null;
    var header: SlotHeader = undefined;
    for (0..run.slot_count) |slot| {
        const index: u32 = @intCast(slot);
        const offset: u64 = header_size + @as(u64, index) * slot_size;
        const pristine_header = run.pristine[offset..][0..header_size];
        const whole = bytes_whole(fd, pristine_header, offset);
        const read = failure_record.slot_header_read(source, run.slot_count, index, &header);
        if (read == .valid) {
            // Only a record the writer wrote, in its own slot, byte for
            // byte: its checksum holds.
            assert(run.expected[index] != null);
            assert(std.mem.eql(u8, std.mem.asBytes(&header), pristine_header));
            assert(header.checksum == checksum(std.mem.asBytes(&header)[@sizeOf(u128)..]));
        }
        const expected = run.expected[index] orelse {
            if (whole) assert(read == .empty);
            continue;
        };
        if (!whole) {
            stats.damaged += 1;
            assert(read != .valid);
            continue;
        }
        assert(read == .valid);
        stats.returned += 1;
        whole_count += 1;
        if (expected.record.outcome == .answered) {
            stats.calls_returned += 1;
            whole_answered += 1;
        }
        newest = @max(newest orelse 0, expected.sequence);
        header_check(&header, &expected);
        try frames_check(run, source, index, &header, fd, offset + header_size, stats);
        try lookup_check(allocator, run, source, index, header.reference);
    }
    assert(failure_record.count_valid(source, run.slot_count) == whole_count);
    try list_check(allocator, run, source, whole_count, whole_answered);
    return newest;
}

fn header_check(header: *const SlotHeader, expected: *const Expected) void {
    const record = &expected.record;
    assert(header.sequence == expected.sequence);
    assert(header.reference == record.reference);
    assert(header.time_ms == record.time_ms);
    assert(header.operation == record.operation);
    assert(header.slot_kind == @intFromEnum(record.slot_kind));
    assert(header.stage == if (record.stage) |stage| @intFromEnum(stage) else 0);
    if (record.cause) |cause| {
        assert(header.cause == @intFromEnum(cause));
        assert(header.kind == @intFromEnum(failure_record.kind_of(cause)));
        assert(!header.answered());
    } else {
        assert(header.cause == 0);
        assert(header.kind == 0);
        assert(header.answered());
    }
    assert(header.outcome == @intFromEnum(record.outcome));
    assert(header.call_number == record.call_number);
    assert(header.handlers_fingerprint == record.handlers_fingerprint);
    if (record.call_duration) |duration| {
        assert(header.duration().?.ticks == duration.ticks);
        assert(header.duration().?.tick_ms == duration.tick_ms);
    } else {
        assert(header.duration() == null);
        assert(header.call_ticks == 0);
    }
    assert(header.applied_op == record.applied_op);
    assert(header.applied_checksum == record.applied_checksum);
    assert(header.dispatch_op == record.dispatch_op);
    assert(header.dispatch_index == record.dispatch_index);
    assert(header.attempt == record.attempt);
    assert(header.registry_checksum == registry);
    assert(header.failure_text_len == expected.text_len);
    assert(header.call_len == expected.call_len);
    assert(header.answer_len == expected.answer_len);
}

/// The frames are given back when their bytes are whole, and only then.
fn frames_check(
    run: *const Run,
    source: failure_record.Target,
    index: u32,
    header: *const SlotHeader,
    fd: std.posix.fd_t,
    offset: u64,
    stats: *Stats,
) !void {
    const len = header.call_len + header.answer_len;
    const pristine_frames = run.pristine[offset..][0..len];
    const whole = bytes_whole(fd, pristine_frames, offset);
    if (!whole) stats.frames_damaged += 1;
    const frames = run.frames[index][0..failure_record.frames_size];
    const read = failure_record.slot_frames_read(source, run.slot_count, index, header, frames);
    assert(read == whole);
    if (read) assert(std.mem.eql(u8, frames[0..len], pristine_frames));
}

/// The record is found by its reference, whole or by a prefix the
/// command takes; a random prefix finds a record that begins with it,
/// or none.
fn lookup_check(
    allocator: std.mem.Allocator,
    run: *const Run,
    source: failure_record.Target,
    index: u32,
    reference: u128,
) !void {
    var header: SlotHeader = undefined;
    assert(failure_record.find(source, run.slot_count, reference, &header) == index);
    // The one record of its reference: every reference is random here.
    var found_buffer: [slots_most]failure_record.Found = undefined;
    const records = failure_record.find_all(source, run.slot_count, reference, &found_buffer);
    assert(records.len == 1);
    assert(records[0].index == index);
    const call_number: ?u8 = if (run.prng.boolean()) null else header.call_number;
    const picked = try failures_command.raw_pick(
        allocator,
        source,
        run.slot_count,
        reference,
        call_number,
        &header,
    );
    assert(picked == index);
    var digits: [32]u8 = undefined;
    _ = std.fmt.bufPrint(&digits, "{x:0>32}", .{reference}) catch unreachable;
    // Another record's reference may begin with the same short prefix
    // (one chance in 4 billion a pair, at 8 digits): ambiguous, never
    // the other record.
    const prefix_len = run.prng.range_inclusive(usize, failures_command.prefix_min, 32);
    const prefix = digits[0..prefix_len];
    if (failures_command.lookup(source, run.slot_count, prefix, &header)) |found| {
        assert(found == index);
        assert(header.reference == reference);
    } else |err| switch (err) {
        error.Ambiguous => assert(prefix_len < 32),
        error.PrefixInvalid, error.NotFound => unreachable,
    }

    var random: [32]u8 = undefined;
    for (&random) |*digit| digit.* = "0123456789abcdef"[run.prng.int_inclusive(u8, 15)];
    const random_len = run.prng.range_inclusive(usize, 0, 32);
    if (failures_command.lookup(source, run.slot_count, random[0..random_len], &header)) |_| {
        assert(random_len >= failures_command.prefix_min);
        _ = std.fmt.bufPrint(&digits, "{x:0>32}", .{header.reference}) catch unreachable;
        assert(std.mem.eql(u8, digits[0..random_len], random[0..random_len]));
    } else |err| switch (err) {
        error.PrefixInvalid => assert(random_len < failures_command.prefix_min),
        error.NotFound, error.Ambiguous => {},
    }
}

fn list_check(
    allocator: std.mem.Allocator,
    run: *const Run,
    source: failure_record.Target,
    whole_count: u32,
    whole_answered: u32,
) !void {
    assert(whole_answered <= whole_count);
    if (!run.calls) assert(whole_answered == 0);
    var output = std.ArrayList(u8).init(allocator);
    defer output.deinit();

    const names = failures_command.Names{ .registry_checksum = registry, .name_of = &name_none };
    const writer = output.writer();
    // Failures only, then the call records too.
    for ([_]bool{ false, true }) |calls| {
        output.clearRetainingCapacity();
        const count = try failures_command.list(
            allocator,
            source,
            run.slot_count,
            names,
            calls,
            writer,
        );
        const listed = if (calls) whole_count else whole_count - whole_answered;
        assert(count == listed);
        assert(std.mem.count(u8, output.items, "\n") == listed);
    }
}

fn name_none(operation: u16) ?[]const u8 {
    _ = operation;
    return null;
}

/// `open` on the damaged file: the number after the newest record not
/// damaged, or, its header damaged, the file moved aside and a new one.
/// A record written then is the newest.
fn open_check(allocator: std.mem.Allocator, run: *Run, damage: Damage, stats: *Stats) !void {
    var writer = failure_record.Writer.open(run.path, .{
        .slot_count = run.slot_count,
        .inputs = run.inputs,
        .calls = run.calls,
        .registry_checksum = registry,
    }) catch unreachable;
    defer writer.deinit();

    const fd = writer.target.file;
    // Reserved only without call records; when reserved, every byte of
    // the file has its block, and the readers below find what the damage
    // left: the reservation kept the file's bytes.
    if (run.calls) assert(!writer.reserved);
    if (writer.reserved) {
        stats.reserved += 1;
        const stat = try std.posix.fstat(fd);
        assert(@as(u64, @intCast(stat.blocks)) * 512 >= failure_record.file_size(run.slot_count));
    }
    if (damage.file_header) {
        assert(writer.sequence_next == 0);
        assert(failure_record.count_valid(writer.target, run.slot_count) == 0);
        // The damaged file, kept: its records are all still read.
        var aside_buf: [200]u8 = undefined;
        const aside_found = try aside_path(run.dir, &aside_buf);
        assert((aside_found != null) == (damage.size > 0));
        if (aside_found) |aside| {
            const file = try std.fs.cwd().openFile(aside, .{});
            defer file.close();

            _ = try readers_check(allocator, run, file.handle, stats);
        }
    } else {
        const newest = try readers_check(allocator, run, fd, stats);
        assert(writer.sequence_next == if (newest) |sequence| sequence + 1 else 0);
    }
    // One record more: the newest, in the slot its number names.
    const sequence = writer.sequence_next;
    const index: u32 = @intCast(sequence % run.slot_count);
    var record = record_random(run, index);
    record.call = "";
    record.answer = "";
    assert(writer.write(&record) == .written);
    var header: SlotHeader = undefined;
    assert(failure_record.find(writer.target, run.slot_count, record.reference, &header) == index);
    assert(header.sequence == sequence);
    assert(header.failure_text_len == record.failure_text.len);
    assert(std.mem.eql(u8, header.text(), record.failure_text));
    for (0..run.slot_count) |slot| {
        const index_read: u32 = @intCast(slot);
        const read =
            failure_record.slot_header_read(writer.target, run.slot_count, index_read, &header);
        if (read == .valid) assert(header.sequence <= sequence);
    }
}

fn aside_path(dir: []const u8, buffer: *[200]u8) !?[]const u8 {
    var directory = try std.fs.cwd().openDir(dir, .{ .iterate = true });
    defer directory.close();

    var iterator = directory.iterate();
    var found: ?[]const u8 = null;
    while (try iterator.next()) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "app.db.failures" ++ failure_record.aside_suffix)) {
            continue;
        }
        assert(found == null);
        found = try std.fmt.bufPrint(buffer, "{s}/{s}", .{ dir, entry.name });
    }
    return found;
}

/// The file and any moved aside, for the next run.
fn files_remove(dir: []const u8) !void {
    try std.fs.cwd().deleteTree(dir);
    try std.fs.cwd().makePath(dir);
}
