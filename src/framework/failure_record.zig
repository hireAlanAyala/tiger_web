//! The failure record: why an operation the server gave up on failed,
//! kept in a file of its own beside the database (`<db>.failures`), so
//! that the reference on a failure page and in the log leads to it
//! (`docs/plans/developer-primitives.md`, "The failure record").
//!
//! Not a table in the project's database: the database may be what
//! failed, and a failed transaction is rolled back before anything
//! could be written. Not the write-ahead log: failures would become
//! permanent history, and the log would keep users' inputs for ever.
//! TigerBeetle has no counterpart: its inputs are durable before they
//! run, so it never keeps one that did not commit.
//!
//! The file is a ring of fixed slots behind a file header:
//!
//!     [file header: 4 KiB][slot 0][slot 1]...[slot N-1]
//!     slot: [slot header: 4 KiB][frames: 2 * protocol.frame_max]
//!
//! Record number `sequence` goes to slot `sequence % N`, overwriting the
//! oldest. A slot's header holds what is known about the failure, the
//! failure text, and the lengths of the frames; the frames region holds
//! the exact CALL frame the server sent and, right after it, the exact
//! answer that came back, when inputs are kept (`Options.inputs`), and
//! nothing otherwise. Each slot holds the largest record whole, so
//! nothing is ever cut.
//!
//! Reserved in production, sparse in development. The file is made with
//! its full logical size (`ftruncate`). Without call records (a server
//! in production) its whole size is then reserved on the disk
//! (`fallocate`, as TigerBeetle reserves its data file), so that a disk
//! too full to hold it shows when the server starts, not when a failure
//! is being recorded, the moment a record is most wanted. With call
//! records (`tiger-web dev`) it stays sparse: a slot costs disk only
//! once it is written. The owner's rule: "storage is cheap. Cheaper than
//! failure and debugging time." A reservation that cannot be made is
//! said once and the server runs on (`Writer.open`).
//!
//! Writing is one positioned, blocking write per record, with no sync,
//! and nothing that can fail it stops the server or keeps a request from
//! being answered: a write that fails (a full disk, an I/O error) is
//! counted and logged once per start. A torn write spoils only its own
//! slot: every slot carries its own checksums, and a slot whose header
//! does not check is skipped. At most `failure_records_per_tick_max`
//! records are written per tick; the rest are counted as dropped.
//!
//! With `Options.calls` (`--failures-calls`, which `tiger-web dev`
//! passes) the ring keeps a record of every CALL the sidecar answered
//! and the server took, not only of failures: a call record
//! (`Outcome.answered`, no cause), in the same slots and format, its
//! CALL and answer kept, for replay to give the CALL again and compare
//! the answers. A CALL has one record at most: a call record, or the
//! failure record of the operation that failed holding it.
//!
//! Domain-free: an operation is its wire value (`protocol.OperationValue`)
//! and the record names the registry it belongs to.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const stdx = @import("stdx");
const protocol = @import("protocol.zig");
const checksum_module = @import("checksum.zig");
const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.failure_record));

const checksum = checksum_module.checksum;
const ChecksumStream = checksum_module.ChecksumStream;

/// The format a server reads and writes. A file of another version is
/// moved aside, never read as this one (`open`). Version 2: call
/// records (`Outcome.answered`, cause 0) and the CALL's number in its
/// operation (`SlotHeader.call_number`). Version 3: the fingerprint of
/// the handlers that answered (`SlotHeader.handlers_fingerprint`).
/// Version 4: how long the CALL took (`SlotHeader.call_ticks`,
/// `SlotHeader.call_tick_ms`).
pub const format_version: u32 = 4;

/// "tigerfai" in ASCII, as a little-endian u64: what tells a failure
/// file from anything else at the path.
pub const magic: u64 = 0x6961_6672_6567_6974;

/// The file header's size, and the slot header's: a page, so that every
/// slot begins on a page and a record without inputs is one page
/// written.
pub const header_size = 4096;

/// A CALL and its answer, each at most a frame (`protocol.frame_max`):
/// the largest record fits whole, and a developer has nothing to declare.
pub const frames_size = 2 * protocol.frame_max;

/// A slot: its header, then the frames.
pub const slot_size = header_size + frames_size;

/// The slots when `--failures` is not given. 256 slots are 132 MiB,
/// reserved on the disk when the server starts (`Writer.open`), so that
/// every record has its room: the largest record with inputs is 516
/// KiB, 129 MiB when every slot holds one; diagnostics alone write 4 KiB
/// a record. The newest 256 failures: a storm of one cause fills the
/// ring with it in under a second at the per-tick bound (8 per 10 ms
/// tick), which is the case the deferred "first failures of a storm" is
/// for.
pub const slots_default = 256;

/// The slots `tiger-web dev` asks for, with call records kept
/// (`Options.calls`). Successes share the ring with failures there, so
/// the ring is larger, so that a failure is still there when the
/// developer turns to it. A developer clicking through a page makes a
/// few calls a second (one or two a request, more with live pages
/// re-rendered); at 10 a second 4,096 slots hold the last 7 minutes,
/// at 1 a second over an hour. A load test against `dev` goes round the
/// ring in seconds, which is what the ring is for: the newest.
///
/// Disk, the file being sparse (not reserved: `Writer.open`): the
/// logical size is 2.0 GiB (4,096 *
/// 516 KiB). A slot costs its 4 KiB header and the frames written: a
/// request with a CALL of 2 KiB and a page of 30 KiB is 36 KiB, 144 MiB
/// when every slot holds one; every slot holding the largest (two
/// frames of 256 KiB) is the 2.0 GiB of the logical size. The scan at
/// start reads 16 MiB of headers. Storage is cheap
/// (`docs/internal/decision-failure-record.md`).
pub const slots_development = 4_096;

/// The most slots a server is given. Bounds the scan at start, which
/// reads every slot's header (16,384 * 4 KiB = 64 MiB, most of it holes
/// read as zeros), and the file's logical size (8.1 GiB), which is the
/// disk a server without call records reserves at most.
pub const slots_max = 16_384;

/// The most records written in one tick; past it a failure is still
/// answered, logged and counted, and its record is dropped (counted).
///
/// Measured 2026-12-12 on this machine (NVMe, ext4, page cache, no
/// sync), 1,000 positioned writes into a sparse file of 256 slots: 4 KiB
/// (a record without inputs) p50 0.7 us, p99 3.9 us, max 13 us; 4 KiB +
/// 512 KiB (the largest record with inputs) p50 46 us, p99 95 us, max
/// 150 us, the first writes into new blocks being the slowest. A tick
/// is 10 ms. The bound keeps failure records under a tenth of a tick in
/// the worst case: 1 ms / 125 us = 8. Without inputs 8 records cost
/// about 30 us. 8 per tick is 800 failures recorded a second, more than
/// any healthy server should see; a storm past it is what the drop
/// counter and its log line report.
pub const failure_records_per_tick_max = 8;

/// The exit code of a server started with `--failures-on-page` that
/// stopped at an assertion (class `assertion`, cause
/// `sidecar_assertion`; piece 9.5), once its record was written and its
/// page sent. `tiger-web dev` reads the newest record then, says its
/// text (where the assertion is), and starts the server again at the
/// next save. Any other stop of a server is 1.
pub const assertion_stop_exit_code: u8 = 3;

comptime {
    assert(slot_size % header_size == 0);
    assert(protocol.failure_text_max < header_size);
    assert(slots_default <= slots_max);
    assert(slots_development <= slots_max);
    assert(slots_default < slots_development);
    assert(failure_records_per_tick_max > 0);
    assert(@as(u64, slots_max) * slot_size + header_size <= std.math.maxInt(i64));
}

/// The four kinds the plan names: they decide retries, restarting a
/// sidecar and what the page may claim (`decision-teapot.md`).
pub const Kind = enum(u8) {
    /// The application's code: a handler threw, a query or write it
    /// gave failed.
    application = 1,
    /// The server's or the machine's: no sidecar, no answer in time, no
    /// room, no log.
    infrastructure = 2,
    /// A limit of the framework's, reached by an answer a correct
    /// sidecar can give.
    limit = 3,
    /// An answer no correct sidecar gives.
    protocol = 4,
};

/// What failed, where. Each site that gives up on an operation names
/// one; `kind_of` maps every one to its kind.
pub const Cause = enum(u8) {
    /// The sidecar answered with the failure flag, class `threw`
    /// (`protocol.FailureClass`): a handler threw. Before protocol 26,
    /// which has no class, any failure the sidecar answered: a throw, a
    /// limit its SDK refused at the call, a CALL it could not read. Its
    /// text says what.
    sidecar_failed = 1,
    /// A sidecar's answer over a limit of the server's that a correct
    /// sidecar can reach (a page of many lines, over its event).
    answer_over_limit = 2,
    /// A sidecar's answer that breaks the protocol.
    answer_violation = 3,
    /// A prefetch query the handler declared failed (SQL the database
    /// refuses, a value over the cell limit, rows that do not fit).
    query_failed = 4,
    /// A handler's write failed; the transaction was rolled back.
    write_failed = 5,
    /// A Zig handle's writes or dispatches over a limit.
    handle_refused = 6,
    /// A Zig render's page larger than a response carries.
    page_too_large = 7,
    /// A committed handle's revocation or the log's marker could not
    /// be written.
    commit_failed = 8,
    /// The server lacks room now: the pending index, the large
    /// response buffers.
    no_room = 9,
    /// A handle dispatches a worker and the server has no log to
    /// record it in.
    no_log = 10,
    /// The CALL could not be sent.
    send_failed = 11,
    /// The sidecar's connection closed with the CALL unanswered.
    sidecar_closed = 12,
    /// The sidecar did not answer in time; its process was killed.
    time_limit = 13,
    /// A worker's run threw (class `threw`; before protocol 26, any
    /// failure it answered): its failure text is the worker's.
    worker_failed = 14,
    /// A worker's run returned a result over `worker_result_max`.
    /// Written by servers before protocol 16, which refuse such a
    /// RESULT as one that is not a worker's (`answer_violation`): kept,
    /// so that their records read as what they were.
    worker_result_too_large = 15,
    /// A worker's run asked more than `worker_queries_max` queries.
    worker_queries_too_many = 16,
    /// A worker's run passed its own timeout (`// timeout`).
    worker_deadline = 17,
    /// A worker's run was cut off: its sidecar process ended.
    worker_process_ended = 18,
    /// A dispatch found unresolved in the log at start: its run, if it
    /// had one, ended with the server that started it. It is not run
    /// again; its failure operation is submitted.
    worker_server_restarted = 19,
    /// A sidecar handle's answer refused (a status that is not `ok`)
    /// with writes or dispatches it did not keep (`keep: true`): none
    /// of them applied. The build refuses the handle that can answer
    /// it (`write_before_refusal`).
    refusal_unkept = 20,
    /// A sidecar handle's answer whose render's list holds a js or
    /// signals item, to a request whose answer cannot deliver one: a
    /// navigation of a page that does not use the browser's engine
    /// (protocol 19), such as a form or a link with no script, or
    /// another program, to a write: none of its writes applied. The
    /// engine's answers carry the whole list
    /// (`framework/server_answers.zig`). Its page says that it needs its
    /// script (`failure_page.Words.needs_script`).
    items_undeliverable = 21,
    /// A request that waited past `constants.request_deadline_ms` before
    /// its last CALL was sent: for a slot, a sidecar's handshake or the
    /// mutation turn. Nothing applied.
    request_deadline = 22,
    /// A sidecar handle's answer whose render's list places or removes
    /// an element (protocol 23: `page.html(markup, { append: ... })`,
    /// `page.remove(...)`), to a navigation of a page of the engine:
    /// its document is the page whole, and only a call's answer or a
    /// stream's event places or removes. None of its writes applied.
    items_unplaceable = 23,
    /// A prefetch's query for one row (`db.query`) found a second: the
    /// text names the query by its key, and its SQL. The handle was not
    /// called.
    query_several_rows = 24,
    /// A handle returned a status the build did not read in it: refused,
    /// none of it applied.
    status_unknown = 25,
    /// A handle a GET runs answered with writes, dispatches or a session
    /// change: refused, none of it applied.
    get_writes = 26,
    /// The sidecar answered with the failure flag, class `assertion`
    /// (protocol 26), for a phase or a worker's run: the SDK's `assert`
    /// was given false. Its text is where. On a server started with
    /// `--failures-on-page` it stops the server once it is recorded
    /// (`Server.assertion_stop`).
    sidecar_assertion = 27,
    /// The sidecar answered with the failure flag, class `limit`
    /// (protocol 26), for a phase or a worker's run: its SDK refused
    /// something at the call, a limit of the wire's. Its text names the
    /// limit.
    sidecar_limit = 28,
    /// The sidecar answered with the failure flag, class
    /// `call_unreadable` (protocol 26), for a phase or a worker's run:
    /// its SDK could not read the CALL, and ran no handler code. No
    /// correct server sends such a CALL to a correct SDK.
    sidecar_call_unreadable = 29,

    /// The cause of a failure the sidecar answered, by its class
    /// (`protocol.FailureClass`): a worker's run's (`worker`) or a
    /// phase's. A throw keeps the cause it had before protocol 26.
    pub fn of_class(class: protocol.FailureClass, worker: bool) Cause {
        return switch (class) {
            .threw => if (worker) .worker_failed else .sidecar_failed,
            .assertion => .sidecar_assertion,
            .limit => .sidecar_limit,
            .call_unreadable => .sidecar_call_unreadable,
        };
    }

    /// The class of a failure the sidecar answered (`of_class` read
    /// back), or null for any other cause. A record of a protocol before
    /// 26 has no class: its `sidecar_failed` or `worker_failed` is any
    /// failure (`protocol_version` says which it is).
    pub fn failure_class(cause: Cause) ?protocol.FailureClass {
        return switch (cause) {
            .sidecar_failed, .worker_failed => .threw,
            .sidecar_assertion => .assertion,
            .sidecar_limit => .limit,
            .sidecar_call_unreadable => .call_unreadable,
            else => null,
        };
    }

    /// A failure the sidecar answered, of any class: its text is the
    /// sidecar's own.
    pub fn answered_by_sidecar(cause: Cause) bool {
        return switch (cause) {
            .sidecar_failed,
            .worker_failed,
            .sidecar_assertion,
            .sidecar_limit,
            .sidecar_call_unreadable,
            => true,
            else => false,
        };
    }
};

/// Every cause's kind, in one place.
pub fn kind_of(cause: Cause) Kind {
    return switch (cause) {
        .sidecar_failed,
        .query_failed,
        .query_several_rows,
        .status_unknown,
        .get_writes,
        .write_failed,
        .worker_failed,
        .refusal_unkept,
        .sidecar_assertion,
        => .application,
        .answer_over_limit,
        .handle_refused,
        .page_too_large,
        .worker_result_too_large,
        .worker_queries_too_many,
        .worker_deadline,
        .items_undeliverable,
        .items_unplaceable,
        .sidecar_limit,
        => .limit,
        .answer_violation, .sidecar_call_unreadable => .protocol,
        .commit_failed,
        .no_room,
        .no_log,
        .send_failed,
        .sidecar_closed,
        .time_limit,
        .worker_process_ended,
        .worker_server_restarted,
        .request_deadline,
        => .infrastructure,
    };
}

/// What the operation was (`PipelineSlot.kind` in `server.zig`), or a
/// worker's run, which holds no slot.
pub const SlotKind = enum(u8) {
    request = 1,
    /// An operation the server submitted for a worker's run: the one
    /// the run named, or the worker's failure operation. Before
    /// protocol 16, a worker's completion handler: in either, a slot
    /// that ends a dispatch.
    submitted = 2,
    cron = 3,
    stream = 4,
    worker_run = 5,
};

/// Where it was: the server's stages (`server.CommitStage`) but `idle`,
/// numbered for the file. A worker's run has none: 0 in the file.
pub const Stage = enum(u8) {
    route = 1,
    prefetch = 2,
    handle = 3,
    handle_pending = 4,
    route_prefetch_pending = 5,
    execute_route_prefetch = 6,
    execute_writes = 7,
    render = 8,
};

/// What the user was told (`failure_page.Outcome`), numbered for the
/// file; or, for a call record, that the CALL was answered.
pub const Outcome = enum(u8) {
    nothing_applied = 1,
    failed = 2,
    saved_not_shown = 3,
    /// Not a failure: a call record (`Options.calls`). The sidecar
    /// answered the CALL, the server took the answer and went on with
    /// it: to the operation's next CALL, or to its commit. A record
    /// with this outcome has no cause (0 in the file) and no kind.
    answered = 4,
};

/// The file's first page.
pub const FileHeader = extern struct {
    /// Of the bytes after it.
    checksum: u128,
    magic: u64,
    format_version: u32,
    slot_count: u32,
    slot_size: u32,
    frame_max: u32,
    reserved: [4056]u8 = @splat(0),

    comptime {
        assert(@sizeOf(FileHeader) == header_size);
        assert(stdx.no_padding(FileHeader));
    }

    fn checksum_compute(header: *const FileHeader) u128 {
        const bytes = std.mem.asBytes(header);
        return checksum(bytes[@sizeOf(u128)..]);
    }
};

/// A slot's first page: what is known about one failure.
pub const SlotHeader = extern struct {
    /// Of the bytes after it in this header. It covers
    /// `checksum_frames`, so a header that checks names the frames.
    checksum: u128 = 0,
    /// Of the CALL frame followed by the answer, as the lengths below
    /// say.
    checksum_frames: u128 = 0,
    /// The operation's reference: on its page and in its log lines.
    reference: u128 = 0,
    /// The log entry of what was applied: its checksum, with
    /// `applied_op`.
    applied_checksum: u128 = 0,
    /// The code of the sidecar process that answered the CALL, as its
    /// READY said (`protocol.ReadyPayload.handlers_fingerprint`): replay
    /// compares it with its own process's to tell changed handlers from
    /// a handler that depends on what it was not given. 0 is unknown: no
    /// sidecar held the operation (a native handler's, one given up on
    /// before a sidecar was chosen), or a worker's run.
    handlers_fingerprint: u128 = 0,
    /// The record's number: the newest has the highest.
    sequence: u64 = 0,
    /// The operation's time (`PipelineSlot.now_ms`), in milliseconds
    /// since the Unix epoch.
    time_ms: i64 = 0,
    /// The log entry that holds what was applied when the writes were
    /// saved and the page not shown; 0 when nothing was applied, or
    /// the server has no log.
    applied_op: u64 = 0,
    /// A worker's run: its dispatch (the log entry and the index in
    /// it) and its attempt. Zero for anything else.
    dispatch_op: u64 = 0,
    dispatch_index: u32 = 0,
    attempt: u32 = 0,
    call_len: u32 = 0,
    answer_len: u32 = 0,
    /// The registry the operation's number belongs to
    /// (`protocol.registry_checksum`), and the protocol the frames are
    /// in.
    registry_checksum: u32 = 0,
    protocol_version: u16 = 0,
    /// The operation's wire value (`protocol.OperationValue`).
    operation: u16 = 0,
    failure_text_len: u16 = 0,
    slot_kind: u8 = 0,
    stage: u8 = 0,
    kind: u8 = 0,
    /// 0 for a call record (`Outcome.answered`).
    cause: u8 = 0,
    outcome: u8 = 0,
    /// The CALL the frames are, by its number in its operation, from 1:
    /// a request of two round trips, or one rerouted, has two. With the
    /// reference it names one CALL. 0 when no CALL was sent (a native
    /// handler's, a cron's whose CALL never went out, a worker's run).
    call_number: u8 = 0,
    /// The sidecar's text with the failure flag: why, in its words.
    failure_text: [protocol.failure_text_max]u8 = @splat(0),
    /// How long the CALL took (`Duration`): the server's ticks from the
    /// CALL being sent to its answer arriving, or to the server giving
    /// up on it. `call_tick_ms` is the length of a tick in milliseconds
    /// when the CALL was timed, so a reader needs no constant of the
    /// server's; 0 when no CALL was timed (none was sent: a native
    /// handler's, a cron's whose CALL never went out), and then
    /// `call_ticks` is 0 too.
    call_ticks: u32 = 0,
    call_tick_ms: u16 = 0,
    padding: [2922]u8 = @splat(0),

    comptime {
        assert(@sizeOf(SlotHeader) == header_size);
        assert(stdx.no_padding(SlotHeader));
        assert(@sizeOf(protocol.OperationValue) == @sizeOf(u16));
    }

    fn checksum_compute(header: *const SlotHeader) u128 {
        const bytes = std.mem.asBytes(header);
        return checksum(bytes[@sizeOf(u128)..]);
    }

    pub fn text(header: *const SlotHeader) []const u8 {
        assert(header.failure_text_len <= protocol.failure_text_max);
        return header.failure_text[0..header.failure_text_len];
    }

    /// How long its CALL took, or null when none was timed.
    pub fn duration(header: *const SlotHeader) ?Duration {
        if (header.call_tick_ms == 0) return null;
        return .{ .ticks = header.call_ticks, .tick_ms = header.call_tick_ms };
    }

    /// A call record, not a failure's.
    pub fn answered(header: *const SlotHeader) bool {
        return header.outcome == @intFromEnum(Outcome.answered);
    }
};

/// How long an operation's CALL took, in the server's ticks: from the
/// tick the CALL was sent in to the tick its answer arrived in, or the
/// tick the server gave up on it (a time limit, a sidecar that closed).
/// It is what the sidecar's process took to answer, as the server saw
/// it: the trip through shared memory, the wait for the process to
/// pick the CALL up, and the handlers' route, prefetch, handle and
/// render (or a worker's whole run) with whatever else that process did
/// meanwhile. It is not the handler's CPU time, and not the request's
/// time in the server (its queries, its commit, a wait for the mutation
/// turn or a slot are outside it).
///
/// Ticks, not the monotonic clock: the tick is the server's unit of
/// time, the one its time limits count in, so a CALL cut off by the
/// time limit records exactly that limit; it is the same in the
/// simulator as in production, so a simulation's records are the same
/// for its seed; and it costs no clock read, the tick that sent the
/// CALL being kept already (`PipelineSlot.pending_since`). Its
/// resolution is one tick (10 ms): an answer within the tick its CALL
/// was sent in is 0 ticks, under 10 ms; N ticks is between N - 1 and
/// N + 1 ticks of real time, as the CALL was sent and its answer taken
/// somewhere within their ticks.
pub const Duration = struct {
    ticks: u32,
    /// The length of a tick (`constants.tick_ms`).
    tick_ms: u16,

    /// Approximately, in milliseconds: ticks times their length.
    pub fn ms(duration: Duration) u64 {
        assert(duration.tick_ms > 0);
        return @as(u64, duration.ticks) * duration.tick_ms;
    }

    /// As people read it: `under 10 ms` for no tick, `about 30 ms (3
    /// ticks)` otherwise. At most `text_max` bytes.
    pub fn write(duration: Duration, out: anytype) !void {
        assert(duration.tick_ms > 0);
        if (duration.ticks == 0) return out.print("under {d} ms", .{duration.tick_ms});
        try out.print("about {d} ms ({d} tick{s})", .{
            duration.ms(),
            duration.ticks,
            if (duration.ticks == 1) "" else "s",
        });
    }

    /// `about ` and 15 digits of milliseconds (a u32 of ticks times a
    /// u16), ` ms (`, 10 digits of ticks, ` ticks)`.
    pub const text_max = "about ".len + 15 + " ms (".len + 10 + " ticks)".len;
};

/// One failure, or one CALL answered, as the server gives it.
pub const Record = struct {
    reference: u128,
    time_ms: i64,
    slot_kind: SlotKind,
    operation: protocol.OperationValue,
    /// Null for a worker's run. For a call record, the stage its CALL
    /// waited in: `route_prefetch_pending` or `handle_pending`.
    stage: ?Stage,
    /// Null for a call record, and only for one (`Outcome.answered`).
    cause: ?Cause,
    outcome: Outcome,
    /// `SlotHeader.call_number`.
    call_number: u8 = 0,
    /// `SlotHeader.handlers_fingerprint`: the channel's, 0 for none.
    handlers_fingerprint: u128 = 0,
    /// `SlotHeader.call_ticks`: null when no CALL was sent.
    call_duration: ?Duration = null,
    applied_op: u64 = 0,
    applied_checksum: u128 = 0,
    dispatch_op: u64 = 0,
    dispatch_index: u32 = 0,
    attempt: u32 = 0,
    failure_text: []const u8 = "",
    /// Kept only when the writer keeps inputs.
    call: []const u8 = "",
    answer: []const u8 = "",
};

/// Where records go: the file, or, for tests, its bytes in memory (as
/// many as its logical size), written as the file would be.
pub const Target = union(enum) {
    file: std.posix.fd_t,
    memory: []u8,
};

pub const Options = struct {
    slot_count: u32,
    /// Keep the CALL and answer frames (`--failures-inputs`).
    inputs: bool,
    /// Keep a record of every CALL answered, not only of failures
    /// (`--failures-calls`). Needs `inputs`: a call record is its
    /// frames.
    calls: bool,
    /// The registry of the operations the server records
    /// (`protocol.registry_checksum`).
    registry_checksum: u32,
};

/// What became of a record given to `Writer.write`.
pub const Written = enum { written, dropped, unwritten };

/// The logical size of a file of `slot_count` slots.
pub fn file_size(slot_count: u32) u64 {
    assert(slot_count > 0);
    assert(slot_count <= slots_max);
    return header_size + @as(u64, slot_count) * slot_size;
}

fn slot_offset(slot_count: u32, index: u32) u64 {
    assert(index < slot_count);
    return header_size + @as(u64, index) * slot_size;
}

pub const Writer = struct {
    target: Target,
    slot_count: u32,
    inputs: bool,
    calls: bool,
    registry_checksum: u32,
    /// The file's whole size is reserved on the disk (`open`): a record
    /// cannot fail for want of room. False with call records kept, in
    /// memory, and when the reservation could not be made.
    reserved: bool,
    /// The next record's number: one past the highest found at start.
    sequence_next: u64,
    /// Records written or tried in this tick, and dropped in it.
    tick_records: u32 = 0,
    tick_dropped: u32 = 0,
    /// Since start.
    written: u64 = 0,
    dropped: u64 = 0,
    unwritten: u64 = 0,
    /// A write that failed is logged once per start.
    unwritten_logged: bool = false,

    /// Open the file at `path`, making it if it is not there. A file
    /// whose header is not this format with these slots is moved aside
    /// (`aside_suffix`), never deleted, and a new one is made. The file
    /// is scanned once, for the newest record.
    ///
    /// `error.FailuresUnusable`: the path cannot be opened or made (a
    /// directory the server cannot write), or names something that is
    /// not a regular file: the operator's mistake, said at once, and
    /// the caller does not start. `error.FailuresNoSpace`: the disk is
    /// full, or the user's quota spent, while the file's header was
    /// written: the caller starts without a record (as a write that
    /// fails later is counted and the server keeps running), and the
    /// next start moves the unfinished file aside.
    ///
    /// Without call records (production), the file's whole size is then
    /// reserved on the disk (`space_reserve`), a file of before included
    /// (the reservation keeps what it holds). A disk without the room, or
    /// a file system that cannot reserve, is said in one warning and the
    /// server runs with the file as it is, sparse: the rule above, a full
    /// disk does not stop a start. The file is not written through its
    /// length to force the room: that is a write of up to 8.1 GiB at
    /// every start on such a file system, for room the warning names.
    pub fn open(
        path: [:0]const u8,
        options: Options,
    ) error{ FailuresUnusable, FailuresNoSpace }!Writer {
        return open_reserving(path, options, space_reserve);
    }

    /// `open`, with the reservation given: tests give one that fails.
    fn open_reserving(
        path: [:0]const u8,
        options: Options,
        comptime reserve: fn (std.posix.fd_t, u64) ReserveError!void,
    ) error{ FailuresUnusable, FailuresNoSpace }!Writer {
        assert(path.len > 0);
        assert(options.slot_count > 0);
        assert(options.slot_count <= slots_max);
        if (options.calls) assert(options.inputs);
        const fd = file_open(path, options) catch |err| switch (err) {
            error.NoSpaceLeft, error.DiskQuota => {
                log.warn("{s}: no room on the disk for the failure record's header " ++
                    "({}): the server runs without one", .{ path, err });
                return error.FailuresNoSpace;
            },
            else => {
                log.err("{s}: the failure record cannot be opened ({})", .{ path, err });
                return error.FailuresUnusable;
            },
        };
        // Development (call records, `tiger-web dev`): left sparse. Its
        // ring is 4,096 slots, 2.0 GiB of logical size, against about 144
        // MiB a session writes (`slots_development`), on a developer's
        // machine whose disk may be scarce. Whether a failure's record
        // is lost to a full disk there is the developer's trade on their
        // own machine, not a production server's.
        const reserved = if (options.calls) false else reserved: {
            reserve(fd, file_size(options.slot_count)) catch |err| switch (err) {
                error.NoSpaceLeft,
                error.DiskQuota,
                error.OperationNotSupported,
                error.SystemOutdated,
                => {
                    log.mark.warn("{s}: the failure record's {d} bytes could not be " ++
                        "reserved on the disk ({}): the server runs with the file as it " ++
                        "is, and records may be lost when the disk fills", .{
                        path,
                        file_size(options.slot_count),
                        err,
                    });
                    break :reserved false;
                },
                else => {
                    std.posix.close(fd);
                    log.err("{s}: the failure record cannot be reserved ({})", .{ path, err });
                    return error.FailuresUnusable;
                },
            };
            break :reserved true;
        };
        if (options.calls) assert(!reserved);
        var writer = Writer{
            .target = .{ .file = fd },
            .slot_count = options.slot_count,
            .inputs = options.inputs,
            .calls = options.calls,
            .registry_checksum = options.registry_checksum,
            .reserved = reserved,
            .sequence_next = 0,
        };
        writer.sequence_next = sequence_scan(writer.target, writer.slot_count);
        log.info("{s}: {d} slots, inputs {s}, calls {s}, {s}, next record {d}", .{
            path,
            writer.slot_count,
            if (writer.inputs) "kept" else "not kept",
            if (writer.calls) "kept" else "not kept",
            if (writer.reserved) "reserved" else "sparse",
            writer.sequence_next,
        });
        return writer;
    }

    /// For tests: the file's bytes in `memory`, all zero, as many as
    /// its logical size.
    pub fn init_memory(memory: []u8, options: Options) Writer {
        assert(memory.len == file_size(options.slot_count));
        assert(stdx.zeroed(memory));
        if (options.calls) assert(options.inputs);
        const header = file_header(options.slot_count);
        stdx.copy_disjoint(.exact, u8, memory[0..header_size], std.mem.asBytes(&header));
        return .{
            .target = .{ .memory = memory },
            .slot_count = options.slot_count,
            .inputs = options.inputs,
            .calls = options.calls,
            .registry_checksum = options.registry_checksum,
            .reserved = false,
            .sequence_next = 0,
        };
    }

    pub fn deinit(writer: *Writer) void {
        switch (writer.target) {
            .file => |fd| std.posix.close(fd),
            .memory => {},
        }
        writer.* = undefined;
    }

    /// Write one record into the next slot, unless this tick has had
    /// its `failure_records_per_tick_max`. Never fails the caller.
    pub fn write(writer: *Writer, record: *const Record) Written {
        assert(record.reference != 0);
        assert(record.time_ms > 0);
        assert(record.failure_text.len <= protocol.failure_text_max);
        assert(record.call.len <= protocol.frame_max);
        assert(record.answer.len <= protocol.frame_max);
        if (record.outcome != .saved_not_shown and record.outcome != .answered) {
            assert(record.applied_op == 0);
        }
        // Pair: a call record, and only one, has no cause; it is kept
        // only when asked for, has its CALL, and no failure text.
        assert((record.cause == null) == (record.outcome == .answered));
        if (record.outcome == .answered) {
            assert(writer.calls);
            assert(record.call_number > 0);
            assert(record.failure_text.len == 0);
            assert(record.stage == .handle_pending or record.stage == .route_prefetch_pending);
        }
        // Pair: only a worker's run is outside the pipeline's stages,
        // and only a run or a submitted operation names a dispatch.
        assert((record.stage == null) == (record.slot_kind == .worker_run));
        if (record.slot_kind == .worker_run) assert(record.call_number == 0);
        // Pair: only a CALL a sidecar answered names the code that did.
        if (record.call_number == 0) assert(record.handlers_fingerprint == 0);
        // Pair: a CALL sent is timed, and nothing else is: every CALL a
        // slot sent (`call_number`), and a worker's run, whose CALL is
        // in the workers' memory.
        const timed = record.call_number > 0 or record.slot_kind == .worker_run;
        assert((record.call_duration != null) == timed);
        if (record.call_duration) |duration| assert(duration.tick_ms > 0);
        if (record.slot_kind == .worker_run) assert(record.dispatch_op > 0);
        if (record.dispatch_op == 0) assert(record.attempt == 0);
        assert(writer.tick_records <= failure_records_per_tick_max);
        if (writer.tick_records == failure_records_per_tick_max) {
            writer.tick_dropped += 1;
            writer.dropped += 1;
            return .dropped;
        }
        writer.tick_records += 1;

        // Inputs are the users' data: not kept unless asked for.
        const call = if (writer.inputs) record.call else "";
        const answer = if (writer.inputs) record.answer else "";
        var header = writer.header_build(record, call, answer);
        const index: u32 = @intCast(header.sequence % writer.slot_count);
        writer.sequence_next += 1;
        const offset = slot_offset(writer.slot_count, index);
        switch (writer.target) {
            .memory => |memory| {
                const target = memory[offset..][0 .. header_size + call.len + answer.len];
                stdx.copy_disjoint(.inexact, u8, target, std.mem.asBytes(&header));
                stdx.copy_disjoint(.inexact, u8, target[header_size..], call);
                stdx.copy_disjoint(.exact, u8, target[header_size + call.len ..], answer);
            },
            .file => |fd| {
                const parts = [_]std.posix.iovec_const{
                    .{ .base = std.mem.asBytes(&header), .len = header_size },
                    .{ .base = call.ptr, .len = call.len },
                    .{ .base = answer.ptr, .len = answer.len },
                };
                pwritev_all(fd, &parts, offset) catch |err| {
                    writer.unwritten += 1;
                    if (!writer.unwritten_logged) {
                        writer.unwritten_logged = true;
                        log.mark.warn("ref={x:0>32}: a failure record could not be written " ++
                            "({}); records that cannot be written are counted, and this is " ++
                            "said once until the server is started again", .{
                            record.reference,
                            err,
                        });
                    }
                    return .unwritten;
                };
            },
        }
        writer.written += 1;
        return .written;
    }

    fn header_build(
        writer: *const Writer,
        record: *const Record,
        call: []const u8,
        answer: []const u8,
    ) SlotHeader {
        var header = SlotHeader{
            .reference = record.reference,
            .applied_checksum = record.applied_checksum,
            .handlers_fingerprint = record.handlers_fingerprint,
            .sequence = writer.sequence_next,
            .time_ms = record.time_ms,
            .applied_op = record.applied_op,
            .dispatch_op = record.dispatch_op,
            .dispatch_index = record.dispatch_index,
            .attempt = record.attempt,
            .call_len = @intCast(call.len),
            .answer_len = @intCast(answer.len),
            .registry_checksum = writer.registry_checksum,
            .protocol_version = protocol.protocol_version,
            .operation = record.operation,
            .failure_text_len = @intCast(record.failure_text.len),
            .slot_kind = @intFromEnum(record.slot_kind),
            .stage = if (record.stage) |stage| @intFromEnum(stage) else 0,
            .kind = if (record.cause) |cause| @intFromEnum(kind_of(cause)) else 0,
            .cause = if (record.cause) |cause| @intFromEnum(cause) else 0,
            .outcome = @intFromEnum(record.outcome),
            .call_number = record.call_number,
            .call_ticks = if (record.call_duration) |duration| duration.ticks else 0,
            .call_tick_ms = if (record.call_duration) |duration| duration.tick_ms else 0,
        };
        stdx.copy_disjoint(
            .inexact,
            u8,
            &header.failure_text,
            record.failure_text,
        );
        var stream = ChecksumStream.init();
        stream.add(call);
        stream.add(answer);
        header.checksum_frames = stream.finish();
        header.checksum = header.checksum_compute();
        assert(header.checksum != 0);
        return header;
    }

    /// End a tick: the records dropped in it, said in one line.
    pub fn tick(writer: *Writer) u32 {
        assert(writer.tick_records <= failure_records_per_tick_max);
        if (writer.tick_dropped > 0) assert(writer.tick_records == failure_records_per_tick_max);
        const dropped = writer.tick_dropped;
        if (dropped > 0) {
            log.mark.warn("failure records: {d} dropped in one tick, past the {d} a tick " ++
                "writes; {d} dropped since start", .{
                dropped,
                failure_records_per_tick_max,
                writer.dropped,
            });
        }
        writer.tick_records = 0;
        writer.tick_dropped = 0;
        return dropped;
    }
};

fn file_header(slot_count: u32) FileHeader {
    var header = FileHeader{
        .checksum = 0,
        .magic = magic,
        .format_version = format_version,
        .slot_count = slot_count,
        .slot_size = slot_size,
        .frame_max = protocol.frame_max,
    };
    header.checksum = header.checksum_compute();
    return header;
}

/// What follows the file's path in the name it is moved aside to: then
/// its size and a checksum of its first page, so that moving the same
/// file aside again names the same file, and another never replaces it
/// (the write-ahead log's naming, `wal.aside_suffix`).
pub const aside_suffix = ".aside-";

fn file_open(path: [:0]const u8, options: Options) !std.posix.fd_t {
    // Read and written by the server only: with inputs, it holds users'
    // data.
    const flags: std.posix.O = .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true };
    const fd = try std.posix.open(path, flags, 0o600);
    errdefer std.posix.close(fd);

    const stat = try std.posix.fstat(fd);
    if (!std.posix.S.ISREG(stat.mode)) return error.NotRegularFile;
    const size: u64 = @intCast(stat.size);
    if (size > 0) {
        var found: FileHeader = undefined;
        const read = try std.posix.pread(fd, std.mem.asBytes(&found), 0);
        const expected = file_header(options.slot_count);
        if (read == header_size and stdx.equal_bytes(FileHeader, &found, &expected)) {
            // A file cut short is made whole again: its holes are slots
            // never written.
            if (size < file_size(options.slot_count)) {
                try std.posix.ftruncate(fd, file_size(options.slot_count));
            }
            return fd;
        }
        try aside_move(path, fd, size, std.mem.asBytes(&found)[0..read]);
        std.posix.close(fd);
        return file_create(path, options.slot_count);
    }
    try file_init(fd, options.slot_count);
    return fd;
}

fn file_create(path: [:0]const u8, slot_count: u32) !std.posix.fd_t {
    const flags: std.posix.O = .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true };
    const fd = try std.posix.open(path, flags, 0o600);
    errdefer std.posix.close(fd);
    try file_init(fd, slot_count);
    return fd;
}

fn file_init(fd: std.posix.fd_t, slot_count: u32) !void {
    const header = file_header(slot_count);
    const parts = [_]std.posix.iovec_const{
        .{ .base = std.mem.asBytes(&header), .len = header_size },
    };
    try pwritev_all(fd, &parts, 0);
    try std.posix.ftruncate(fd, file_size(slot_count));
}

const ReserveError = error{
    FileDescriptorInvalid,
    FileTooBig,
    ArgumentsInvalid,
    InputOutput,
    NoDevice,
    NoSpaceLeft,
    DiskQuota,
    SystemOutdated,
    OperationNotSupported,
    PermissionDenied,
    Unseekable,
    FileBusy,
    Unexpected,
};

/// Reserve `size` bytes of disk for the file from its start. TigerBeetle's
/// `fs_allocate` (`src/io/linux.zig`), which it calls when it formats its
/// data file; copied, as it is private to TigerBeetle's IO there (and in
/// our copy of it, `io/linux.zig`). Mode 0: blocks are allocated where
/// the file has none, read as zeros, and what the file holds is kept, so
/// a sparse file of before is reserved with its records whole; the size
/// does not change, `file_init` having set it.
///
/// Ours, not TigerBeetle's: `DQUOT`, a spent quota, which TigerBeetle's
/// leaves to `unexpected_errno`: a server under a quota is told what it
/// is told for a full disk. Not TigerBeetle's fallback either: on a file
/// system without `fallocate` TigerBeetle writes the last sector, which
/// sets the size (done here already) and reserves nothing else; the
/// caller says the file is not reserved instead (`Writer.open`). Linux
/// only: macOS is not worked on (owner, 2026-12-10), and is told it has
/// no reservation (`io/darwin.zig`'s `F_PREALLOCATE` is the way there).
fn space_reserve(fd: std.posix.fd_t, size: u64) ReserveError!void {
    assert(fd >= 0);
    assert(size > header_size);
    if (builtin.os.tag != .linux) return error.OperationNotSupported;

    const mode: i32 = 0;
    const offset: i64 = 0;
    const length: i64 = @intCast(size);

    while (true) {
        const rc = std.os.linux.fallocate(fd, mode, offset, length);
        switch (std.os.linux.E.init(rc)) {
            .SUCCESS => return,
            .BADF => return error.FileDescriptorInvalid,
            .FBIG => return error.FileTooBig,
            .INTR => continue,
            .INVAL => return error.ArgumentsInvalid,
            .IO => return error.InputOutput,
            .NODEV => return error.NoDevice,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            .NOSYS => return error.SystemOutdated,
            .OPNOTSUPP => return error.OperationNotSupported,
            .PERM => return error.PermissionDenied,
            .SPIPE => return error.Unseekable,
            .TXTBSY => return error.FileBusy,
            else => |errno| return stdx.unexpected_errno("space_reserve", errno),
        }
    }
}

/// Move a file that is not this format with these slots out of the way.
fn aside_move(path: [:0]const u8, fd: std.posix.fd_t, size: u64, head: []const u8) !void {
    assert(size > 0);
    assert(fd >= 0);
    var aside_buf: [std.fs.max_path_bytes]u8 = undefined;
    const aside = try std.fmt.bufPrintZ(&aside_buf, "{s}" ++ aside_suffix ++ "{d}-{x:0>32}", .{
        path,
        size,
        checksum(head),
    });
    try std.posix.rename(path, aside);
    log.mark.warn("{s}: not a failure record of this format with these slots; moved to {s}, " ++
        "and a new one begun", .{ path, aside });
}

/// The number the next record takes: one past the highest a slot holds
/// whose header checks, or 0 for none. Reads every slot's header once.
fn sequence_scan(source: Target, slot_count: u32) u64 {
    assert(slot_count > 0);
    var sequence_max: ?u64 = null;
    var header: SlotHeader = undefined;
    for (0..slot_count) |index| {
        switch (slot_header_read(source, slot_count, @intCast(index), &header)) {
            .empty, .torn => {},
            .valid => {
                // Pair: `slot_header_read` checked that the slot is the
                // one `write` puts record `sequence` in.
                assert(header.sequence % slot_count == index);
                sequence_max = @max(sequence_max orelse 0, header.sequence);
            },
        }
    }
    return if (sequence_max) |sequence| sequence + 1 else 0;
}

fn pwritev_all(fd: std.posix.fd_t, parts: []const std.posix.iovec_const, offset: u64) !void {
    assert(parts.len > 0);
    var total: u64 = 0;
    for (parts) |part| total += part.len;
    // One write in the common case; a short one is continued where it
    // stopped. Each pass writes at least one byte, or fails.
    var done: u64 = 0;
    var part_buf: [3]std.posix.iovec_const = undefined;
    assert(parts.len <= part_buf.len);
    while (done < total) {
        var skip = done;
        var count: usize = 0;
        for (parts) |part| {
            if (skip >= part.len) {
                skip -= part.len;
                continue;
            }
            part_buf[count] = .{ .base = part.base + skip, .len = part.len - skip };
            skip = 0;
            count += 1;
        }
        const written = try std.posix.pwritev(fd, part_buf[0..count], offset + done);
        if (written == 0) return error.WroteNothing;
        done += written;
    }
    assert(done == total);
}

// =====================================================================
// Reading: for tools and tests.
// =====================================================================

/// What a slot holds.
pub const SlotRead = enum {
    /// Never written.
    empty,
    /// Its header does not check: a torn write, or damage.
    torn,
    valid,
};

fn bytes_read(source: Target, buffer: []u8, offset: u64) bool {
    switch (source) {
        .memory => |memory| {
            if (offset + buffer.len > memory.len) return false;
            stdx.copy_disjoint(.exact, u8, buffer, memory[offset..][0..buffer.len]);
            return true;
        },
        .file => |fd| {
            const read = std.posix.pread(fd, buffer, offset) catch return false;
            return read == buffer.len;
        },
    }
}

/// The file's header, when it is one of this format.
pub fn file_header_read(source: Target) ?FileHeader {
    var header: FileHeader = undefined;
    if (!bytes_read(source, std.mem.asBytes(&header), 0)) return null;
    if (header.magic != magic) return null;
    if (header.format_version != format_version) return null;
    if (header.checksum != header.checksum_compute()) return null;
    if (header.slot_count == 0 or header.slot_count > slots_max) return null;
    if (header.slot_size != slot_size) return null;
    return header;
}

/// Read slot `index`'s header into `header`.
pub fn slot_header_read(
    source: Target,
    slot_count: u32,
    index: u32,
    header: *SlotHeader,
) SlotRead {
    if (!bytes_read(source, std.mem.asBytes(header), slot_offset(slot_count, index))) {
        return .torn;
    }
    if (header.checksum == 0 and stdx.zeroed(std.mem.asBytes(header))) return .empty;
    if (header.checksum != header.checksum_compute()) return .torn;
    if (header.failure_text_len > protocol.failure_text_max) return .torn;
    if (header.call_len > protocol.frame_max) return .torn;
    if (header.answer_len > protocol.frame_max) return .torn;
    // Pair: an untimed CALL has no ticks (`header_build`).
    if (header.call_tick_ms == 0 and header.call_ticks != 0) return .torn;
    // A header that checks in a slot its number does not name was
    // copied there: not a record this file's writer put in that slot.
    if (header.sequence % slot_count != index) return .torn;
    return .valid;
}

/// Read the frames of a slot whose header checked into `frames`: the
/// CALL, then the answer. False when they do not match the header's
/// checksum (a write torn in the frames).
pub fn slot_frames_read(
    source: Target,
    slot_count: u32,
    index: u32,
    header: *const SlotHeader,
    frames: *[frames_size]u8,
) bool {
    const len = header.call_len + header.answer_len;
    assert(len <= frames_size);
    const offset = slot_offset(slot_count, index) + header_size;
    if (!bytes_read(source, frames[0..len], offset)) return false;
    return checksum(frames[0..len]) == header.checksum_frames;
}

/// The slot that holds the newest record with this reference.
pub fn find(source: Target, slot_count: u32, reference: u128, header: *SlotHeader) ?u32 {
    assert(reference != 0);
    var found: ?u32 = null;
    var sequence_found: u64 = 0;
    for (0..slot_count) |index| {
        if (slot_header_read(source, slot_count, @intCast(index), header) != .valid) continue;
        if (header.reference != reference) continue;
        if (found == null or header.sequence > sequence_found) {
            found = @intCast(index);
            sequence_found = header.sequence;
        }
    }
    const index = found orelse return null;
    assert(slot_header_read(source, slot_count, index, header) == .valid);
    return index;
}

/// The slot that holds the newest record of this cause, or null: what
/// `tiger-web dev` reads when its server stopped at an assertion
/// (`assertion_stop_exit_code`).
pub fn newest_of_cause(source: Target, slot_count: u32, cause: Cause, header: *SlotHeader) ?u32 {
    var found: ?u32 = null;
    var sequence_found: u64 = 0;
    for (0..slot_count) |index| {
        if (slot_header_read(source, slot_count, @intCast(index), header) != .valid) continue;
        if (header.cause != @intFromEnum(cause)) continue;
        if (found == null or header.sequence > sequence_found) {
            found = @intCast(index);
            sequence_found = header.sequence;
        }
    }
    const index = found orelse return null;
    assert(slot_header_read(source, slot_count, index, header) == .valid);
    return index;
}

/// A record found in the file: its slot and its number.
pub const Found = struct {
    index: u32,
    sequence: u64,

    fn older(_: void, a: Found, b: Found) bool {
        return a.sequence < b.sequence;
    }
};

/// The records of this reference, oldest first, in `found`: a request
/// of two round trips has a record per CALL. Its headers are read
/// once: a reader beside a running server reads each again and checks
/// its number before trusting it.
pub fn find_all(source: Target, slot_count: u32, reference: u128, found: []Found) []Found {
    assert(reference != 0);
    assert(found.len >= slot_count);
    var header: SlotHeader = undefined;
    var count: u32 = 0;
    for (0..slot_count) |index| {
        if (slot_header_read(source, slot_count, @intCast(index), &header) != .valid) continue;
        if (header.reference != reference) continue;
        found[count] = .{ .index = @intCast(index), .sequence = header.sequence };
        count += 1;
    }
    std.mem.sort(Found, found[0..count], {}, Found.older);
    return found[0..count];
}

// =====================================================================
// Copying: a record kept apart from the ring (`tiger-web failures
// --export`), in a file of the same format.
// =====================================================================

/// Make a new file of `slot_count` slots at `path` for records copied
/// from another (`record_copy`). A file already there is refused, never
/// replaced: it may be the ring itself, or a copy kept on purpose. Mode
/// 0600, as the server's: a copy holds what its records hold.
pub fn file_create_new(path: [:0]const u8, slot_count: u32) !std.posix.fd_t {
    assert(path.len > 0);
    assert(slot_count > 0);
    assert(slot_count <= slots_max);
    return file_create(path, slot_count);
}

/// Write a record read from another file into slot `index` of
/// `target`, as record number `index`. Its header is copied as it was,
/// the protocol version and registry it was recorded in included (a
/// writer would stamp its own); only its number changes, and the
/// header's checksum with it. Its frames are copied as they were, so
/// their checksum still holds.
pub fn record_copy(
    target: Target,
    slot_count: u32,
    index: u32,
    header: *const SlotHeader,
    frames: []const u8,
) !void {
    assert(index < slot_count);
    assert(header.checksum == header.checksum_compute());
    assert(frames.len == header.call_len + header.answer_len);
    assert(frames.len <= frames_size);
    if (frames.len > 0) assert(checksum(frames) == header.checksum_frames);
    var copy = header.*;
    copy.sequence = index;
    copy.checksum = copy.checksum_compute();
    assert(copy.checksum != 0);
    const offset = slot_offset(slot_count, index);
    switch (target) {
        .memory => |memory| {
            const slot = memory[offset..][0 .. header_size + frames.len];
            stdx.copy_disjoint(.inexact, u8, slot, std.mem.asBytes(&copy));
            stdx.copy_disjoint(.exact, u8, slot[header_size..], frames);
        },
        .file => |fd| {
            const parts = [_]std.posix.iovec_const{
                .{ .base = std.mem.asBytes(&copy), .len = header_size },
                .{ .base = frames.ptr, .len = frames.len },
            };
            try pwritev_all(fd, &parts, offset);
        },
    }
}

/// How many slots hold a record that checks.
pub fn count_valid(source: Target, slot_count: u32) u32 {
    var header: SlotHeader = undefined;
    var count: u32 = 0;
    for (0..slot_count) |index| {
        if (slot_header_read(source, slot_count, @intCast(index), &header) == .valid) count += 1;
    }
    return count;
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

const test_registry: u32 = 0x5eed_0001;

fn test_record(reference: u128) Record {
    return .{
        .reference = reference,
        .time_ms = 1_765_000_000_000,
        .slot_kind = .request,
        .operation = 7,
        .stage = .handle_pending,
        .cause = .sidecar_failed,
        .outcome = .failed,
        .failure_text = "[handle] .create_order: boom",
        .call = "CALL-bytes",
        .answer = "ANSWER-bytes",
    };
}

fn test_memory(slot_count: u32) ![]u8 {
    const memory = try testing.allocator.alloc(u8, file_size(slot_count));
    @memset(memory, 0);
    return memory;
}

test "failure record: a record round-trips, with its frames and without" {
    const frames = try testing.allocator.create([frames_size]u8);
    defer testing.allocator.destroy(frames);

    for ([_]bool{ true, false }) |inputs| {
        const memory = try test_memory(4);
        defer testing.allocator.free(memory);

        var writer = Writer.init_memory(memory, .{
            .slot_count = 4,
            .inputs = inputs,
            .calls = false,
            .registry_checksum = test_registry,
        });
        const record = test_record(0xabc);
        try testing.expectEqual(Written.written, writer.write(&record));

        const source = writer.target;
        try testing.expect(file_header_read(source) != null);
        var header: SlotHeader = undefined;
        const index = find(source, 4, 0xabc, &header).?;
        try testing.expectEqual(@as(u32, 0), index);
        try testing.expectEqual(@as(u64, 0), header.sequence);
        try testing.expectEqual(record.time_ms, header.time_ms);
        try testing.expectEqual(@as(u16, 7), header.operation);
        try testing.expectEqual(@intFromEnum(Kind.application), header.kind);
        try testing.expectEqual(@intFromEnum(Cause.sidecar_failed), header.cause);
        try testing.expectEqual(@intFromEnum(Outcome.failed), header.outcome);
        try testing.expectEqual(@intFromEnum(Stage.handle_pending), header.stage);
        try testing.expectEqual(test_registry, header.registry_checksum);
        try testing.expectEqual(protocol.protocol_version, header.protocol_version);
        try testing.expectEqualStrings(record.failure_text, header.text());
        try testing.expect(slot_frames_read(source, 4, index, &header, frames));
        if (inputs) {
            try testing.expectEqual(@as(u32, @intCast(record.call.len)), header.call_len);
            try testing.expectEqual(@as(u32, @intCast(record.answer.len)), header.answer_len);
            const call_len = header.call_len;
            try testing.expectEqualStrings(record.call, frames[0..call_len]);
            try testing.expectEqualStrings(
                record.answer,
                frames[call_len..][0..header.answer_len],
            );
        } else {
            try testing.expectEqual(@as(u32, 0), header.call_len);
            try testing.expectEqual(@as(u32, 0), header.answer_len);
            // Nothing of the inputs is in the file.
            try testing.expect(std.mem.indexOf(u8, memory, record.call) == null);
            try testing.expect(std.mem.indexOf(u8, memory, record.answer) == null);
        }
    }
}

test "failure record: call records, a CALL each, found together under their reference" {
    const memory = try test_memory(4);
    defer testing.allocator.free(memory);

    var writer = Writer.init_memory(memory, .{
        .slot_count = 4,
        .inputs = true,
        .calls = true,
        .registry_checksum = test_registry,
    });
    // A request of two round trips: its route trip answered, then its
    // handle trip, committed in log entry 9.
    var route_trip = test_record(0xabc);
    route_trip.stage = .route_prefetch_pending;
    route_trip.cause = null;
    route_trip.outcome = .answered;
    route_trip.call_number = 1;
    route_trip.failure_text = "";
    route_trip.handlers_fingerprint = 0xc0de_0001;
    route_trip.call_duration = .{ .ticks = 3, .tick_ms = 10 };
    var handle_trip = route_trip;
    handle_trip.stage = .handle_pending;
    handle_trip.call_number = 2;
    handle_trip.applied_op = 9;
    handle_trip.call = "CALL-2";
    try testing.expectEqual(Written.written, writer.write(&test_record(0xdef)));
    try testing.expectEqual(Written.written, writer.write(&route_trip));
    try testing.expectEqual(Written.written, writer.write(&handle_trip));

    var found_buffer: [4]Found = undefined;
    const found = find_all(writer.target, 4, 0xabc, &found_buffer);
    try testing.expectEqual(@as(usize, 2), found.len);
    var header: SlotHeader = undefined;
    for (found, [_]u8{ 1, 2 }) |record, call_number| {
        try testing.expectEqual(
            SlotRead.valid,
            slot_header_read(writer.target, 4, record.index, &header),
        );
        try testing.expect(header.answered());
        try testing.expectEqual(call_number, header.call_number);
        try testing.expectEqual(@as(u8, 0), header.cause);
        try testing.expectEqual(@as(u8, 0), header.kind);
        try testing.expectEqual(@as(u64, if (call_number == 2) 9 else 0), header.applied_op);
        try testing.expectEqual(@as(u128, 0xc0de_0001), header.handlers_fingerprint);
        try testing.expectEqual(@as(?Duration, .{ .ticks = 3, .tick_ms = 10 }), header.duration());
    }
    // A failure with no CALL sent names no code.
    try testing.expectEqual(@as(?u32, 0), find(writer.target, 4, 0xdef, &header));
    try testing.expectEqual(@as(u128, 0), header.handlers_fingerprint);
    // Nor is anything timed.
    try testing.expectEqual(@as(?Duration, null), header.duration());
    try testing.expectEqual(@as(u32, 0), header.call_ticks);
    try testing.expectEqual(@as(usize, 1), find_all(writer.target, 4, 0xdef, &found_buffer).len);
    // The newest of the reference is its last CALL.
    try testing.expectEqual(found[1].index, find(writer.target, 4, 0xabc, &header).?);
}

test "failure record: records copied to a file of their own read back as they were" {
    const ring = try test_memory(4);
    defer testing.allocator.free(ring);

    var writer = Writer.init_memory(ring, .{
        .slot_count = 4,
        .inputs = true,
        .calls = true,
        .registry_checksum = test_registry,
    });
    // Round the ring, so the reference's records are numbered 5 and 6:
    // both odd, so in a copy of two slots they would share one by their
    // numbers.
    for (0..5) |index| _ = writer.write(&test_record(0x100 + index));
    _ = writer.tick();
    var route_trip = test_record(0xabc);
    route_trip.stage = .route_prefetch_pending;
    route_trip.cause = null;
    route_trip.outcome = .answered;
    route_trip.call_number = 1;
    route_trip.failure_text = "";
    route_trip.call_duration = .{ .ticks = 0, .tick_ms = 10 };
    var handle_trip = test_record(0xabc);
    handle_trip.call_number = 2;
    handle_trip.call_duration = .{ .ticks = 500, .tick_ms = 10 };
    handle_trip.call = "CALL-2";
    _ = writer.write(&route_trip);
    _ = writer.write(&handle_trip);

    var found_buffer: [4]Found = undefined;
    const found = find_all(writer.target, 4, 0xabc, &found_buffer);
    try testing.expectEqual(@as(usize, 2), found.len);
    var originals: [2]SlotHeader = undefined;
    for (found, &originals) |record, *original| {
        const read = slot_header_read(writer.target, 4, record.index, original);
        try testing.expectEqual(SlotRead.valid, read);
    }
    // A record of another protocol version keeps it in the copy.
    originals[1].protocol_version = protocol.protocol_version - 1;
    originals[1].checksum = originals[1].checksum_compute();

    const copy = try test_memory(2);
    defer testing.allocator.free(copy);

    const file_header_bytes = file_header(2);
    stdx.copy_disjoint(.inexact, u8, copy, std.mem.asBytes(&file_header_bytes));
    const frames = try testing.allocator.create([frames_size]u8);
    defer testing.allocator.destroy(frames);

    for (found, &originals, 0..) |record, *original, index| {
        try testing.expect(slot_frames_read(writer.target, 4, record.index, original, frames));
        const len = original.call_len + original.answer_len;
        try record_copy(.{ .memory = copy }, 2, @intCast(index), original, frames[0..len]);
    }

    const source: Target = .{ .memory = copy };
    try testing.expectEqual(@as(u32, 2), file_header_read(source).?.slot_count);
    const copied = find_all(source, 2, 0xabc, &found_buffer);
    try testing.expectEqual(@as(usize, 2), copied.len);
    var header: SlotHeader = undefined;
    for (copied, &originals, 0..) |record, *original, index| {
        try testing.expectEqual(SlotRead.valid, slot_header_read(source, 2, record.index, &header));
        try testing.expectEqual(@as(u64, index), header.sequence);
        try testing.expectEqual(original.call_number, header.call_number);
        try testing.expectEqual(original.protocol_version, header.protocol_version);
        try testing.expectEqual(original.registry_checksum, header.registry_checksum);
        try testing.expectEqual(original.checksum_frames, header.checksum_frames);
        // Every field but the number and the checksum, as it was.
        var expected = original.*;
        expected.sequence = header.sequence;
        expected.checksum = header.checksum;
        try testing.expect(stdx.equal_bytes(SlotHeader, &expected, &header));
        try testing.expect(slot_frames_read(source, 2, record.index, &header, frames));
    }
    try testing.expectEqual(protocol.protocol_version - 1, header.protocol_version);
    try testing.expectEqualStrings("CALL-2", frames[0..header.call_len]);
}

test "failure record: a torn slot is skipped, and the scan finds the newest" {
    const memory = try test_memory(4);
    defer testing.allocator.free(memory);

    var writer = Writer.init_memory(memory, .{
        .slot_count = 4,
        .inputs = true,
        .calls = false,
        .registry_checksum = test_registry,
    });
    for (1..4) |reference| {
        const record = test_record(reference);
        try testing.expectEqual(Written.written, writer.write(&record));
    }
    try testing.expectEqual(@as(u64, 3), sequence_scan(writer.target, 4));
    // Tear the newest (slot 2) in its header: it is skipped, and the
    // newest is the one before it.
    memory[slot_offset(4, 2) + 100] ^= 0xff;
    var header: SlotHeader = undefined;
    try testing.expectEqual(SlotRead.torn, slot_header_read(writer.target, 4, 2, &header));
    try testing.expectEqual(SlotRead.empty, slot_header_read(writer.target, 4, 3, &header));
    try testing.expectEqual(@as(u64, 2), sequence_scan(writer.target, 4));
    try testing.expectEqual(@as(?u32, null), find(writer.target, 4, 3, &header));
    try testing.expectEqual(@as(u32, 2), count_valid(writer.target, 4));
    // A tear in the frames leaves the header, and the frames do not
    // check.
    const frames = try testing.allocator.create([frames_size]u8);
    defer testing.allocator.destroy(frames);

    memory[slot_offset(4, 1) + header_size + 2] ^= 0xff;
    try testing.expectEqual(@as(?u32, 1), find(writer.target, 4, 2, &header));
    try testing.expect(!slot_frames_read(writer.target, 4, 1, &header, frames));
}

test "failure record: wrap-around overwrites the oldest" {
    const memory = try test_memory(3);
    defer testing.allocator.free(memory);

    var writer = Writer.init_memory(memory, .{
        .slot_count = 3,
        .inputs = false,
        .calls = false,
        .registry_checksum = test_registry,
    });
    for (1..6) |reference| {
        const record = test_record(reference);
        try testing.expectEqual(Written.written, writer.write(&record));
        // A tick per record: the bound is not what this is about.
        try testing.expectEqual(@as(u32, 0), writer.tick());
    }
    var header: SlotHeader = undefined;
    try testing.expectEqual(@as(?u32, null), find(writer.target, 3, 1, &header));
    try testing.expectEqual(@as(?u32, null), find(writer.target, 3, 2, &header));
    try testing.expectEqual(@as(?u32, 2), find(writer.target, 3, 3, &header));
    try testing.expectEqual(@as(?u32, 0), find(writer.target, 3, 4, &header));
    try testing.expectEqual(@as(?u32, 1), find(writer.target, 3, 5, &header));
    try testing.expectEqual(@as(u64, 4), header.sequence);
    try testing.expectEqual(@as(u64, 5), sequence_scan(writer.target, 3));
}

test "failure record: at most failure_records_per_tick_max a tick, the rest dropped" {
    const memory = try test_memory(64);
    defer testing.allocator.free(memory);

    var writer = Writer.init_memory(memory, .{
        .slot_count = 64,
        .inputs = false,
        .calls = false,
        .registry_checksum = test_registry,
    });
    for (1..failure_records_per_tick_max + 4) |reference| {
        const record = test_record(reference);
        const written = writer.write(&record);
        const expected: Written =
            if (reference <= failure_records_per_tick_max) .written else .dropped;
        try testing.expectEqual(expected, written);
    }
    const mark = marks.check("dropped in one tick");
    try testing.expectEqual(@as(u32, 3), writer.tick());
    try mark.expect_hit();
    try testing.expectEqual(@as(u64, 3), writer.dropped);
    try testing.expectEqual(failure_records_per_tick_max, count_valid(writer.target, 64));
    // The next tick writes again.
    const record = test_record(0x100);
    try testing.expectEqual(Written.written, writer.write(&record));
    try testing.expectEqual(@as(u32, 0), writer.tick());
}

test "failure record: a file of other slots is moved aside, a new one begun" {
    var path_buf: [test_path_max]u8 = undefined;
    const path = test_path(&path_buf, "failure_record_test");
    remove_test_files(path);
    defer remove_test_files(path);

    {
        var writer = try Writer.open(path, .{
            .slot_count = 4,
            .inputs = false,
            .calls = false,
            .registry_checksum = test_registry,
        });
        defer writer.deinit();

        const record = test_record(0x77);
        try testing.expectEqual(Written.written, writer.write(&record));
        try testing.expectEqual(@as(u64, 1), writer.sequence_next);
    }
    {
        // The same slots: the record is found, and numbering goes on.
        var writer = try Writer.open(path, .{
            .slot_count = 4,
            .inputs = false,
            .calls = false,
            .registry_checksum = test_registry,
        });
        defer writer.deinit();

        try testing.expectEqual(@as(u64, 1), writer.sequence_next);
        const stat = try std.posix.fstat(writer.target.file);
        try testing.expectEqual(file_size(4), @as(u64, @intCast(stat.size)));
        var header: SlotHeader = undefined;
        try testing.expectEqual(@as(?u32, 0), find(writer.target, 4, 0x77, &header));
    }
    {
        const mark = marks.check("not a failure record of this format with these slots");
        var writer = try Writer.open(path, .{
            .slot_count = 8,
            .inputs = false,
            .calls = false,
            .registry_checksum = test_registry,
        });
        defer writer.deinit();

        try mark.expect_hit();
        try testing.expectEqual(@as(u64, 0), writer.sequence_next);
        var header: SlotHeader = undefined;
        try testing.expectEqual(@as(?u32, null), find(writer.target, 8, 0x77, &header));
        try testing.expectEqual(@as(u32, 8), file_header_read(writer.target).?.slot_count);
    }
    // The old file is beside it, whole.
    try testing.expectEqual(@as(u32, 1), aside_count(path));
}

/// The bytes of disk the file holds (`st_blocks` counts 512-byte units).
fn test_disk_bytes(fd: std.posix.fd_t) !u64 {
    const stat = try std.posix.fstat(fd);
    return @as(u64, @intCast(stat.blocks)) * 512;
}

test "failure record: reserved on the disk in production, sparse in development" {
    var path_buf: [test_path_max]u8 = undefined;
    const path = test_path(&path_buf, "failure_record_test_reserve");
    remove_test_files(path);
    defer remove_test_files(path);

    const slot_count = 4;
    for ([_]bool{ false, true }) |calls| {
        remove_test_files(path);
        var writer = try Writer.open(path, .{
            .slot_count = slot_count,
            .inputs = calls,
            .calls = calls,
            .registry_checksum = test_registry,
        });
        defer writer.deinit();

        const disk = try test_disk_bytes(writer.target.file);
        if (calls) {
            // The file header and nothing more.
            try testing.expect(!writer.reserved);
            try testing.expect(disk < file_size(slot_count) / 4);
        } else {
            try testing.expect(writer.reserved);
            try testing.expect(disk >= file_size(slot_count));
        }
        const stat = try std.posix.fstat(writer.target.file);
        try testing.expectEqual(file_size(slot_count), @as(u64, @intCast(stat.size)));
    }
}

test "failure record: a sparse file of before is reserved on open, its records kept" {
    var path_buf: [test_path_max]u8 = undefined;
    const path = test_path(&path_buf, "failure_record_test_reserve_before");
    remove_test_files(path);
    defer remove_test_files(path);

    const slot_count = 4;
    {
        // As a server before the reservation, or `dev`, left it.
        var writer = try Writer.open(path, .{
            .slot_count = slot_count,
            .inputs = true,
            .calls = true,
            .registry_checksum = test_registry,
        });
        defer writer.deinit();

        try testing.expectEqual(Written.written, writer.write(&test_record(0x77)));
        try testing.expect(try test_disk_bytes(writer.target.file) < file_size(slot_count) / 4);
    }
    var writer = try Writer.open(path, .{
        .slot_count = slot_count,
        .inputs = true,
        .calls = false,
        .registry_checksum = test_registry,
    });
    defer writer.deinit();

    try testing.expect(writer.reserved);
    try testing.expect(try test_disk_bytes(writer.target.file) >= file_size(slot_count));
    try testing.expectEqual(@as(u32, 0), aside_count(path));
    try testing.expectEqual(@as(u64, 1), writer.sequence_next);
    var header: SlotHeader = undefined;
    const index = find(writer.target, slot_count, 0x77, &header).?;
    const frames = try testing.allocator.create([frames_size]u8);
    defer testing.allocator.destroy(frames);

    try testing.expect(slot_frames_read(writer.target, slot_count, index, &header, frames));
    const record = test_record(0x77);
    try testing.expectEqualStrings(record.call, frames[0..header.call_len]);
}

fn test_reserve_no_space(fd: std.posix.fd_t, size: u64) ReserveError!void {
    assert(fd >= 0);
    assert(size > 0);
    return error.NoSpaceLeft;
}

fn test_reserve_unsupported(fd: std.posix.fd_t, size: u64) ReserveError!void {
    assert(fd >= 0);
    assert(size > 0);
    return error.OperationNotSupported;
}

test "failure record: a reservation that cannot be made is said, and the server runs on" {
    var path_buf: [test_path_max]u8 = undefined;
    const path = test_path(&path_buf, "failure_record_test_reserve_fails");
    remove_test_files(path);
    defer remove_test_files(path);

    const slot_count = 4;
    const options: Options = .{
        .slot_count = slot_count,
        .inputs = false,
        .calls = false,
        .registry_checksum = test_registry,
    };
    inline for (.{ test_reserve_no_space, test_reserve_unsupported }) |reserve| {
        const mark = marks.check("records may be lost when the disk fills");
        var writer = try Writer.open_reserving(path, options, reserve);
        defer writer.deinit();

        try mark.expect_hit();
        try testing.expect(!writer.reserved);
        try testing.expect(try test_disk_bytes(writer.target.file) < file_size(slot_count) / 4);
        // The file is the one it was: records are written and found.
        const reference = writer.sequence_next + 0x100;
        try testing.expectEqual(Written.written, writer.write(&test_record(reference)));
        var header: SlotHeader = undefined;
        try testing.expect(find(writer.target, slot_count, reference, &header) != null);
    }
    try testing.expectEqual(@as(u32, 0), aside_count(path));
}

fn aside_count(path: [:0]const u8) u32 {
    var dir = std.fs.cwd().openDir(std.fs.path.dirname(path).?, .{ .iterate = true }) catch
        return 0;
    defer dir.close();

    const name = std.fs.path.basename(path);
    var count: u32 = 0;
    var entries = dir.iterate();
    while (entries.next() catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, name)) continue;
        if (std.mem.startsWith(u8, entry.name[name.len..], aside_suffix)) count += 1;
    }
    return count;
}

const test_path_max = @import("testing/paths.zig").path_max;

/// A test's file, with the process's id in its name: two test binaries
/// that hold these tests, or the gates of two checkouts on one machine,
/// run at once without sharing a file.
fn test_path(buf: *[test_path_max]u8, comptime name: []const u8) [:0]const u8 {
    return @import("testing/paths.zig").temporary(buf, name, ".failures");
}

fn remove_test_files(path: [:0]const u8) void {
    std.posix.unlink(path) catch {};
    var dir = std.fs.cwd().openDir(std.fs.path.dirname(path).?, .{ .iterate = true }) catch return;
    defer dir.close();

    const name = std.fs.path.basename(path);
    var entries = dir.iterate();
    while (entries.next() catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, name)) continue;
        if (!std.mem.startsWith(u8, entry.name[name.len..], aside_suffix)) continue;
        dir.deleteFile(entry.name) catch {};
    }
}

test "failure record: a duration as people read it, within its bound" {
    var buffer: [Duration.text_max]u8 = undefined;
    const cases = [_]struct { duration: Duration, text: []const u8 }{
        .{ .duration = .{ .ticks = 0, .tick_ms = 10 }, .text = "under 10 ms" },
        .{ .duration = .{ .ticks = 1, .tick_ms = 10 }, .text = "about 10 ms (1 tick)" },
        .{ .duration = .{ .ticks = 500, .tick_ms = 10 }, .text = "about 5000 ms (500 ticks)" },
    };
    for (cases) |case| {
        var stream = std.io.fixedBufferStream(&buffer);
        try case.duration.write(stream.writer());
        try testing.expectEqualStrings(case.text, stream.getWritten());
    }
    // The longest fits.
    var stream = std.io.fixedBufferStream(&buffer);
    const longest: Duration = .{ .ticks = std.math.maxInt(u32), .tick_ms = std.math.maxInt(u16) };
    try longest.write(stream.writer());
    try testing.expect(stream.getWritten().len <= Duration.text_max);
}

test "failure record: a failure's class is its cause, each with its kind (protocol 26)" {
    const Class = protocol.FailureClass;
    // A throw keeps the causes of before protocol 26, for a phase and a
    // worker's run; the other classes are causes of their own, the same
    // for both, the record's slot kind telling which it was.
    try testing.expectEqual(Cause.sidecar_failed, Cause.of_class(.threw, false));
    try testing.expectEqual(Cause.worker_failed, Cause.of_class(.threw, true));
    for ([_]bool{ false, true }) |worker| {
        try testing.expectEqual(Cause.sidecar_assertion, Cause.of_class(.assertion, worker));
        try testing.expectEqual(Cause.sidecar_limit, Cause.of_class(.limit, worker));
        try testing.expectEqual(
            Cause.sidecar_call_unreadable,
            Cause.of_class(.call_unreadable, worker),
        );
    }
    const kinds = [_]struct { Class, Kind }{
        .{ .threw, .application },
        .{ .assertion, .application },
        .{ .limit, .limit },
        .{ .call_unreadable, .protocol },
    };
    for (kinds) |pair| {
        const cause = Cause.of_class(pair[0], false);
        try testing.expectEqual(pair[0], cause.failure_class().?);
        try testing.expectEqual(pair[0], Cause.of_class(pair[0], true).failure_class().?);
        try testing.expectEqual(pair[1], kind_of(cause));
        try testing.expect(cause.answered_by_sidecar());
        try testing.expect(Cause.of_class(pair[0], true).answered_by_sidecar());
    }
    // The values taken: the next free ones after 26, never another's.
    try testing.expectEqual(@as(u8, 1), @intFromEnum(Cause.sidecar_failed));
    try testing.expectEqual(@as(u8, 27), @intFromEnum(Cause.sidecar_assertion));
    try testing.expectEqual(@as(u8, 28), @intFromEnum(Cause.sidecar_limit));
    try testing.expectEqual(@as(u8, 29), @intFromEnum(Cause.sidecar_call_unreadable));
    try testing.expect(!Cause.answer_violation.answered_by_sidecar());
    try testing.expect(Cause.answer_violation.failure_class() == null);
}
