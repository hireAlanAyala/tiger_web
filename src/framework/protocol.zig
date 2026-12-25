//! Sidecar wire protocol — self-describing binary rows over unix socket.
//!
//! Three round trips per HTTP request:
//!   RT1: route_request → route_prefetch_response
//!   RT2: prefetch_results → handle_render_response
//!   RT3: render_results → html_response
//!
//! Design decisions:
//!
//! **Self-describing rows, not domain structs.** The original protocol
//! serialized PrefetchCache (65KB, 11 typed slots) and WriteSlot (tagged
//! union). Adding a table meant 4 changes. The new protocol carries rows
//! — one generic reader per language, no per-type serde. Adding a table
//! doesn't touch the protocol. SQL is the schema contract.
//!
//! **Not JSON.** The first rebuild used JSON frames. This introduced
//! hand-rolled parsing (150 lines), 1MB buffers, runtime string matching.
//! Binary type tags + lengths have no parsing — just read and advance.
//!
//! **Column names on the wire.** Redundant — the sidecar knows the SQL.
//! But omitting names means column order matters. A schema change silently
//! misaligns data. Names: ~50 bytes per result set, safety over bandwidth.
//!
//! **Always 3 round trips.** Considered 2 RTs (skip render when no render
//! SQL). Rejected: the database is the bottleneck, not the socket. 50us
//! for an empty RT is not worth a second code path. One path everywhere.
//!
//! Frame format: [u32 big-endian payload_length][u8 message_tag][payload]

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const handler_random = @import("handler_random.zig");
const http = @import("http.zig");

// =====================================================================
// Constants
// =====================================================================

/// Maximum number of write SQL statements from a single handle() call.
/// A framework limit, the same for every project. A project whose
/// handler needs more is a design problem for the handler, not a cap
/// to raise per project (the value is in the cross-language vectors).
/// It sizes no buffer: the writes share the handle answer's one budget
/// (`handle_answer_max` in `sidecar_answer.zig`). Why 21: the protocol's
/// number, kept by the limits decision (`docs/plans/limits.md`).
/// An answer with more is refused whole, nothing of it applied: the
/// server checks it when it reads the RESULT
/// (`parse_writes_section_into_slot`); the SDK is to refuse the 22nd
/// write at the call.
pub const writes_max = 21;

/// Maximum SQL string length in a single query/write. What it bounds:
/// the SQL of one statement, on the wire (a u16 length) and in the log.
/// Why 4 KiB: the longest statement a handler writes by hand is far
/// shorter, and the limits decision (`docs/plans/limits.md`) keeps it.
/// SQL over it, or empty, never reaches the database. Who checks, on
/// each path:
/// - a sidecar's write: the server refuses the handle answer whole when
///   it reads the RESULT (`write_end` in `sidecar_answer.zig`);
/// - a two-trip prefetch's declaration: the server fails the request
///   when it reads the declaration (`parse_prefetch_declaration`);
/// - a worker's query: the server answers it as a failed query when it
///   reads the QUERY (`handle_query` in `worker_dispatch.zig`);
/// - a native handler's write and a one-trip prefetch's query: the
///   build (`sql_checked` in `storage.zig`, `prefetch_specs_check` in
///   `project.zig`);
/// - the SDK is to refuse it at the call.
/// `Storage.prepare_raw` asserts it: every caller is behind one of these.
pub const sql_max = 4096;

/// The beginning of the names the framework keeps for its own tables,
/// which a handler's SQL cannot touch. Here, where both the server
/// (`authorize` in `storage.zig`, which says what it protects and what
/// SQL naming it gets) and the build (`sql_names_reserved` in
/// `annotation_scanner.zig`) read it.
pub const table_name_reserved_prefix = "tiger_web_";

/// The most parameters one statement may take: the most placeholders
/// its SQL may name (SQLite counts `?300` as 300), and the most values
/// sent with it. What it bounds: the parameter count, one byte on the
/// wire and in the log. Why 255: that byte, the limits decision's
/// number (`docs/plans/limits.md`). What SQL over it gets: from a
/// sidecar or a worker, the statement fails as a query or write the
/// database refused (a failed prefetch, a failed write that rolls the
/// request back, a failed worker query), never a number cut to a byte;
/// from a native handler, a compile error. Who checks: the SDK at the
/// call; the build for native handlers (`sql_checked` in `storage.zig`)
/// and one-trip prefetches (`prefetch_specs_check` in `project.zig`);
/// the server on every statement a sidecar sends, after SQLite has
/// counted its placeholders and before the count is narrowed to a
/// byte (`bind_raw_params` in `storage.zig`).
pub const parameters_max = std.math.maxInt(u8);

/// Worker dispatches, as a handle RESULT carries them and the sidecar
/// builds them: how many one handler may make, the longest worker
/// name, the most bytes of args (a 16-byte id, then a JSON body), and
/// the most bytes of data a worker may give the operation it names
/// (`WorkerResult`). In the cross-language vectors, so the sidecar
/// refuses at the call what the server would refuse at the RESULT.
pub const dispatches_per_handle_max = 4;
/// The most workers an operation submitted for a dispatch dispatches:
/// the operation its run named, or its failure operation. It resolves
/// that dispatch in the transaction that records its own, so the one
/// it may dispatch takes the place the resolved one gives up, and the
/// pending index never grows by such an operation: one is never
/// refused for room (`dispatches_have_room` in `server_workers.zig`),
/// and a dispatch's end never waits for a place only another
/// dispatch's end can free. With two, sixteen dispatches whose
/// operations each dispatch two fill the index and wait for one
/// another forever: no bounded index can take every fan-out a chain
/// of them makes. A chain (a worker naming an operation that
/// dispatches the next) fits; a fan-out is a request's, a cron's, or
/// rows that a cron dispatches from. In the cross-language vectors: the
/// SDK refuses the second call in such a handle, where the server
/// would refuse the answer.
pub const submitted_dispatches_max = 1;
pub const worker_name_max = 64;
pub const worker_args_max = 4096;
pub const worker_result_max = 4096;
/// The most bytes of reason a RESULT with the failure flag carries for
/// the server's log. A sidecar cuts a longer one; the server reads no
/// more than this.
pub const failure_text_max = 1024;
/// The most queries one worker may make. A worker that asks for one
/// more has failed: the server answers no more of them.
pub const worker_queries_max = 64;

// The time limits of a sidecar's handlers and workers, and the places
// for workers. They are here, and not only in `constants.zig`, so that
// the build can state them in its errors (`annotation_scanner.zig`
// reads this file and cannot read `constants.zig`, which needs the
// server's build options). `constants.zig` gives them on.

/// How long a sidecar process has to answer a request's CALL (a
/// route, a prefetch's declarations, a handle with its render): 5
/// seconds, one limit for every request handler, which no handler
/// changes. A handler runs synchronously and a process runs one CALL
/// at a time, so a handler allowed longer would hold every request
/// queued behind it on that process past its own limit. A process
/// that has not answered by then is killed and another started; the
/// request gets the failure page (`timeout_sidecar_response` in
/// `server.zig`). Work that takes long belongs in a worker.
pub const sidecar_response_timeout_ms = 5_000;

/// The most worker dispatches the server holds at once, from the
/// commit that records one to the commit of the log entry that
/// resolves it: waiting for a worker process, running, or waiting for
/// the operation submitted for its end. Each holds a slot of the
/// workers' shared memory region (its slot count, which a worker
/// process reads from the region's header) and a place in the pending
/// index. A request's or a cron's handle whose dispatches do not fit
/// is refused, nothing applied (`pending_has_room` in
/// `server_workers.zig`). An operation submitted for a dispatch is not
/// held to it: it takes the place of the dispatch it resolves
/// (`submitted_dispatches_max`).
pub const in_flight_workers_max = 16;

/// The most worker processes a server pairs with. What it bounds: the
/// worker processes the supervisor starts (`--workers`, refused over
/// it) and the control-socket channels kept for them beside the
/// request sidecars' (`sidecar_channels` in `server.zig`); a READY
/// with the worker role past it is refused. Why the number: a worker
/// process runs one run at a time and a run holds one of the
/// `in_flight_workers_max` places, so a process past that many could
/// never run. What it costs: a Node runtime's memory per process
/// started; the most is not the default (`constants.zig`,
/// `worker_processes_default`).
pub const worker_processes_max: u8 = in_flight_workers_max;

/// How long a stopped run's worker process has to give its place back
/// once the server has stopped the run (its timeout passed): from the
/// stop (`cancel = g`, `WorkerDispatch.stop`) until the process
/// finishes with its slot (`done = g`). Then the server kills its process group
/// and the supervisor starts another (`sidecar_kills` in `server.zig`).
/// Why this number: it is the patience the server has for any answer
/// from handler code, `sidecar_response_timeout_ms`, one number and
/// not a second knob. A worker that heeds `ctx.signal` gives its place
/// back well inside it; one that ignores it costs its process.
pub const worker_stop_grace_ms: u32 = sidecar_response_timeout_ms;

/// A worker's timeout: how long its run may take, from the moment its
/// CALL is sent to a worker process. Then the run ends `no_answer`,
/// the worker's failure operation can be submitted at once, and the
/// run is stopped: its `ctx.signal` is aborted, and its process is
/// killed if it has not given the place back within
/// `worker_stop_grace_ms`. What the process sends for it afterwards is
/// not read. Every worker declares one, with `// timeout 2m` after its
/// `[worker]` annotation: a whole number of seconds (`s`) or minutes
/// (`m`). The build refuses a worker with none, any other form, or one
/// outside the range below, and writes every worker's timeout into the
/// project file (`worker_timeouts_ms`), which the server's build checks
/// again (`worker_timeouts_check` in `project.zig`). A worker runs at
/// most once per dispatch: a run that is cut short is not run again.
///
/// The least: 1 second, the smallest the directive can say.
pub const worker_timeout_min_ms = 1_000;

/// The most: 10 minutes. There is a most because a running worker
/// holds a worker process and one of the `in_flight_workers_max` (16)
/// places for as long as it runs, and both are shared by every worker
/// of the project. The worst case: an outside service stops answering,
/// and 16 dispatches of workers that call it are made. Each run holds
/// its process for its whole timeout and the grace after it, up to 10
/// minutes and 5 seconds at this most, while the dispatches waiting for
/// a process hold their places: with 4 processes the last of the 16
/// ends after four such runs, about 40 minutes. Until the first ends,
/// every handle that dispatches a worker is refused, nothing applied.
/// Ten minutes gives a job that is long by nature (an image, a report,
/// an export) its room. A job longer than that is several workers,
/// each naming an operation that dispatches the next.
pub const worker_timeout_max_ms = 600_000;

comptime {
    // An operation submitted for a dispatch gives up exactly one place.
    assert(submitted_dispatches_max == 1);
    assert(submitted_dispatches_max <= dispatches_per_handle_max);
    assert(worker_timeout_min_ms > 0);
    assert(worker_timeout_min_ms <= worker_timeout_max_ms);
    // Every timeout is a whole number of seconds (the directive's
    // units), so the most is too.
    assert(worker_timeout_min_ms % 1_000 == 0);
    assert(worker_timeout_max_ms % 60_000 == 0);
    assert(sidecar_response_timeout_ms % 1_000 == 0);
    assert(in_flight_workers_max >= 1);
    assert(worker_processes_max >= 1);
    assert(worker_processes_max <= in_flight_workers_max);
    assert(worker_stop_grace_ms > 0);
    assert(worker_stop_grace_ms == sidecar_response_timeout_ms);
    // The grace is short beside the longest timeout: a stop adds
    // little to how long a run can hold its place.
    assert(worker_stop_grace_ms * 100 <= worker_timeout_max_ms);
}

/// A cron's interval: how long the server waits, from the end of one
/// run of the cron to the start of the next (`cron.zig`). A developer
/// gives it after the cron's annotation, `// every 1m`: a whole number
/// of seconds (`s`), minutes (`m`) or hours (`h`). The build refuses any
/// other, or one outside the range below, and writes every cron's
/// interval into the project file (`cron_intervals_ms`), which the
/// server's build checks again (`cron_intervals_check` in `project.zig`).
///
/// The least: 1 second, the smallest the directive can say. A cron
/// that must run more often is a sign the work belongs elsewhere: a
/// handle that does it as it writes, or a worker.
pub const cron_interval_min_ms = 1_000;

/// The most: 24 hours. The schedule is not kept across a restart
/// (every cron runs shortly after every start), so an interval longer
/// than the time a server is likely to run between restarts would
/// promise a period the server does not keep. Work due at a time of
/// day, a week or a month belongs in a table with a time column that a
/// cron with a shorter interval reads (`docs/guide/cron.md`). Also far
/// below what the ticks the schedule counts in can hold
/// (`constants.zig`).
pub const cron_interval_max_ms = 86_400_000;

/// The most crons a project may have. What it bounds: the scheduler's
/// table (`cron.zig`, a fixed array of this many entries, allocated
/// with the server) and how long a cron that is due may wait for the
/// others. The server runs one cron at a time, and a run takes at most
/// the sidecar's response time (`sidecar_response_timeout_ms`, 5
/// seconds) before it is given up on. So when all are due together the
/// last waits for the 15 others' runs: 75 seconds at the very worst,
/// and in practice a few milliseconds each. Sixteen is far more than a
/// project needs (each cron is a query for what is due, and one cron
/// can serve several kinds of work), and few enough that the wait stays
/// within a minute or so. A project with more gets a build error from
/// the scanner (`crons_max` in `annotation_scanner.zig`), and the
/// server's build checks the table again (`cron_intervals_check`).
pub const crons_max = 16;

/// The longest wait after a cron's run failed, unless its interval is
/// longer (then the interval). A run that fails is followed by the
/// interval doubled once per failure in a row after the first, up to
/// the larger of the interval and this (`cron.zig`, `wait_ticks`).
/// Why a backoff at all: a cron every second whose handler overruns
/// the sidecar's response time has its sidecar process killed, and the
/// requests in flight on that process fail with it. Retried every
/// second, that would happen every few seconds, for as long as the
/// handler stays broken. Why 5 minutes: it bounds that damage to one
/// kill every five minutes, and still tries again often enough that a
/// cron whose cause has passed (a database briefly busy, a sidecar
/// restarted) resumes within minutes, unattended.
pub const cron_backoff_max_ms = 300_000;

comptime {
    assert(cron_interval_min_ms > 0);
    assert(cron_interval_min_ms < cron_interval_max_ms);
    assert(cron_interval_min_ms % 1_000 == 0);
    assert(cron_interval_max_ms % 3_600_000 == 0);
    assert(cron_backoff_max_ms >= cron_interval_min_ms);
    assert(cron_backoff_max_ms <= cron_interval_max_ms);
    assert(crons_max >= 1);
    assert(crons_max <= std.math.maxInt(u8));
}

/// The most queries one prefetch may declare, on every path: a native
/// handler's, a one-trip prefetch the server runs ahead, a two-trip
/// prefetch a sidecar declares. What it bounds: the query count, one
/// byte in a two-trip route result and in a handle_render CALL's row
/// set count. Why 16: a page reads a few things; a prefetch that needs
/// more is a design problem for the handler (a query per item belongs
/// in one `IN (...)`), not a cap to raise. The limits decision
/// (`docs/plans/limits.md`) lowered the protocol's 20 to the 16 the
/// build and the SDK already held, so that every side agrees. What a
/// prefetch with more gets, and who checks:
/// - one the build can read (every prefetch of a native handler, and a
///   sidecar's whose queries are in its source): a build error from
///   the scanner (`prefetch_declared_max` in `annotation_body_checks.zig`);
/// - a sidecar's, when it runs: the SDK throws at the 17th `db.query`
///   (`capture_queries_max` in `prefetch_capture.ts`), failing the
///   request;
/// - a two-trip route result that declares more anyway: the server
///   refuses it whole when it reads the RESULT, before any query runs
///   (`declarations_check` in `sidecar_answer.zig`).
pub const queries_max = 16;

/// The most bytes of a two-trip prefetch's declarations, encoded:
///   [query_count:1] then per query
///   [mode:1][sql_len:2][sql][param_count:1][params...],
///   [key_count:1] then per key [key_len:1][key][mode:1].
/// What it bounds: the part of a route result after the body, which
/// the server keeps in the request's slot (`declarations_buf`) while
/// the request may wait for the mutation turn, and runs from there.
/// Why 128 KiB: 16 queries of the longest SQL with no parameters are
/// 2 + 16 × (1 + 2 + 4,096 + 1) = 65,602 bytes, and 16 keys of 8-byte
/// names 16 × (1 + 8 + 1) = 160: about 65,300 bytes are left for
/// parameter values (3 bytes and the text each). A 4,000-character
/// search bound as `%q%` (4,002 bytes of text, 4,005 encoded) in every
/// one of those 16 queries is 64,080 bytes: 129,842 in all, which
/// fits. A real prefetch is far smaller (the example's search, with a
/// 4,000-character query: about 4,150 bytes). And it is half a frame:
/// with the RESULT's header (10), the route result's fixed part (20)
/// and the longest body a route result can say (65,535), the largest
/// declarations still fit one frame, so the frame is never what
/// refuses them. What it costs: 128 KiB in every pipeline slot,
/// allocated at startup (512 KiB at the default 4 slots, 4 MiB at the
/// most a build allows, 32). What declarations over it get: the RESULT
/// is refused whole and no query runs; the request is answered as any
/// RESULT the server refuses. Who checks: the SDK, where it encodes
/// the route result (`routeAnswerEncode` in `answer.ts`), and the
/// server, when it reads the RESULT (`declarations_check` in
/// `sidecar_answer.zig`).
pub const declarations_max = 128 * 1024;

/// The most bytes of a column's name in a row set: what a query's
/// `AS` gives it, or SQLite's own text for the expression. A longer
/// name read from the database fails the query (`Storage.query_raw`),
/// as a value over `cell_value_max` does; the readers refuse one.
pub const column_name_max = 128;

/// The most columns of a row set. A query of more fails
/// (`Storage.query_raw`); the readers refuse a row set of more.
pub const columns_max = 32;

/// The most bytes of one text or blob value, anywhere a value goes: a
/// row's cell read from the database, and a parameter of a query or a
/// write (a prefetch's, a handle's, a worker's).
///
/// What it bounds: the bytes of the value itself, behind its length,
/// which is two bytes everywhere a value is carried: on the wire
/// (`[tag][len u16 BE][bytes]`, `write_value`) and in the log, which
/// records a write's parameters in the same format.
/// Why 65,535: that length. And one limit for reading and writing, so
/// that anything a write stores, a read returns.
/// What a value over it gets, never a cut value:
/// - read: the query fails, and with it the request, with nothing
///   applied (a prefetch's, one trip or two), or the worker's query
///   (`Storage.query_raw`, a warning naming the column and the size);
/// - a sidecar's parameter: an error at the call that made the
///   statement (`statementRefusal` in `answer.ts`), and the encoders
///   refuse it again (`serde.ts`); the server cannot be sent one, its
///   length cannot be encoded;
/// - a Zig handler's write parameter: the write is not run and the
///   request fails (`WriteView.execute` in `storage.zig`).
/// Who checks: `Storage.query_raw` for a value read; the SDK and
/// `WriteView` for a value written; `write_value` asserts it, behind
/// those checks; the readers here and in `serde.ts` refuse a longer
/// length.
pub const cell_value_max = std.math.maxInt(u16);

/// Maximum frame payload size.
///
/// The largest frame is prefetch_results: multiple row sets in one frame.
/// Practical worst case: page_load_dashboard — 3 queries × 50 rows × ~750
/// bytes per row ≈ 115KB. create_order — 20 queries × 1 row ≈ 15KB.
///
/// 256KB handles all current handlers with margin. If a handler exceeds
/// this, the prefetch declared too many queries or the rows are too wide:
/// the query whose rows do not fit fails, and the request with it
/// (`rows_max` of `sidecar_dispatch.HandleRenderType`).
pub const frame_max = 256 * 1024;

comptime {
    assert(writes_max > 0);
    assert(sql_max > 0);
    assert(queries_max > 0);
    assert(queries_max <= std.math.maxInt(u8));
    assert(columns_max > 0);

    // The arithmetic beside `declarations_max`: 16 queries of the
    // longest SQL, each with a 4,000-character search bound as `%q%`,
    // under 8-byte names, fit; and the largest declarations fit one
    // frame with the longest body a route result can say.
    assert(2 + queries_max * (1 + 2 + sql_max + 1) == 65_602);
    assert(2 + queries_max * (1 + 2 + sql_max + 1 + 1 + 2 + 4_002 + 1 + 8 + 1) == 129_842);
    assert(129_842 <= declarations_max);
    assert(declarations_max * 2 == frame_max);
    assert(1 + 8 + 1 + 2 + 16 + 2 + std.math.maxInt(u16) + declarations_max <= frame_max);

    assert(frame_max <= 1024 * 1024); // stay under 1MB

    // Route request worst case: tag(1) + method(1) + path(2+64K) + body(2+64K) < 131KB.
    assert(frame_max >= 1 + 1 + 2 + 0xFFFF + 2 + 0xFFFF);

    // A log entry holds anything a handle RESULT can carry: its body
    // is the RESULT's writes and dispatches, bytes of a frame of at
    // most frame_max (`wal.body_max` says why).
    const wal = @import("wal.zig");
    assert(wal.body_max == frame_max);
    assert(wal.entry_max == @sizeOf(wal.EntryHeader) + frame_max);
    assert(wal.entry_max == 262_224);
    // The header's `entry_len` is a u32.
    assert(wal.entry_max <= std.math.maxInt(u32));

    // The largest write section and dispatch section the protocol's
    // counts allow, every parameter aside, fit in one body together:
    // the limits leave room in the budget for parameters and the page.
    const write_without_params_max = 2 + sql_max + 1;
    const dispatch_max = 1 + worker_name_max + 2 + worker_args_max;
    const writes_and_dispatches_max = writes_max * write_without_params_max +
        dispatches_per_handle_max * dispatch_max;
    assert(writes_and_dispatches_max < wal.body_max);
    // The entry of an operation a worker's end submitted (the one it
    // named, or its failure operation) has a handle RESULT's body, and
    // the entry of an end no operation committed for has none: neither
    // is larger.
}

// =====================================================================
// Type tags — match SQLite's type affinity
// =====================================================================

/// Each value, a parameter or a cell of a row, is its tag followed by
/// the bytes the tag gives it. In SQLite a type belongs to a value,
/// not to a column: one column can hold NULL in one row, text in the
/// next, and an integer or a float as an expression's result.
pub const TypeTag = enum(u8) {
    integer = 0x01, // i64, little-endian 8 bytes
    float = 0x02, // f64, little-endian 8 bytes
    text = 0x03, // u16 len + bytes
    blob = 0x04, // u16 len + bytes
    null = 0x05, // 0 bytes
};

// =====================================================================
// Message tags — identify each frame in the 3-RT exchange
// =====================================================================

// Legacy MessageTag removed — was only used by old 3-RT protocol.

// =====================================================================
// CALL/RESULT protocol — 1-CALL model
//
// Four frame types. The server sends one CALL "request" per HTTP request.
// The sidecar runs route + prefetch + handle + render internally, using
// QUERY sub-calls for db.query(), and returns a combined RESULT.
//
// Previously used 4 separate CALLs (route, prefetch, handle, render) =
// 10+ frames/request. Consolidated to 1 CALL = 4 frames/request.
// This reduced per-request native overhead by ~60%, improving sidecar
// throughput by 20-42%. See decision-sidecar-1call-protocol.md.
//
// Frame layout (all within a length-prefixed frame envelope):
//   CALL:         [tag][request_id: u64 BE][name_len: u16 BE][name][args...]
//   RESULT:       [tag][request_id: u64 BE][flag: u8][result...]
//   QUERY:        [tag][request_id: u64 BE][query_id: u16 BE]
//                 [sql_len: u16 BE][sql][mode][param_count: u8][params...]
//   QUERY_RESULT: [tag][request_id: u64 BE][query_id: u16 BE][row_set...]
// =====================================================================

pub const CallTag = enum(u8) {
    call = 0x10,
    result = 0x11,
    query = 0x12,
    query_result = 0x13,
    /// Sent by sidecar after connecting. Server validates before
    /// routing requests. The connection is "disconnected" until
    /// a valid READY frame is received.
    ready = 0x20,
};

// =====================================================================
// READY handshake — sidecar → server
//
// Sent once after unix socket connect. The server must receive and
// validate this before marking the sidecar as connected. Until then,
// every HTTP request for a sidecar gets the failure page, nothing
// applied (`failure_page.zig`).
//
// Layout: [tag: 0x20][version: u16 BE][registry_checksum: u32 BE]
//         [process: u64 BE][handlers_fingerprint: u128 BE]
//         [build_digest: u128 BE][role: u8]
//
// version: protocol version. Server rejects mismatches.
//
// registry_checksum: checksum of the operation registry the sidecar was
// built from (see `registry_checksum`). Operations cross the wire as
// bare numbers, so a sidecar built from a different registry than the server
// binary would have every operation misread, silently. The server
// refuses to pair with it instead.
//
// handlers_fingerprint: a hash of the code that answers: the handlers'
// source the process loaded, the project's lockfile and the SDK's own
// source (`packages/ts/src/fingerprint.ts`), taken once when it starts.
// Opaque to the server, which never refuses on it: it is copied into
// each failure record of a CALL that process answered, so that replay
// can tell changed handlers from a handler that depends on what it was
// not given (`docs/internal/decision-failure-record.md`). 0 is unknown.
//
// build_digest: the digest of the build the sidecar's generated table
// was written in, as the scanner computed it over the project file and
// the manifest (`annotation_scanner.zig`, `build_digest`). The server
// compares it with the digest it was compiled with and refuses a
// sidecar of another build: the same operations, but routes, the
// queries the server runs itself or the functions bound may differ.
// Not kept: neither replay nor the failure record reads it.
//
// role: what the process runs (`ProcessRole`): requests (route,
// prefetch, handle, render, and the operations workers submit) or
// workers (one run at a time, in the worker region). The supervisor
// gives it in the environment (`TIGERWEB_ROLE`); the server pairs a channel
// with the work of its role only, and refuses a byte that is neither.
//
// process: the id the process's supervisor started it with
// (`TIGERWEB_PROCESS` in its environment, protocol 22), never 0. A
// server that started its sidecars pairs only a process it started and
// has not reaped, and only from a connection whose peer the kernel puts
// in that process's group; it asks a kill by this id, never by a pid
// (`server_processes.zig`, `supervisor.zig`). One started by someone
// else (`--sidecar` without `--`) draws its own.
// =====================================================================

/// Version 2 added `registry_checksum` to READY.
/// Version 3 added the route section to handle_render args and the
/// `route_declined` and `rerouted` RESULT flags.
/// Version 5 made an operation two bytes, in handle_render args and in
/// the registry checksum.
/// Version 6 gave dispatch args a fixed layout (the id, then the body)
/// and a worker's completion its own CALL, `worker_completion`.
/// Version 7 gave READY the sidecar process's own id, and a worker's
/// slot an owner: the process the server gave the worker to.
/// Version 8 gave each value in a row set its own type tag, and took
/// the type out of a column's descriptor: a NULL, or a value of another
/// type than the first row's, was misread.
/// Version 9 is the limits (`docs/plans/limits.md`): a prefetch
/// declares at most 16 queries (`queries_max`, 20 before), its
/// declarations are at most `declarations_max` bytes, and the server
/// refuses a RESULT past a limit whole. The later steps of that series
/// belong to this version and do not bump it again.
/// Version 10 gave the CALLs of an operation (route_prefetch,
/// handle_render, worker_completion) the operation's time, first in
/// their args.
/// Version 11 is sessions: the operation's time is followed by who is
/// asking, the visitor and the user (`operation_context_size`, 40
/// bytes in all), and a handle answer's session byte (0 none, 1 sign
/// in, 2 sign out) is followed by the user id when it signs in
/// (`SessionByte`). Any other session byte is a violation.
/// Version 12 is revocation: session bytes 3 (revoke a user) and 4
/// (revoke a user and sign this browser in as that user), each
/// followed by the user id.
/// Version 13 is the handlers' randomness: the operation's context
/// ends with its 32-byte seed (`operation_context_size`, 72 bytes in
/// all; `handler_random.zig`).
/// Version 14 is the handlers' fingerprint: READY ends with a 128-bit
/// hash of the code the process loaded (`handlers_fingerprint`), which
/// the server keeps per process and copies into the failure record.
/// Version 15 is the build's digest: READY ends with the digest of the
/// build the sidecar's table was generated in (`build_digest`), and the
/// server refuses a sidecar of another build of the same operations.
/// Version 16 is worker processes and worker operations: READY ends
/// with the process's role (`ProcessRole`); a worker's RESULT names the
/// operation its run submits, or none (`WorkerResult`), and no longer
/// carries a value for a completion handler; `worker_completion` is
/// gone, and function 6 is `submitted_prefetch`, the first trip of an
/// operation a worker's end submits (`sidecar_dispatch.zig`); a stopped
/// run's process answers with nothing.
/// Version 17 is the keep byte: a handle answer says, after its
/// session, whether a refusal's writes and dispatches are kept
/// (`keep: true`). One that refuses with writes or dispatches and does
/// not keep them is failed, nothing of it applied (`sidecar_answer.zig`).
/// Version 18 is the rows a write expects: after the write count, each
/// write's `RowsKind` and count (`rows_expectation_size`), which the
/// server compares with SQLite's count of the rows the statement
/// changed (`.expectRows`).
/// Version 19 is a render's list: after the dispatches, the items a
/// render returned (`ItemKind`: html, js, signals), each with its kind
/// and length, at most `items_max`, nothing after the last; no longer
/// "every remaining byte is the page" (`sidecar_answer.zig`, `items_read`).
/// Version 20 is the order of dispatch: the operation's context ends
/// with the page and order a call's `Kissly-Request` header states
/// (`http.Dispatch`), 20 bytes, zero when there is none
/// (`operation_context_size`, 92).
/// Version 21 is the failure operation's `named`: when a run named an
/// operation that did not commit, the data its failure operation is
/// given carries that operation's name, id and data
/// (`worker_failure_body_max` grows to hold them, and the framework
/// sizes a project's message for it: `app.zig`); a worker's named data
/// and a handle's dispatched data that are not JSON are refused as
/// violations (`json_check.zig`).
/// Version 22 is the issued process id: READY's `process` is the id the
/// supervisor started the process with (`TIGERWEB_PROCESS`), not one it
/// drew itself; the server pairs a process only if it started it and the
/// kernel puts the connection's peer in its process group, and kills by
/// that id alone. The layout is 21's.
/// Version 23 is placement: a render's list may hold items that put
/// markup beside one element a selector names (`ItemKind`: append,
/// prepend, before, after; their bytes the selector, a line feed and
/// the markup) and that remove one (remove; its bytes the selector), at
/// most `selector_max` bytes of selector (`sidecar_answer.zig`,
/// `item_check`).
/// Version 24 is rule H, the hand-off, in the request region: a slot's
/// header is six u64 words (`assignment`, `owner`, `cancel`, `reply`,
/// `done`, `turn`) and the frames' lengths and CRCs in a block of
/// 64 KiB of its own, and the region's header is padded to one, so that
/// both areas start on a page boundary (`shm_layout.HandoffSlotHeader`);
/// the server publishes `assignment = g`, a number never used twice,
/// and the process gives the slot back with `done = g`, stored last.
/// The worker region is 23's.
/// Version 25 is rule H in the worker region: its slots are the request
/// region's (the same header, the same 64 KiB blocks), and a run is one
/// hand-off: the CALL under `assignment = g`, the run's k-th QUERY under
/// `turn = g + k` and its QUERY_RESULT under `reply = g + k`, a stop
/// under `cancel = g` alone, and the run finished with `done = g`,
/// stored last, with a RESULT or with nothing. The sequence numbers
/// (`server_seq`, `sidecar_seq`) are gone.
pub const protocol_version: u16 = 25;

/// tag(1) + version(2) + registry_checksum(4) + process(8) +
/// handlers_fingerprint(16) + build_digest(16) + role(1).
pub const ready_frame_size = 48;

comptime {
    assert(ready_frame_size == 1 + 2 + 4 + 8 + 16 + 16 + 1);
}

/// What a sidecar process runs, as its READY says. `requests`: the
/// CALLs of the request region (a request's, a cron's run, a stream's
/// render, an operation a worker's end submitted). `worker`: workers'
/// runs, one at a time, in the worker region; never a request handler.
/// The values start at 1 so that a zeroed byte is no role.
pub const ProcessRole = enum(u8) {
    requests = 1,
    worker = 2,
};

pub const ReadyPayload = struct {
    version: u16,
    registry_checksum: u32,
    /// The id the sidecar process was started with (`TIGERWEB_PROCESS`,
    /// from its supervisor), or, started by someone else, one it drew:
    /// a number no other process has had. The server names it in the
    /// work it gives that process and no other, and asks its kill by
    /// it. 0 is no process.
    process: u64,
    /// The code the process answers with, as it hashed it when it
    /// started; 0 when it does not say. Never refused: copied into the
    /// failure records of the CALLs it answers.
    handlers_fingerprint: u128,
    /// The build the sidecar's generated table was written in, as the
    /// scanner computed it (`build_digest` in the project file). The
    /// server refuses another build's; 0 is not reserved.
    build_digest: u128,
    /// What the process runs. A frame of another version is not read
    /// past its version, and says `requests` here, unread.
    role: ProcessRole,
};

pub fn build_ready_frame(
    buf: *[ready_frame_size]u8,
    checksum: u32,
    process: u64,
    handlers_fingerprint: u128,
    build_digest: u128,
    role: ProcessRole,
) void {
    buf[0] = @intFromEnum(CallTag.ready);
    std.mem.writeInt(u16, buf[1..3], protocol_version, .big);
    std.mem.writeInt(u32, buf[3..7], checksum, .big);
    std.mem.writeInt(u64, buf[7..15], process, .big);
    std.mem.writeInt(u128, buf[15..31], handlers_fingerprint, .big);
    std.mem.writeInt(u128, buf[31..47], build_digest, .big);
    buf[47] = @intFromEnum(role);
}

pub fn parse_ready_frame(frame: []const u8) ?ReadyPayload {
    if (frame.len < 3) return null; // tag(1) + version(2)
    if (frame[0] != @intFromEnum(CallTag.ready)) return null;
    const version = std.mem.readInt(u16, frame[1..3], .big);
    // Another version's frame has another layout. Return the version
    // alone so the server reports the real problem, a version mismatch,
    // rather than an invalid frame.
    if (version != protocol_version) {
        return .{
            .version = version,
            .registry_checksum = 0,
            .process = 0,
            .handlers_fingerprint = 0,
            .build_digest = 0,
            .role = .requests,
        };
    }
    if (frame.len != ready_frame_size) return null;
    // A role that is neither is not a READY of this version: refused
    // as a wrong length is.
    const role = std.meta.intToEnum(ProcessRole, frame[47]) catch return null;
    return .{
        .version = version,
        .registry_checksum = std.mem.readInt(u32, frame[3..7], .big),
        .process = std.mem.readInt(u64, frame[7..15], .big),
        .handlers_fingerprint = std.mem.readInt(u128, frame[15..31], .big),
        .build_digest = std.mem.readInt(u128, frame[31..47], .big),
        .role = role,
    };
}

// =====================================================================
// Operation registry checksum
//
// CRC32 (IEEE, the checksum Zig, C and TS already share for frames)
// over the registry in canonical form: for each operation, in ascending
// value order,
//
//     [value: u16 BE][name_len: u8][name]
//
// It detects a mismatched deployment, not an attacker, so 32 bits is
// enough. The name length is included so that no two registries
// produce the same bytes.
//
// Statuses are not covered: a status crosses the wire as its name, so
// an unknown one is rejected by name on the request that carries it.
// Operations are the only identifiers sent as bare numbers.
//
// The server derives its value at comptime from the compiled-in
// Operation enum. The scanner and the sidecar compute theirs from the
// registry file with the same canonical form.
// =====================================================================

/// An operation's number as it is stored: in a frame (big-endian), in
/// a WAL entry, in the project's `Operation` enum.
pub const OperationValue = u16;

pub const RegistryEntry = struct {
    name: []const u8,
    value: OperationValue,
};

fn registry_checksum_update(crc: *std.hash.Crc32, name: []const u8, value: OperationValue) void {
    assert(name.len > 0);
    assert(name.len <= std.math.maxInt(u8));
    var value_bytes: [2]u8 = undefined;
    std.mem.writeInt(OperationValue, &value_bytes, value, .big);
    crc.update(&value_bytes);
    crc.update(&.{@intCast(name.len)});
    crc.update(name);
}

/// Checksum of a compiled-in Operation enum. Comptime only.
pub fn registry_checksum(comptime Operation: type) u32 {
    comptime {
        assert(@typeInfo(Operation).@"enum".tag_type == OperationValue);
        const fields = @typeInfo(Operation).@"enum".fields;
        assert(fields.len > 0);
        @setEvalBranchQuota(fields.len * 256 * 16 + fields.len * 64 * 32 + 100_000);
        // The canonical order is by value, and an enum may declare its
        // fields in any order.
        var by_value: [fields.len]std.builtin.Type.EnumField = undefined;
        for (fields, &by_value) |field, *target| target.* = field;
        std.mem.sort(std.builtin.Type.EnumField, &by_value, {}, struct {
            fn less(_: void, a: std.builtin.Type.EnumField, b: std.builtin.Type.EnumField) bool {
                return a.value < b.value;
            }
        }.less);
        var crc = std.hash.Crc32.init();
        for (by_value) |field| registry_checksum_update(&crc, field.name, field.value);
        return crc.final();
    }
}

/// Checksum of a registry read at runtime (the scanner's path).
/// Entries must be in ascending value order, each value once.
pub fn registry_checksum_entries(entries: []const RegistryEntry) u32 {
    assert(entries.len > 0);
    var crc = std.hash.Crc32.init();
    for (entries, 0..) |entry, index| {
        if (index > 0) assert(entry.value > entries[index - 1].value);
        registry_checksum_update(&crc, entry.name, entry.value);
    }
    return crc.final();
}

/// Maximum function name length (e.g., "handle_create_product").
pub const function_name_max = 128;

/// RESULT flag byte.
pub const ResultFlag = enum(u8) {
    success = 0x00,
    /// The sidecar ran the CALL and refused it (a handler threw, a
    /// limit refused at the call, a CALL it could not read); `data` is
    /// the reason, for the log. The same request would fail again.
    failure = 0x01,
    /// No handler's `route` accepted the request the CALL carried: the
    /// sidecar is healthy and the request is not one the app accepts.
    /// Valid only in answer to a CALL that asked for `route`
    /// (route_prefetch, or handle_render with a route section).
    route_declined = 0x02,
    /// Answer to a handle_render CALL with a route section: the named
    /// operation's `route` declined and another operation's accepted.
    /// The data is that operation's route_prefetch result; the server
    /// carries on as after a route_prefetch CALL.
    rerouted = 0x03,
};

/// How a worker's run failed, as its failure operation is told: the
/// `ended` of the data it is given, by `@tagName` (`failure_body_build`
/// in `pending_dispatch.zig`; the SDK's `WorkerFailure.ended`).
/// `threw`: the worker's function threw, or answered with something
/// the server could not take (`WorkerResult` refused, an operation it
/// does not name, more than `worker_queries_max` queries). `no_answer`:
/// no answer came before its timeout, its process ended first, or the
/// server stopped while it ran. `operation_failed`: it returned and
/// named an operation, which did not commit; what the worker did
/// outside happened, only its record failed. The values start at 1 so
/// that a zeroed byte is no end.
pub const WorkerEnded = enum(u8) {
    threw = 1,
    no_answer = 2,
    operation_failed = 3,
};

/// The data a worker's failure operation is given, around the body
/// that was dispatched:
///
///   {"worker":"<name>","ended":"<WorkerEnded tag>","data":<body>}
///
/// and, when the run named an operation that did not commit (`ended`
/// is `operation_failed`), what it named, before the closing brace:
///
///   ,"named":{"operation":"<name>","id":"<32 hex>","data":<data>}
///
/// A worker's and an operation's name are ASCII the scanner checked,
/// an `ended` is a tag and the id is hex, so none is escaped. Both
/// data are JSON, checked where they entered the server
/// (`json_check.zig`), so the body always parses.
/// `worker_failure_body_max` is the most bytes of all of it, derived
/// here from the two envelopes' literal bytes, the longest `ended`,
/// the longest names, a dispatch's args less their 16-byte id, and a
/// worker's most data. What it bounds: the body of the operation
/// submitted for a failed run, which the server writes into a message.
/// Who keeps the room: the framework sizes a project's message for it
/// when the project has a worker (`app.zig`); no project setting
/// changes for it. The SDK reads it from the vectors.
pub const worker_failure_envelope = "{\"worker\":\"\",\"ended\":\"\",\"data\":}";
pub const worker_failure_named_envelope = ",\"named\":{\"operation\":\"\",\"id\":\"\",\"data\":}";

/// The longest name an operation can have: the scanner's bound
/// (`operation_name_valid` in `annotation_scanner.zig`), which a
/// project's names are asserted against where the failure body is
/// built (`server_workers.zig`). The longest worker name is
/// `worker_name_max`.
pub const operation_name_max = 255;

/// The hex digits of a u128 id in the failure body.
pub const worker_failure_id_hex_size = 32;

pub const worker_failure_ended_longest: usize = longest: {
    var longest: usize = 0;
    for (std.meta.fieldNames(WorkerEnded)) |name| longest = @max(longest, name.len);
    break :longest longest;
};

pub const worker_failure_body_max: u32 = worker_failure_envelope.len +
    worker_failure_ended_longest + worker_name_max + (worker_args_max - 16) +
    worker_failure_named_envelope.len + operation_name_max + worker_failure_id_hex_size +
    worker_result_max;

comptime {
    // The bytes the envelopes add, counted by hand once, so that a
    // change to them is seen: 32 and 41.
    assert(worker_failure_envelope.len == 32);
    assert(worker_failure_named_envelope.len == 41);
    assert(worker_failure_ended_longest == "operation_failed".len);
    assert(worker_failure_body_max == 8_616);
    // Its length goes on the wire in two bytes, as any body's.
    assert(worker_failure_body_max <= std.math.maxInt(u16));
    assert(worker_failure_body_max > worker_result_max);
    // Every tag's byte is one the wire can say and not zero.
    for (std.enums.values(WorkerEnded)) |ended| assert(@intFromEnum(ended) != 0);
}

/// Query mode — single row or array.
/// Named to match the PrefetchDb API: db.query() and db.queryAll().
pub const QueryMode = enum(u8) {
    query = 0x00, // row_count is 0 (null) or 1
    query_all = 0x01, // row_count is 0..N
};

// =====================================================================
// Row format — serialize / deserialize
// =====================================================================

/// Column descriptor: its name, and no type (each value carries its
/// own, `TypeTag`).
/// Name is a slice into the frame buffer — aliases recv_buf.
/// Consume before the buffer is reused.
pub const Column = struct {
    name: []const u8,
};

comptime {
    assert(column_name_max <= std.math.maxInt(u16));
    // The one limit is the length's own: what it can say.
    assert(cell_value_max == std.math.maxInt(u16));
    // A value at the limit, with its tag and length, fits a frame
    // several times over: a row set of one fits any CALL's rows.
    assert(1 + 2 + cell_value_max < frame_max / 2);
}

/// A typed value in a row.
pub const Value = union(TypeTag) {
    integer: i64,
    float: f64,
    text: []const u8,
    blob: []const u8,
    null: void,
};

/// Write a row set header (columns) into buf at pos.
/// Returns the new position, or null if buffer too small.
pub fn write_row_set_header(buf: []u8, columns: []const Column) ?usize {
    var pos: usize = 0;

    // Column count.
    if (pos + 2 > buf.len) return null;
    assert(columns.len <= columns_max);
    std.mem.writeInt(u16, buf[pos..][0..2], @intCast(columns.len), .big);
    pos += 2;

    // Column descriptors.
    for (columns) |col| {
        assert(col.name.len <= column_name_max);
        if (pos + 2 + col.name.len > buf.len) return null;
        std.mem.writeInt(u16, buf[pos..][0..2], @intCast(col.name.len), .big);
        pos += 2;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..col.name.len], col.name);
        pos += col.name.len;
    }

    return pos;
}

/// Write the row count at the given position.
/// Returns the new position, or null if buffer too small.
pub fn write_row_count(buf: []u8, pos: usize, count: u32) ?usize {
    if (pos + 4 > buf.len) return null;
    std.mem.writeInt(u32, buf[pos..][0..4], count, .big);
    return pos + 4;
}

/// Write a single value into buf at pos: its type tag, then its bytes.
/// Returns the new position, or null if buffer too small.
pub fn write_value(buf: []u8, pos_in: usize, value: Value) ?usize {
    var pos = pos_in;
    if (pos + 1 > buf.len) return null;
    buf[pos] = @intFromEnum(value);
    pos += 1;
    switch (value) {
        .integer => |v| {
            if (pos + 8 > buf.len) return null;
            std.mem.writeInt(i64, buf[pos..][0..8], v, .little);
            pos += 8;
        },
        .float => |v| {
            if (pos + 8 > buf.len) return null;
            std.mem.writeInt(u64, buf[pos..][0..8], @bitCast(v), .little);
            pos += 8;
        },
        .text => |v| {
            assert(v.len <= cell_value_max);
            if (pos + 2 + v.len > buf.len) return null;
            std.mem.writeInt(u16, buf[pos..][0..2], @intCast(v.len), .big);
            pos += 2;
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..v.len], v);
            pos += v.len;
        },
        .blob => |v| {
            assert(v.len <= cell_value_max);
            if (pos + 2 + v.len > buf.len) return null;
            std.mem.writeInt(u16, buf[pos..][0..2], @intCast(v.len), .big);
            pos += 2;
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..v.len], v);
            pos += v.len;
        },
        .null => {},
    }
    return pos;
}

/// Read a row set header from buf at pos. Columns are slices into buf.
/// Returns columns and new position, or null on malformed input.
pub fn read_row_set_header(
    buf: []const u8,
    pos_in: usize,
) ?struct { columns: [columns_max]Column, count: u16, pos: usize } {
    var pos = pos_in;
    if (pos + 2 > buf.len) return null;
    const col_count = std.mem.readInt(u16, buf[pos..][0..2], .big);
    pos += 2;
    if (col_count > columns_max) return null;

    var columns: [columns_max]Column = undefined;
    for (0..col_count) |i| {
        if (pos + 2 > buf.len) return null;
        const name_len = std.mem.readInt(u16, buf[pos..][0..2], .big);
        pos += 2;
        if (name_len > column_name_max) return null;
        if (pos + name_len > buf.len) return null;
        columns[i] = .{ .name = buf[pos..][0..name_len] };
        pos += name_len;
    }

    return .{ .columns = columns, .count = col_count, .pos = pos };
}

/// Read the row count at the given position.
pub fn read_row_count(buf: []const u8, pos: usize) ?struct { count: u32, pos: usize } {
    if (pos + 4 > buf.len) return null;
    const count = std.mem.readInt(u32, buf[pos..][0..4], .big);
    return .{ .count = count, .pos = pos + 4 };
}

/// Read a single value from buf at pos: its type tag, then the bytes
/// the tag gives it. Null on a tag that is not a `TypeTag`, or bytes
/// cut short.
pub fn read_value(
    buf: []const u8,
    pos_in: usize,
) ?struct { value: Value, pos: usize } {
    var pos = pos_in;
    if (pos + 1 > buf.len) return null;
    const type_tag = std.meta.intToEnum(TypeTag, buf[pos]) catch return null;
    pos += 1;
    switch (type_tag) {
        .integer => {
            if (pos + 8 > buf.len) return null;
            const v = std.mem.readInt(i64, buf[pos..][0..8], .little);
            pos += 8;
            return .{ .value = .{ .integer = v }, .pos = pos };
        },
        .float => {
            if (pos + 8 > buf.len) return null;
            const v: f64 = @bitCast(std.mem.readInt(u64, buf[pos..][0..8], .little));
            pos += 8;
            return .{ .value = .{ .float = v }, .pos = pos };
        },
        .text => {
            if (pos + 2 > buf.len) return null;
            const len = std.mem.readInt(u16, buf[pos..][0..2], .big);
            pos += 2;
            if (len > cell_value_max) return null;
            if (pos + len > buf.len) return null;
            const v = buf[pos..][0..len];
            pos += len;
            return .{ .value = .{ .text = v }, .pos = pos };
        },
        .blob => {
            if (pos + 2 > buf.len) return null;
            const len = std.mem.readInt(u16, buf[pos..][0..2], .big);
            pos += 2;
            if (len > cell_value_max) return null;
            if (pos + len > buf.len) return null;
            const v = buf[pos..][0..len];
            pos += len;
            return .{ .value = .{ .blob = v }, .pos = pos };
        },
        .null => {
            return .{ .value = .{ .null = {} }, .pos = pos };
        },
    }
}

// =====================================================================
// CALL/RESULT frame builders — server-side
// =====================================================================

/// Write the CALL frame header into buf. Returns the byte offset
/// after the header — the caller writes args starting here.
/// Layout: [tag: u8][request_id: u64 BE][name_len: u16 BE][name]
///
/// Zero-copy: the caller builds args directly into buf after the
/// header. No intermediate args buffer, no double copy.
pub fn write_call_header(buf: []u8, request_id: u64, function_name: []const u8) usize {
    assert(function_name.len <= function_name_max);
    const header_len = 1 + 8 + 2 + function_name.len;
    assert(header_len <= buf.len);
    var pos: usize = 0;
    buf[pos] = @intFromEnum(CallTag.call);
    pos += 1;
    std.mem.writeInt(u64, buf[pos..][0..8], request_id, .big);
    pos += 8;
    std.mem.writeInt(u16, buf[pos..][0..2], @intCast(function_name.len), .big);
    pos += 2;
    stdx.copy_disjoint(.exact, u8, buf[pos..][0..function_name.len], function_name);
    pos += function_name.len;
    return pos;
}

/// Build a CALL frame in buf. Returns the payload length.
/// Layout: [tag: u8][request_id: u64 BE][name_len: u16 BE][name][args...]
pub fn build_call(buf: []u8, request_id: u64, function_name: []const u8, args: []const u8) ?usize {
    assert(function_name.len <= function_name_max);
    const total = 1 + 8 + 2 + function_name.len + args.len;
    if (total > buf.len) return null;
    if (total > frame_max) return null;

    var pos: usize = 0;
    buf[pos] = @intFromEnum(CallTag.call);
    pos += 1;
    std.mem.writeInt(u64, buf[pos..][0..8], request_id, .big);
    pos += 8;
    std.mem.writeInt(u16, buf[pos..][0..2], @intCast(function_name.len), .big);
    pos += 2;
    stdx.copy_disjoint(.exact, u8, buf[pos..][0..function_name.len], function_name);
    pos += function_name.len;
    if (args.len > 0) {
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..args.len], args);
        pos += args.len;
    }
    return pos;
}

/// The operation's context: the CALLs that start or continue an
/// operation (route_prefetch, submitted_prefetch, handle_render) begin
/// their args with it, the same bytes in every CALL of one operation,
/// whether it takes one round trip or two and however long it waits
/// for the mutation turn:
///
///   [now_ms: u64 BE][visitor: u128 LE][user: u128 LE][seed: 32]
///   [dispatch_page: u128 LE][dispatch_order: u32 BE]
///
/// `now_ms`, the operation's time: what the handler's phases are given
/// as `now`, milliseconds since the Unix epoch, as `Date.now()` returns
/// them, taken from the server's clock when the operation took its
/// pipeline slot (`PipelineSlot.now_ms` in `server.zig`). Eight bytes,
/// unsigned: the wall clock of a running server is past the epoch, and
/// a u64 of milliseconds says any time it can. The SDK reads it as a
/// number, exact to 2^53 ms (the year 287,396), and refuses a CALL
/// whose time is past that, or zero. It is not an ordering. The wall
/// clock may step back between two operations (an administrator, NTP),
/// and the time is what the clock said, not clamped to the last one: a
/// clamped clock is still wrong after a bad jump is corrected. Only
/// what is true is asserted: it is positive, and fits the wire type.
///
/// `visitor` and `user`, who is asking: the ids the request's cookie
/// holds, resolved by the server once per request
/// (`StateMachine.resolve_identity`), given as `visitor` and `user`.
/// Sixteen bytes each, little-endian as every id of a CALL. The visitor
/// of a request is never zero; its user is zero when nobody is signed
/// in. An operation a worker's end submitted and a cron's run have no
/// browser: both are zero, and the SDK gives null for each. A visitor of zero with a user
/// is never written, and the SDK refuses it.
///
/// `seed`, the operation's randomness: 32 bytes, from which every
/// random value its handlers draw is derived by name
/// (`handler_random.zig`, `docs/internal/decision-handler-random.md`).
/// Taken with the operation's reference (`server_failures.zig`,
/// `slot_reference_take`), the same in every CALL of the operation; a
/// submitted operation and a cron's run have their own, as they have
/// their own time. Never all zeros: a CALL with one is refused, as a time of zero
/// is. A recorded CALL holds it, so a kept input reproduces the values
/// drawn from it.
///
/// `dispatch`, the order of dispatch (protocol 20): the page and order a
/// call from the browser's engine states in its `Kissly-Request` header
/// (`http.Dispatch`), the page 16 bytes little-endian as an id, the
/// order 4 bytes big-endian as a length. Zero both for a request
/// without the header (a navigation, a form), for a submitted operation
/// and a cron's run, which have no browser, and for a live page
/// rendered again, which no call asked for (`Server.operation_context`).
/// Both zero or neither; with no visitor, both zero. Otherwise the CALL
/// is refused, as a time of zero is. The SDK gives it as `ctx.dispatch`,
/// null when zero. It is in the CALL, so a recorded CALL replays with
/// it; it is not in the log.
///
/// Why 92 bytes and fixed (72 before protocol 20): every CALL of an operation carries the same
/// values, so one writer and one reader serve them all, and the
/// rest of each CALL's args starts at the same offset. The ids are
/// sent whole and not as the cookie: the sidecar never sees the
/// cookie's bytes or its signature, only who it names. 64 bytes more
/// in a frame of `frame_max` (262,144) is what handle_render's room
/// for rows gives up (`sidecar_dispatch.zig`, `rows_max`).
///
/// A worker's own CALL (the worker region) does not carry it: a worker
/// function is not a phase of an operation, and reads the real clock
/// and the platform's randomness.
pub const operation_context_size = 8 + 16 + 16 + handler_random.seed_size + 16 + 4;

/// What the operation's context says. Named fields: the two ids are
/// integers a caller could swap.
pub const OperationContext = struct {
    now_ms: i64,
    visitor: u128,
    user: u128,
    seed: handler_random.Seed,
    dispatch: http.Dispatch,
};

comptime {
    assert(operation_context_size == 92);
    assert(handler_random.seed_size == 32);
}

/// Write the operation's context at the start of a CALL's args.
/// Returns the bytes written.
pub fn operation_context_write(buf: []u8, context: *const OperationContext) usize {
    assert(context.now_ms > 0);
    assert(buf.len >= operation_context_size);
    // A user only with a visitor: who is signed in is on some browser.
    if (context.visitor == 0) assert(context.user == 0);
    assert(context.dispatch.valid());
    // An order of dispatch only with a browser: a call is a page's.
    if (context.visitor == 0) assert(context.dispatch.page == 0);
    std.mem.writeInt(u64, buf[0..8], @intCast(context.now_ms), .big);
    std.mem.writeInt(u128, buf[8..24], context.visitor, .little);
    std.mem.writeInt(u128, buf[24..40], context.user, .little);
    buf[40..72].* = context.seed;
    std.mem.writeInt(u128, buf[72..88], context.dispatch.page, .little);
    std.mem.writeInt(u32, buf[88..92], context.dispatch.order, .big);
    return operation_context_size;
}

/// The operation's context at the start of a CALL's args, or null when
/// the args are too short to hold one or it is not one
/// `operation_context_write` writes: a time of zero or past
/// `maxInt(i64)`, a user with no visitor, a seed of zeros, a page of
/// dispatch with no order or an order with no page, or an order of
/// dispatch with no visitor.
pub fn operation_context_read(args: []const u8) ?OperationContext {
    if (args.len < operation_context_size) return null;
    const now_ms = std.mem.readInt(u64, args[0..8], .big);
    if (now_ms == 0) return null;
    if (now_ms > std.math.maxInt(i64)) return null;
    const context: OperationContext = .{
        .now_ms = @intCast(now_ms),
        .visitor = std.mem.readInt(u128, args[8..24], .little),
        .user = std.mem.readInt(u128, args[24..40], .little),
        .seed = args[40..72].*,
        .dispatch = .{
            .page = std.mem.readInt(u128, args[72..88], .little),
            .order = std.mem.readInt(u32, args[88..92], .big),
        },
    };
    if (context.visitor == 0 and context.user != 0) return null;
    if (std.mem.allEqual(u8, &context.seed, 0)) return null;
    if (!context.dispatch.valid()) return null;
    if (context.visitor == 0 and context.dispatch.page != 0) return null;
    return context;
}

test "operation context: written and read back; what is not one is refused" {
    var buf: [operation_context_size]u8 = undefined;
    const seed: handler_random.Seed = .{0x5e} ** handler_random.seed_size;
    for ([_]i64{ 1, 1_765_000_000_123, std.math.maxInt(i64) }) |now_ms| {
        const context: OperationContext = .{
            .now_ms = now_ms,
            .visitor = 9,
            .user = 0,
            .seed = seed,
            .dispatch = .{ .page = 0xabc, .order = std.math.maxInt(u32) },
        };
        try std.testing.expectEqual(@as(usize, 92), operation_context_write(&buf, &context));
        try std.testing.expectEqual(@as(?OperationContext, context), operation_context_read(&buf));
    }
    // A submitted operation or a cron's run: no visitor, no user, and
    // a seed of its own.
    const none: OperationContext = .{
        .now_ms = 5,
        .visitor = 0,
        .user = 0,
        .seed = seed,
        .dispatch = http.Dispatch.none,
    };
    _ = operation_context_write(&buf, &none);
    try std.testing.expectEqual(@as(?OperationContext, none), operation_context_read(&buf));

    // The time big-endian, as every length of a frame; the ids
    // little-endian, as every id of a CALL; the seed as it is.
    var seed_counting: handler_random.Seed = undefined;
    for (&seed_counting, 0..) |*byte, index| byte.* = @intCast(index + 0x40);
    _ = operation_context_write(&buf, &.{
        .now_ms = 0x0102_0304_0506_0708,
        .visitor = 0x11,
        .user = 0x22,
        .seed = seed_counting,
        .dispatch = .{ .page = 0x33, .order = 0x0102_0304 },
    });
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, buf[0..8]);
    try std.testing.expectEqualSlices(u8, &(.{0x11} ++ .{0} ** 15), buf[8..24]);
    try std.testing.expectEqualSlices(u8, &(.{0x22} ++ .{0} ** 15), buf[24..40]);
    try std.testing.expectEqualSlices(u8, &seed_counting, buf[40..72]);
    try std.testing.expectEqualSlices(u8, &(.{0x33} ++ .{0} ** 15), buf[72..88]);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, buf[88..92]);

    try std.testing.expectEqual(@as(?OperationContext, null), operation_context_read(buf[0..91]));
    // A page of dispatch with no order, and an order with no page.
    var half = buf;
    @memset(half[88..92], 0);
    try std.testing.expectEqual(@as(?OperationContext, null), operation_context_read(&half));
    half = buf;
    @memset(half[72..88], 0);
    try std.testing.expectEqual(@as(?OperationContext, null), operation_context_read(&half));
    @memset(half[88..92], 0);
    try std.testing.expect(operation_context_read(&half) != null);
    // An order of dispatch with no visitor: no browser called.
    var no_browser = buf;
    @memset(no_browser[8..40], 0);
    try std.testing.expectEqual(@as(?OperationContext, null), operation_context_read(&no_browser));
    @memset(no_browser[72..92], 0);
    try std.testing.expect(operation_context_read(&no_browser) != null);
    // A seed of zeros: no operation's.
    var unseeded = buf;
    @memset(unseeded[40..72], 0);
    try std.testing.expectEqual(@as(?OperationContext, null), operation_context_read(&unseeded));
    unseeded[71] = 1;
    try std.testing.expect(operation_context_read(&unseeded) != null);
    // A user with no visitor.
    @memset(buf[8..24], 0);
    try std.testing.expectEqual(@as(?OperationContext, null), operation_context_read(&buf));
    @memset(buf[24..40], 0);
    std.mem.writeInt(u64, buf[0..8], 0, .big);
    try std.testing.expectEqual(@as(?OperationContext, null), operation_context_read(&buf));
    std.mem.writeInt(u64, buf[0..8], @as(u64, std.math.maxInt(i64)) + 1, .big);
    try std.testing.expectEqual(@as(?OperationContext, null), operation_context_read(&buf));
}

/// The bytes of a RESULT frame before its data: the tag, the request
/// id and the flag (`build_result`; `parse_sidecar_frame` takes the
/// first two, `parse_result_payload` the third). What a RESULT's data
/// can hold is what is left of the frame: `frame_max` minus these 10,
/// 262,134 bytes, which sizes the server's slot buffer for a handle
/// answer (`handle_answer_max` in `sidecar_answer.zig`). A frame
/// shorter than this is not a RESULT; the parsers refuse it.
pub const result_prefix_size = 1 + 8 + 1;

/// Build a RESULT frame in buf. Returns the payload length.
/// Layout: [tag: 0x11][request_id: u64 BE][flag: u8][data...]
/// Mirrors build_call for the response direction.
pub fn build_result(buf: []u8, request_id: u64, flag: ResultFlag, data: []const u8) ?usize {
    const total = result_prefix_size + data.len;
    if (total > buf.len) return null;
    if (total > frame_max) return null;

    var pos: usize = 0;
    buf[pos] = @intFromEnum(CallTag.result);
    pos += 1;
    std.mem.writeInt(u64, buf[pos..][0..8], request_id, .big);
    pos += 8;
    buf[pos] = @intFromEnum(flag);
    pos += 1;
    if (data.len > 0) {
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..data.len], data);
        pos += data.len;
    }
    assert(pos == total);
    return pos;
}

/// The bytes of a QUERY_RESULT before its row set: tag, request id and
/// query id.
pub const query_result_header_size = 1 + 8 + 2;

/// Write a QUERY_RESULT's header into buf. Returns the offset after it,
/// where the row set lies: a caller that writes the rows there first
/// (`worker_dispatch.zig`) copies nothing.
pub fn query_result_header_write(buf: []u8, request_id: u64, query_id: u16) usize {
    assert(buf.len >= query_result_header_size);
    var pos: usize = 0;
    buf[pos] = @intFromEnum(CallTag.query_result);
    pos += 1;
    std.mem.writeInt(u64, buf[pos..][0..8], request_id, .big);
    pos += 8;
    std.mem.writeInt(u16, buf[pos..][0..2], query_id, .big);
    pos += 2;
    assert(pos == query_result_header_size);
    return pos;
}

/// Build a QUERY_RESULT frame in buf. Returns the payload length.
/// Layout: [tag: u8][request_id: u64 BE][query_id: u16 BE][row_set...]
pub fn build_query_result(buf: []u8, request_id: u64, query_id: u16, row_set: []const u8) ?usize {
    const total = query_result_header_size + row_set.len;
    if (total > buf.len) return null;
    if (total > frame_max) return null;

    var pos = query_result_header_write(buf, request_id, query_id);
    if (row_set.len > 0) {
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..row_set.len], row_set);
        pos += row_set.len;
    }
    return pos;
}

/// Parse a frame received from the sidecar. Returns the tag, request_id,
/// and payload (everything after tag + request_id).
pub const SidecarFrame = struct {
    tag: CallTag,
    request_id: u64,
    payload: []const u8,
};

pub fn parse_sidecar_frame(frame: []const u8) ?SidecarFrame {
    if (frame.len < 9) return null; // tag(1) + request_id(8)
    const tag = std.meta.intToEnum(CallTag, frame[0]) catch return null;
    if (tag != .result and tag != .query) return null; // sidecar only sends these
    const request_id = std.mem.readInt(u64, frame[1..9], .big);
    return .{
        .tag = tag,
        .request_id = request_id,
        .payload = frame[9..],
    };
}

/// Parse a RESULT payload — flag byte + result data.
pub const ResultPayload = struct {
    flag: ResultFlag,
    data: []const u8,
};

pub fn parse_result_payload(payload: []const u8) ?ResultPayload {
    if (payload.len < 1) return null;
    const flag = std.meta.intToEnum(ResultFlag, payload[0]) catch return null;
    return .{
        .flag = flag,
        .data = payload[1..],
    };
}

/// A worker's RESULT, after its tag and request id (protocol 16). The
/// run's result is the operation it names, not a value:
///
///   success  [flag: 0x00][operation: u16 BE]
///            operation == 0 (root): nothing follows; the run named none.
///            operation != 0: [id: u128 LE][data: JSON, 2 to worker_result_max bytes]
///   failure  [flag: 0x01][text: 0 to worker_result_max bytes]
///
/// The operation crosses as its value, as a CALL's does; READY's
/// registry checksum is what makes the two sides agree on the values.
/// Whether the value names an operation, and one this worker's source
/// names, is the server's check (`Workers.run_take`), not the wire's.
/// A worker is never asked to route: `route_declined` and `rerouted`
/// are not a worker's flags. The worker process writes it
/// (`worker_host.ts`); the simulated one with `build_worker_result`.
pub const WorkerResult = union(enum) {
    /// The run returned having named no operation.
    none,
    /// The run named one operation, with the id and data it gave it.
    named: struct { operation: OperationValue, id: u128, data: []const u8 },
    /// The run threw: its text, for the log and the failure record.
    threw: []const u8,
};

/// A named result's bytes before its data: flag, operation, id.
const worker_result_named_prefix_size = 1 + 2 + 16;
/// The least data a named result carries: `{}`.
const worker_result_data_min = 2;

/// The most bytes of a worker's RESULT payload: a named one at the
/// most data. A failure's is shorter.
pub const worker_result_payload_max = worker_result_named_prefix_size + worker_result_max;

comptime {
    assert(worker_result_payload_max == 4_115);
    assert(1 + worker_result_max < worker_result_payload_max);
    assert(worker_result_data_min <= worker_result_max);
}

/// Null: not a worker's RESULT. A flag a worker cannot give, a success
/// shorter than its operation, bytes after an operation of 0, a named
/// one with its id cut short, data under 2 bytes or over
/// `worker_result_max`, a failure's text over `worker_result_max`. A
/// result over a limit is refused, never cut: half a document is not
/// what the worker gave.
pub fn parse_worker_result(payload: []const u8) ?WorkerResult {
    if (payload.len < 1) return null;
    const flag = std.meta.intToEnum(ResultFlag, payload[0]) catch return null;
    switch (flag) {
        .success => {},
        .failure => {
            const text = payload[1..];
            if (text.len > worker_result_max) return null;
            return .{ .threw = text };
        },
        .route_declined, .rerouted => return null,
    }
    if (payload.len < 1 + 2) return null;
    const operation = std.mem.readInt(OperationValue, payload[1..3], .big);
    if (operation == 0) {
        if (payload.len != 1 + 2) return null;
        return .none;
    }
    if (payload.len < worker_result_named_prefix_size + worker_result_data_min) return null;
    const data = payload[worker_result_named_prefix_size..];
    assert(data.len >= worker_result_data_min);
    if (data.len > worker_result_max) return null;
    return .{ .named = .{
        .operation = operation,
        .id = std.mem.readInt(u128, payload[3..19], .little),
        .data = data,
    } };
}

/// Write a worker's RESULT payload (from its flag on) into `buf`, and
/// return its length. The result must be one `parse_worker_result`
/// takes: asserted, not refused, as the caller made it.
pub fn build_worker_result(buf: []u8, result: WorkerResult) usize {
    const size: usize = switch (result) {
        .none => written: {
            assert(buf.len >= 1 + 2);
            buf[0] = @intFromEnum(ResultFlag.success);
            std.mem.writeInt(OperationValue, buf[1..3], 0, .big);
            break :written 1 + 2;
        },
        .named => |named| written: {
            assert(named.operation != 0);
            assert(named.data.len >= worker_result_data_min);
            assert(named.data.len <= worker_result_max);
            const named_size = worker_result_named_prefix_size + named.data.len;
            assert(buf.len >= named_size);
            buf[0] = @intFromEnum(ResultFlag.success);
            std.mem.writeInt(OperationValue, buf[1..3], named.operation, .big);
            std.mem.writeInt(u128, buf[3..19], named.id, .little);
            const data_target = buf[worker_result_named_prefix_size..named_size];
            stdx.copy_disjoint(.exact, u8, data_target, named.data);
            break :written named_size;
        },
        .threw => |text| written: {
            assert(text.len <= worker_result_max);
            assert(buf.len >= 1 + text.len);
            buf[0] = @intFromEnum(ResultFlag.failure);
            if (text.len > 0) stdx.copy_disjoint(.exact, u8, buf[1..][0..text.len], text);
            break :written 1 + text.len;
        },
    };
    assert(size <= worker_result_payload_max);
    // Pair assertion: what is written is read back as the same kind.
    const parsed = parse_worker_result(buf[0..size]).?;
    assert(std.meta.activeTag(parsed) == std.meta.activeTag(result));
    return size;
}

/// Parse a QUERY payload — sql + params.
pub const QueryPayload = struct {
    query_id: u16,
    sql: []const u8,
    mode: QueryMode,
    params_buf: []const u8,
    param_count: u8,
};

pub fn parse_query_payload(payload: []const u8) ?QueryPayload {
    var pos: usize = 0;
    // query_id: u16 BE — identifies this query within the CALL.
    // Echoed in QUERY_RESULT for Promise.all() support.
    if (pos + 2 > payload.len) return null;
    const query_id = std.mem.readInt(u16, payload[pos..][0..2], .big);
    pos += 2;
    if (pos + 2 > payload.len) return null;
    const sql_len = std.mem.readInt(u16, payload[pos..][0..2], .big);
    pos += 2;
    if (pos + sql_len > payload.len) return null;
    const sql = payload[pos..][0..sql_len];
    pos += sql_len;
    if (pos >= payload.len) return null;
    const mode = std.meta.intToEnum(QueryMode, payload[pos]) catch return null;
    pos += 1;
    if (pos >= payload.len) return null;
    const param_count = payload[pos];
    pos += 1;
    return .{
        .query_id = query_id,
        .sql = sql,
        .mode = mode,
        .params_buf = payload[pos..],
        .param_count = param_count,
    };
}

// =====================================================================
// Tests — fixed-input unit tests
// =====================================================================

test "row set header round trip" {
    var buf: [1024]u8 = undefined;
    const columns = [_]Column{
        .{ .name = "id" },
        .{ .name = "name" },
        .{ .name = "description" },
    };

    const write_pos = write_row_set_header(&buf, &columns) orelse unreachable;
    const result = read_row_set_header(&buf, 0) orelse unreachable;

    try std.testing.expectEqual(@as(u16, 3), result.count);
    try std.testing.expectEqual(write_pos, result.pos);
    try std.testing.expectEqualStrings("id", result.columns[0].name);
    try std.testing.expectEqualStrings("name", result.columns[1].name);
    try std.testing.expectEqualStrings("description", result.columns[2].name);
}

test "value round trip — integer" {
    var buf: [64]u8 = undefined;
    const pos = write_value(&buf, 0, .{ .integer = -42 }) orelse unreachable;
    const result = read_value(&buf, 0) orelse unreachable;
    try std.testing.expectEqual(@as(i64, -42), result.value.integer);
    try std.testing.expectEqual(pos, result.pos);
}

test "value round trip — float" {
    var buf: [64]u8 = undefined;
    const pos = write_value(&buf, 0, .{ .float = 3.14 }) orelse unreachable;
    const result = read_value(&buf, 0) orelse unreachable;
    try std.testing.expectEqual(@as(f64, 3.14), result.value.float);
    try std.testing.expectEqual(pos, result.pos);
}

test "value round trip — text" {
    var buf: [64]u8 = undefined;
    const pos = write_value(&buf, 0, .{ .text = "hello" }) orelse unreachable;
    const result = read_value(&buf, 0) orelse unreachable;
    try std.testing.expectEqualStrings("hello", result.value.text);
    try std.testing.expectEqual(pos, result.pos);
}

test "value round trip — blob" {
    var buf: [64]u8 = undefined;
    const data = &[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    const pos = write_value(&buf, 0, .{ .blob = data }) orelse unreachable;
    const result = read_value(&buf, 0) orelse unreachable;
    try std.testing.expectEqualSlices(u8, data, result.value.blob);
    try std.testing.expectEqual(pos, result.pos);
}

test "value round trip — null" {
    var buf: [64]u8 = undefined;
    const pos = write_value(&buf, 0, .{ .null = {} }) orelse unreachable;
    try std.testing.expectEqual(@as(usize, 1), pos); // null is its tag alone
    const result = read_value(&buf, 0) orelse unreachable;
    try std.testing.expect(result.value == .null);
    try std.testing.expectEqual(@as(usize, 1), result.pos);
}

test "full row set round trip" {
    // A column's values need not share a type: NULL after text, text
    // after NULL, a float after an integer.
    var buf: [4096]u8 = undefined;
    const columns = [_]Column{
        .{ .name = "id" },
        .{ .name = "name" },
        .{ .name = "price" },
    };
    const rows = [_][3]Value{
        .{ .{ .integer = 1 }, .{ .text = "Widget" }, .{ .null = {} } },
        .{ .{ .integer = 2 }, .{ .null = {} }, .{ .integer = 1999 } },
        .{ .{ .integer = 3 }, .{ .text = "" }, .{ .float = 19.5 } },
    };

    var pos = write_row_set_header(&buf, &columns) orelse unreachable;
    pos = write_row_count(&buf, pos, rows.len) orelse unreachable;
    for (rows) |row| {
        for (row) |value| pos = write_value(&buf, pos, value) orelse unreachable;
    }

    const hdr = read_row_set_header(&buf, 0) orelse unreachable;
    try std.testing.expectEqual(@as(u16, 3), hdr.count);
    const rc = read_row_count(&buf, hdr.pos) orelse unreachable;
    try std.testing.expectEqual(@as(u32, rows.len), rc.count);

    var rpos = rc.pos;
    for (rows) |row| {
        for (row) |value| {
            const read = read_value(&buf, rpos) orelse unreachable;
            try std.testing.expectEqual(std.meta.activeTag(value), std.meta.activeTag(read.value));
            switch (value) {
                .integer => |v| try std.testing.expectEqual(v, read.value.integer),
                .float => |v| try std.testing.expectEqual(v, read.value.float),
                .text => |v| try std.testing.expectEqualStrings(v, read.value.text),
                .blob => |v| try std.testing.expectEqualSlices(u8, v, read.value.blob),
                .null => {},
            }
            rpos = read.pos;
        }
    }
    try std.testing.expectEqual(pos, rpos);
}

test "read rejects truncated header" {
    var buf = [_]u8{0x00}; // 1 byte, need at least 2
    try std.testing.expect(read_row_set_header(&buf, 0) == null);
}

test "read_value rejects invalid type tag" {
    var buf = [_]u8{ 0xFF, 0, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expect(read_value(&buf, 0) == null);
    buf[0] = 0x00;
    try std.testing.expect(read_value(&buf, 0) == null);
}

test "read rejects column count over max" {
    var buf: [64]u8 = undefined;
    std.mem.writeInt(u16, buf[0..2], columns_max + 1, .big);
    try std.testing.expect(read_row_set_header(&buf, 0) == null);
}

test "read_value rejects truncated text" {
    var buf: [5]u8 = undefined;
    buf[0] = @intFromEnum(TypeTag.text);
    std.mem.writeInt(u16, buf[1..3], 100, .big); // claims 100 bytes
    // but buffer only has 5 bytes total
    try std.testing.expect(read_value(&buf, 0) == null);
    // A tag with nothing after it.
    try std.testing.expect(read_value(buf[0..1], 0) == null);
}

test "cross-language row sets vector: the committed file, for the TS reader" {
    // Write a known row set to a file. The TS test (serde_test.ts) reads
    // the same file and verifies agreement. This is a direct cross-language
    // test — not transitive through the spec.
    //
    // Columns: id, name, price, data, score, note. Each value has its
    // own type: a column holds NULL in some rows and not in others, and
    // `price` an integer in two rows and a float in the third.
    // Row 1: id=42, name="Widget", price=-1, data=[0xDE,0xAD], score=3.14, note=NULL
    // Row 2: id=0, name="", price=999, data=[], score=-0.0, note="b"
    // Row 3: id=7, name=NULL, price=2.5, data=NULL, score=NULL, note=NULL
    // Row 4: id=8, name=NULL, price=NULL, data=NULL, score=NULL, note=a
    //   text of exactly `cell_value_max` bytes, byte i = 'a' + i % 26.

    const buf = try std.testing.allocator.alloc(u8, 1024 + cell_value_max);
    defer std.testing.allocator.free(buf);

    const note_at_limit = try std.testing.allocator.alloc(u8, cell_value_max);
    defer std.testing.allocator.free(note_at_limit);

    for (note_at_limit, 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast(index % 26));
    const columns = [_]Column{
        .{ .name = "id" },
        .{ .name = "name" },
        .{ .name = "price" },
        .{ .name = "data" },
        .{ .name = "score" },
        .{ .name = "note" },
    };
    const rows = [_][columns.len]Value{
        .{
            .{ .integer = 42 }, .{ .text = "Widget" },
            .{ .integer = -1 }, .{ .blob = &[_]u8{ 0xDE, 0xAD } },
            .{ .float = 3.14 }, .{ .null = {} },
        },
        .{
            .{ .integer = 0 },   .{ .text = "" },
            .{ .integer = 999 }, .{ .blob = "" },
            .{ .float = -0.0 },  .{ .text = "b" },
        },
        .{
            .{ .integer = 7 }, .{ .null = {} },
            .{ .float = 2.5 }, .{ .null = {} },
            .{ .null = {} },   .{ .null = {} },
        },
        .{
            .{ .integer = 8 }, .{ .null = {} },
            .{ .null = {} },   .{ .null = {} },
            .{ .null = {} },   .{ .text = note_at_limit },
        },
    };

    var pos = write_row_set_header(buf, &columns) orelse unreachable;
    pos = write_row_count(buf, pos, rows.len) orelse unreachable;
    for (rows) |row| {
        for (row) |value| pos = write_value(buf, pos, value) orelse unreachable;
    }

    try @import("vectors.zig").check("packages/vectors/row_sets.bin", .binary, buf[0..pos]);
}

test "cross-language primitives vector: type tags, constants, CRC spec, as committed" {
    // Generate primitives.json from Zig definitions. This is the source
    // of truth — not hand-written. CI asserts committed == generated.
    var buf: [4096]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const w = fbs.writer();

    w.writeAll("{\n") catch unreachable;

    // CRC spec.
    w.writeAll("  \"crc\": {\n") catch unreachable;
    w.writeAll("    \"algorithm\": \"CRC32-ISO-HDLC\",\n") catch unreachable;
    w.writeAll("    \"polynomial\": \"0xEDB88320\",\n") catch unreachable;
    w.writeAll(
        "    \"note\": \"Standard IEEE 802.3 / zlib CRC32. " ++
            "Same as Zig std.hash.crc.Crc32 and Node.js zlib.crc32()\"\n",
    ) catch unreachable;
    w.writeAll("  },\n") catch unreachable;

    // Endianness.
    w.writeAll("  \"endianness\": {\n") catch unreachable;
    w.writeAll("    \"lengths_and_ids\": \"big-endian\",\n") catch unreachable;
    w.writeAll("    \"row_data_integers\": \"little-endian\",\n") catch unreachable;
    w.writeAll("    \"shm_header_fields\": \"little-endian\"\n") catch unreachable;
    w.writeAll("  },\n") catch unreachable;

    // Type tags from enum.
    w.writeAll("  \"type_tags\": {") catch unreachable;
    {
        var first = true;
        inline for (@typeInfo(TypeTag).@"enum".fields) |f| {
            if (!first) w.writeAll(",") catch unreachable;
            first = false;
            w.print("\"{s}\":{d}", .{ f.name, f.value }) catch unreachable;
        }
    }
    w.writeAll("},\n") catch unreachable;

    // Call tags from enum.
    w.writeAll("  \"call_tags\": {") catch unreachable;
    {
        var first = true;
        inline for (@typeInfo(CallTag).@"enum".fields) |f| {
            if (!first) w.writeAll(",") catch unreachable;
            first = false;
            w.print("\"{s}\":{d}", .{ f.name, f.value }) catch unreachable;
        }
    }
    w.writeAll("},\n") catch unreachable;

    // Result flags.
    w.writeAll("  \"result_flags\": {") catch unreachable;
    {
        var first = true;
        inline for (@typeInfo(ResultFlag).@"enum".fields) |f| {
            if (!first) w.writeAll(",") catch unreachable;
            first = false;
            w.print("\"{s}\":{d}", .{ f.name, f.value }) catch unreachable;
        }
    }
    w.writeAll("},\n") catch unreachable;

    // Query modes.
    w.writeAll("  \"query_modes\": {") catch unreachable;
    {
        var first = true;
        inline for (@typeInfo(QueryMode).@"enum".fields) |f| {
            if (!first) w.writeAll(",") catch unreachable;
            first = false;
            w.print("\"{s}\":{d}", .{ f.name, f.value }) catch unreachable;
        }
    }
    w.writeAll("},\n") catch unreachable;

    // How a worker's run failed: the `ended` its failure operation is
    // given, by name.
    w.writeAll("  \"worker_ended\": {") catch unreachable;
    {
        var first = true;
        inline for (@typeInfo(WorkerEnded).@"enum".fields) |f| {
            if (!first) w.writeAll(",") catch unreachable;
            first = false;
            w.print("\"{s}\":{d}", .{ f.name, f.value }) catch unreachable;
        }
    }
    w.writeAll("},\n") catch unreachable;

    // A process's role, the last byte of READY.
    w.writeAll("  \"process_roles\": {") catch unreachable;
    {
        var first = true;
        inline for (@typeInfo(ProcessRole).@"enum".fields) |f| {
            if (!first) w.writeAll(",") catch unreachable;
            first = false;
            w.print("\"{s}\":{d}", .{ f.name, f.value }) catch unreachable;
        }
    }
    w.writeAll("},\n") catch unreachable;

    // The kind of an item of a render's list (protocol 19).
    w.writeAll("  \"item_kinds\": {") catch unreachable;
    {
        var first = true;
        inline for (@typeInfo(ItemKind).@"enum".fields) |f| {
            if (!first) w.writeAll(",") catch unreachable;
            first = false;
            w.print("\"{s}\":{d}", .{ f.name, f.value }) catch unreachable;
        }
    }
    w.writeAll("},\n") catch unreachable;

    // Constants.
    w.writeAll("  \"constants\": {") catch unreachable;
    w.print("\"frame_max\":{d},\"columns_max\":{d},\"column_name_max\":{d}," ++
        "\"cell_value_max\":{d},\"sql_max\":{d},\"writes_max\":{d}," ++
        "\"protocol_version\":{d},\"ready_frame_size\":{d}," ++
        "\"dispatches_per_handle_max\":{d},\"submitted_dispatches_max\":{d}," ++
        "\"worker_name_max\":{d}," ++
        "\"worker_args_max\":{d},\"worker_result_max\":{d}," ++
        "\"worker_queries_max\":{d},\"failure_text_max\":{d}," ++
        "\"queries_max\":{d},\"declarations_max\":{d}," ++
        // The default body limit (`http.body_max`): a project that sets
        // none has it, and the SDK refuses a route body over it at the
        // `route` that returned it, as the server does at the RESULT.
        "\"body_max_default\":{d}," ++
        // The most bytes of page a handle answer can carry: the page of
        // one line every form of answer delivers from a large response
        // buffer, the smallest of their budgets
        // (`http_response.answer_page_max`, 130,320). The CALL does not
        // say which form its request is answered in, so the SDK and the
        // server hold a page to this one number.
        "\"page_max\":{d}," ++
        // The bytes of the operation's context (time, visitor, user,
        // seed) that start the args of an operation's CALLs.
        "\"operation_context_size\":{d}," ++
        // The most worker processes, and the most bytes of the body a
        // failure operation is given (`{worker, ended, data}`).
        "\"worker_processes_max\":{d},\"worker_failure_body_max\":{d}," ++
        // The most items of a render's list, and how deep the JSON of a
        // js or signals item may nest.
        "\"items_max\":{d},\"json_depth_max\":{d}," ++
        // The most bytes of a placement's or a removal's selector.
        "\"selector_max\":{d}," ++
        // The largest buffer the server writes an answer from: what
        // bounds one event the browser's engine holds
        // (`packages/client/src/wire.js`, `eventSizeMax`).
        "\"response_large_max\":{d}", .{
        frame_max,
        columns_max,
        column_name_max,
        cell_value_max,
        sql_max,
        writes_max,
        protocol_version,
        ready_frame_size,
        dispatches_per_handle_max,
        submitted_dispatches_max,
        worker_name_max,
        worker_args_max,
        worker_result_max,
        worker_queries_max,
        failure_text_max,
        queries_max,
        declarations_max,
        @import("http.zig").body_max,
        @import("http_response.zig").answer_page_max,
        operation_context_size,
        worker_processes_max,
        worker_failure_body_max,
        items_max,
        @import("json_validate.zig").depth_max,
        selector_max,
        @import("http.zig").response_large_max,
    }) catch unreachable;
    w.writeAll("}\n") catch unreachable;

    w.writeAll("}\n") catch unreachable;

    const vectors = @import("vectors.zig");
    try vectors.check("packages/vectors/primitives.json", .text, fbs.getWritten());
}

test "registry checksum: comptime and runtime paths agree, order is by value" {
    // Declared out of value order on purpose.
    const Shuffled = enum(u16) { charlie = 7, alpha = 0, bravo = 3 };
    const entries = [_]RegistryEntry{
        .{ .name = "alpha", .value = 0 },
        .{ .name = "bravo", .value = 3 },
        .{ .name = "charlie", .value = 7 },
    };
    const expected = comptime registry_checksum(Shuffled);
    try std.testing.expectEqual(expected, registry_checksum_entries(&entries));

    // A renumbered or renamed operation changes the checksum.
    const Renumbered = enum(u16) { charlie = 7, alpha = 0, bravo = 4 };
    const Renamed = enum(u16) { charlie = 7, alpha = 0, brave = 3 };
    const Shorter = enum(u16) { alpha = 0, bravo = 3 };
    try std.testing.expect(expected != comptime registry_checksum(Renumbered));
    try std.testing.expect(expected != comptime registry_checksum(Renamed));
    try std.testing.expect(expected != comptime registry_checksum(Shorter));
}

test "CALL frame build and parse round trip" {
    var buf: [1024]u8 = undefined;
    const len = build_call(&buf, 42, "handle_create_product", "args_data") orelse unreachable;
    // Tag
    try std.testing.expectEqual(@as(u8, @intFromEnum(CallTag.call)), buf[0]);
    // Request ID (8 bytes BE)
    try std.testing.expectEqual(@as(u64, 42), std.mem.readInt(u64, buf[1..9], .big));
    // Function name length
    try std.testing.expectEqual(@as(u16, 21), std.mem.readInt(u16, buf[9..11], .big));
    // Function name
    try std.testing.expectEqualStrings("handle_create_product", buf[11..32]);
    // Args
    try std.testing.expectEqualStrings("args_data", buf[32..len]);
}

test "RESULT parse" {
    const payload = [_]u8{@intFromEnum(ResultFlag.success)} ++ "result_data".*;
    const result = parse_result_payload(&payload) orelse unreachable;
    try std.testing.expectEqual(ResultFlag.success, result.flag);
    try std.testing.expectEqualStrings("result_data", result.data);
}

test "RESULT parse — failure" {
    const payload = [_]u8{@intFromEnum(ResultFlag.failure)};
    const result = parse_result_payload(&payload) orelse unreachable;
    try std.testing.expectEqual(ResultFlag.failure, result.flag);
    try std.testing.expectEqual(@as(usize, 0), result.data.len);
}

test "sidecar frame parse — RESULT" {
    var buf: [64]u8 = undefined;
    buf[0] = @intFromEnum(CallTag.result);
    std.mem.writeInt(u64, buf[1..9], 99, .big);
    buf[9] = @intFromEnum(ResultFlag.success);
    stdx.copy_disjoint(.exact, u8, buf[10..14], "data");
    const frame = parse_sidecar_frame(buf[0..14]) orelse unreachable;
    try std.testing.expectEqual(CallTag.result, frame.tag);
    try std.testing.expectEqual(@as(u64, 99), frame.request_id);
    const result = parse_result_payload(frame.payload) orelse unreachable;
    try std.testing.expectEqual(ResultFlag.success, result.flag);
    try std.testing.expectEqualStrings("data", result.data);
}

test "sidecar frame parse — QUERY" {
    var buf: [64]u8 = undefined;
    buf[0] = @intFromEnum(CallTag.query);
    std.mem.writeInt(u64, buf[1..9], 7, .big);
    // query_id = 3
    std.mem.writeInt(u16, buf[9..11], 3, .big);
    // sql_len = 11, sql = "SELECT * .."
    const sql = "SELECT * ..";
    std.mem.writeInt(u16, buf[11..13], @intCast(sql.len), .big);
    stdx.copy_disjoint(.exact, u8, buf[13..24], sql);
    buf[24] = @intFromEnum(QueryMode.query); // mode
    buf[25] = 0; // param_count = 0
    const frame = parse_sidecar_frame(buf[0..26]) orelse unreachable;
    try std.testing.expectEqual(CallTag.query, frame.tag);
    const query = parse_query_payload(frame.payload) orelse unreachable;
    try std.testing.expectEqual(@as(u16, 3), query.query_id);
    try std.testing.expectEqualStrings("SELECT * ..", query.sql);
    try std.testing.expectEqual(QueryMode.query, query.mode);
    try std.testing.expectEqual(@as(u8, 0), query.param_count);
}

test "QUERY_RESULT frame build" {
    var buf: [64]u8 = undefined;
    const row_data = "row_set_bytes";
    const len = build_query_result(&buf, 7, 42, row_data) orelse unreachable;
    try std.testing.expectEqual(@as(u8, @intFromEnum(CallTag.query_result)), buf[0]);
    try std.testing.expectEqual(@as(u64, 7), std.mem.readInt(u64, buf[1..9], .big));
    try std.testing.expectEqual(@as(u16, 42), std.mem.readInt(u16, buf[9..11], .big));
    try std.testing.expectEqualStrings("row_set_bytes", buf[11..len]);
}

test "parse rejects invalid sidecar tag" {
    var buf: [64]u8 = undefined;
    buf[0] = @intFromEnum(CallTag.call); // server sends CALL, not sidecar
    std.mem.writeInt(u64, buf[1..9], 1, .big);
    try std.testing.expect(parse_sidecar_frame(buf[0..14]) == null);
}

test "parse rejects truncated frame" {
    var buf: [5]u8 = undefined; // too short for tag(1) + request_id(8)
    try std.testing.expect(parse_sidecar_frame(&buf) == null);
}

test "READY frame round-trip" {
    var frame: [ready_frame_size]u8 = undefined;
    const fingerprint: u128 = 0x1112131415161718_191a1b1c1d1e1f20;
    const digest: u128 = 0x2122232425262728_292a2b2c2d2e2f30;
    for (std.enums.values(ProcessRole)) |role| {
        build_ready_frame(&frame, 0xDEADBEEF, 0x0102030405060708, fingerprint, digest, role);
        try std.testing.expectEqual(@intFromEnum(CallTag.ready), frame[0]);
        const ready = parse_ready_frame(&frame).?;
        try std.testing.expectEqual(protocol_version, ready.version);
        try std.testing.expectEqual(@as(u32, 0xDEADBEEF), ready.registry_checksum);
        try std.testing.expectEqual(@as(u64, 0x0102030405060708), ready.process);
        try std.testing.expectEqual(fingerprint, ready.handlers_fingerprint);
        try std.testing.expectEqual(digest, ready.build_digest);
        try std.testing.expectEqual(role, ready.role);
        // Big-endian, after the checksum, then the fingerprint after it,
        // then the build's digest, then the role last.
        try std.testing.expectEqual(@as(u8, 0x01), frame[7]);
        try std.testing.expectEqual(@as(u8, 0x08), frame[14]);
        try std.testing.expectEqual(@as(u8, 0x11), frame[15]);
        try std.testing.expectEqual(@as(u8, 0x20), frame[30]);
        try std.testing.expectEqual(@as(u8, 0x21), frame[31]);
        try std.testing.expectEqual(@as(u8, 0x30), frame[46]);
        try std.testing.expectEqual(@intFromEnum(role), frame[47]);
    }
    try std.testing.expectEqual(@as(u8, 1), @intFromEnum(ProcessRole.requests));
    try std.testing.expectEqual(@as(u8, 2), @intFromEnum(ProcessRole.worker));
}

test "READY frame refuses a role that is neither" {
    var frame: [ready_frame_size]u8 = undefined;
    build_ready_frame(&frame, 1, 1, 1, 1, .worker);
    try std.testing.expect(parse_ready_frame(&frame) != null);
    // 0 (a zeroed byte), 3 (the next value) and the highest byte.
    for ([_]u8{ 0, 3, 0xFF }) |role_byte| {
        frame[47] = role_byte;
        try std.testing.expect(parse_ready_frame(&frame) == null);
    }
}

test "READY frame rejects truncated version" {
    const frame = [_]u8{ @intFromEnum(CallTag.ready), 0x00 }; // only 2 bytes
    try std.testing.expect(parse_ready_frame(&frame) == null);
}

test "READY frame rejects wrong length for the current version" {
    var frame: [ready_frame_size + 1]u8 = undefined;
    build_ready_frame(frame[0..ready_frame_size], 1, 1, 1, 1, .requests);
    frame[ready_frame_size] = 0;
    try std.testing.expect(parse_ready_frame(frame[0 .. ready_frame_size - 1]) == null);
    try std.testing.expect(parse_ready_frame(&frame) == null);
}

test "READY frame from another version reports that version" {
    // Version 1's frame: three bytes, no checksum.
    const frame = [_]u8{ @intFromEnum(CallTag.ready), 0x00, 0x01 };
    const ready = parse_ready_frame(&frame).?;
    try std.testing.expectEqual(@as(u16, 1), ready.version);
    try std.testing.expect(ready.version != protocol_version);

    // Version 15's frame: 47 bytes, no role. A sidecar of the SDK before
    // worker processes is told its version is wrong, not that its
    // frame is cut short.
    var frame_15: [47]u8 = .{0} ** 47;
    frame_15[0] = @intFromEnum(CallTag.ready);
    std.mem.writeInt(u16, frame_15[1..3], 15, .big);
    const ready_15 = parse_ready_frame(&frame_15).?;
    try std.testing.expectEqual(@as(u16, 15), ready_15.version);
    try std.testing.expect(ready_15.version != protocol_version);
}

test "READY frame rejects wrong tag" {
    var frame: [ready_frame_size]u8 = undefined;
    build_ready_frame(&frame, 1, 1, 1, 1, .requests);
    frame[0] = @intFromEnum(CallTag.call);
    try std.testing.expect(parse_ready_frame(&frame) == null);
}

test "READY frame rejects empty" {
    try std.testing.expect(parse_ready_frame(&[_]u8{}) == null);
}

test "cross-language CALL/RESULT vector: the committed file, for the TS reader" {
    // Write known CALL/RESULT/QUERY/QUERY_RESULT frames to a file.
    // The TS test reads the same file and verifies agreement.
    //
    // Layout: [u8 frame_count][frames: { u32 BE frame_len, frame_bytes }]
    //
    // Frame 0: CALL — request_id=1, name="prefetch", args=[op=0x0114 BE, id=0x01..0x10]
    // Frame 1: RESULT — request_id=1, flag=success, data=[status_len=2, "ok", write_count=0]
    // Frame 2: QUERY — request_id=1, query_id=7, sql="SELECT id FROM products WHERE id = ?1",
    //          mode=query, param_count=1, param=[text, "test_value"]
    // Frame 3: QUERY_RESULT — request_id=1, query_id=7,
    //          row_set=[1 col "id" integer, 1 row, value=42]
    // Frame 4: CALL — handle_render as the server builds it after two
    //          trips: request_id=2, now_ms=1_765_000_000_123, seed
    //          0x41..0x60, op=0x0114, id=0x01..0x10, no route section,
    //          body="{}", no row sets

    var file_buf: [4096]u8 = undefined;
    var fpos: usize = 0;

    // Frame count.
    file_buf[fpos] = 5;
    fpos += 1;

    // Frame 0: CALL
    {
        var buf: [256]u8 = undefined;
        var args: [18]u8 = undefined;
        // An operation above 255, so that a reader of one byte fails.
        std.mem.writeInt(OperationValue, args[0..2], 0x0114, .big);
        var i: usize = 0;
        while (i < 16) : (i += 1) {
            args[2 + i] = @intCast(i + 1); // id bytes 0x01..0x10
        }
        const len = build_call(&buf, 1, "prefetch", &args) orelse unreachable;
        std.mem.writeInt(u32, file_buf[fpos..][0..4], @intCast(len), .big);
        fpos += 4;
        stdx.copy_disjoint(.exact, u8, file_buf[fpos..][0..len], buf[0..len]);
        fpos += len;
    }

    // Frame 1: RESULT
    {
        var buf: [256]u8 = undefined;
        buf[0] = @intFromEnum(CallTag.result);
        std.mem.writeInt(u64, buf[1..9], 1, .big); // request_id (8 bytes)
        buf[9] = @intFromEnum(ResultFlag.success); // flag
        // data: [status_len: u16 BE][status_str][write_count: u8]
        std.mem.writeInt(u16, buf[10..12], 2, .big); // status_len = 2
        buf[12] = 'o';
        buf[13] = 'k';
        buf[14] = 0; // write_count = 0
        const len: usize = 15;
        std.mem.writeInt(u32, file_buf[fpos..][0..4], @intCast(len), .big);
        fpos += 4;
        stdx.copy_disjoint(.exact, u8, file_buf[fpos..][0..len], buf[0..len]);
        fpos += len;
    }

    // Frame 2: QUERY
    {
        var buf: [256]u8 = undefined;
        buf[0] = @intFromEnum(CallTag.query);
        std.mem.writeInt(u64, buf[1..9], 1, .big); // request_id (8 bytes)
        std.mem.writeInt(u16, buf[9..11], 7, .big); // query_id
        const sql = "SELECT id FROM products WHERE id = ?1";
        std.mem.writeInt(u16, buf[11..13], @intCast(sql.len), .big);
        stdx.copy_disjoint(.exact, u8, buf[13..][0..sql.len], sql);
        var pos: usize = 13 + sql.len;
        buf[pos] = @intFromEnum(QueryMode.query); // mode
        pos += 1;
        buf[pos] = 1; // param_count
        pos += 1;
        // param: text "test_value"
        buf[pos] = @intFromEnum(TypeTag.text);
        pos += 1;
        const pval = "test_value";
        std.mem.writeInt(u16, buf[pos..][0..2], @intCast(pval.len), .big);
        pos += 2;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..pval.len], pval);
        pos += pval.len;

        std.mem.writeInt(u32, file_buf[fpos..][0..4], @intCast(pos), .big);
        fpos += 4;
        stdx.copy_disjoint(.exact, u8, file_buf[fpos..][0..pos], buf[0..pos]);
        fpos += pos;
    }

    // Frame 3: QUERY_RESULT
    {
        var buf: [256]u8 = undefined;
        buf[0] = @intFromEnum(CallTag.query_result);
        std.mem.writeInt(u64, buf[1..9], 1, .big); // request_id (8 bytes)
        std.mem.writeInt(u16, buf[9..11], 7, .big); // query_id
        // row_set: 1 column "id" integer, 1 row, value=42
        const header_end: usize = 11;
        var pos: usize = header_end;
        const columns = [_]Column{.{ .name = "id" }};

        // Build the row set in a separate buffer to keep offset math simple.
        var rs_buf: [128]u8 = undefined;
        var rs_pos = write_row_set_header(&rs_buf, &columns) orelse unreachable;
        rs_pos = write_row_count(&rs_buf, rs_pos, 1) orelse unreachable;
        rs_pos = write_value(&rs_buf, rs_pos, .{ .integer = 42 }) orelse unreachable;

        stdx.copy_disjoint(.exact, u8, buf[pos..][0..rs_pos], rs_buf[0..rs_pos]);
        pos += rs_pos;

        std.mem.writeInt(u32, file_buf[fpos..][0..4], @intCast(pos), .big);
        fpos += 4;
        stdx.copy_disjoint(.exact, u8, file_buf[fpos..][0..pos], buf[0..pos]);
        fpos += pos;
    }

    // Frame 4: handle_render CALL, from the server's own builder.
    {
        const HandleRender = @import("sidecar_dispatch.zig").HandleRenderType(
            @import("http.zig").body_max,
        );
        const buf = std.testing.allocator.alloc(u8, frame_max) catch unreachable;
        defer std.testing.allocator.free(buf);

        var id: u128 = 0;
        for (0..16) |i| id |= @as(u128, i + 1) << @intCast(8 * i); // LE bytes 0x01..0x10
        // Who is asking: LE bytes 0x21..0x30 and 0x31..0x40.
        var visitor: u128 = 0;
        var user: u128 = 0;
        for (0..16) |i| visitor |= @as(u128, i + 0x21) << @intCast(8 * i);
        for (0..16) |i| user |= @as(u128, i + 0x31) << @intCast(8 * i);
        // The seed: bytes 0x41..0x60.
        var seed: handler_random.Seed = undefined;
        for (&seed, 0..) |*byte, i| byte.* = @intCast(i + 0x41);
        // The order of dispatch: page LE bytes 0x61..0x70, order 0x71727374.
        var page: u128 = 0;
        for (0..16) |i| page |= @as(u128, i + 0x61) << @intCast(8 * i);
        const len = HandleRender.build_frame(buf, 2, &.{
            .context = .{
                .now_ms = 1_765_000_000_123,
                .visitor = visitor,
                .user = user,
                .seed = seed,
                .dispatch = .{ .page = page, .order = 0x7172_7374 },
            },
            .operation = 0x0114,
            .id = id,
            .route = null,
            .body = "{}",
            .rows_data = "",
            .row_set_count = 0,
        });
        std.mem.writeInt(u32, file_buf[fpos..][0..4], @intCast(len), .big);
        fpos += 4;
        stdx.copy_disjoint(.exact, u8, file_buf[fpos..][0..len], buf[0..len]);
        fpos += len;
    }

    try @import("vectors.zig").check("packages/vectors/frames.bin", .binary, file_buf[0..fpos]);
}

/// A row of `packages/vectors/worker_result_vectors.json`: a worker's
/// RESULT payload as hex, and what it is read as, or `refused`. The
/// SDK's writer is held to the same rows
/// (`packages/ts/test/worker_result_vectors_test.ts`).
const WorkerResultVector = struct {
    name: []const u8,
    hex: []const u8,
    result: ?Expected = null,
    refused: bool = false,

    const Expected = struct {
        kind: []const u8,
        operation: OperationValue = 0,
        /// The id's value, 32 hex digits, as the SDK writes an id.
        id: ?[]const u8 = null,
        /// A named result's data, or a failure's text.
        data: ?[]const u8 = null,
    };

    fn expected_result(vector: *const WorkerResultVector) !WorkerResult {
        const expected = vector.result.?;
        if (std.mem.eql(u8, expected.kind, "none")) {
            try std.testing.expectEqual(@as(OperationValue, 0), expected.operation);
            return .none;
        }
        if (std.mem.eql(u8, expected.kind, "named")) {
            try std.testing.expectEqual(@as(usize, 32), expected.id.?.len);
            return .{ .named = .{
                .operation = expected.operation,
                .id = try std.fmt.parseInt(u128, expected.id.?, 16),
                .data = expected.data.?,
            } };
        }
        try std.testing.expectEqualStrings("threw", expected.kind);
        return .{ .threw = expected.data.? };
    }
};

fn expect_worker_result(expected: WorkerResult, actual: WorkerResult) !void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .none => {},
        .named => |named| {
            try std.testing.expectEqual(named.operation, actual.named.operation);
            try std.testing.expectEqual(named.id, actual.named.id);
            try std.testing.expectEqualStrings(named.data, actual.named.data);
        },
        .threw => |text| try std.testing.expectEqualStrings(text, actual.threw),
    }
}

test "worker RESULT: every row of the cross-language vectors, read and written" {
    const allocator = std.testing.allocator;
    const file_bytes = try std.fs.cwd().readFileAlloc(
        allocator,
        "packages/vectors/worker_result_vectors.json",
        64 * 1024,
    );
    defer allocator.free(file_bytes);

    const vectors = try std.json.parseFromSlice(
        []const WorkerResultVector,
        allocator,
        file_bytes,
        .{},
    );
    defer vectors.deinit();

    // One byte past the largest payload: the rows over a limit are.
    var payload_buffer: [worker_result_payload_max + 1]u8 = undefined;
    var written_buffer: [worker_result_payload_max]u8 = undefined;
    var accepted_count: u32 = 0;
    var refused_count: u32 = 0;
    for (vectors.value) |*vector| {
        errdefer std.debug.print("worker result vector: {s}\n", .{vector.name});

        try std.testing.expect(vector.refused == (vector.result == null));
        const payload = try std.fmt.hexToBytes(&payload_buffer, vector.hex);
        const parsed = parse_worker_result(payload);
        if (vector.refused) {
            try std.testing.expect(parsed == null);
            refused_count += 1;
            continue;
        }
        const expected = try vector.expected_result();
        try expect_worker_result(expected, parsed.?);
        // The writer gives the same bytes: the frame has one form.
        const written_len = build_worker_result(&written_buffer, expected);
        try std.testing.expectEqualSlices(u8, payload, written_buffer[0..written_len]);
        accepted_count += 1;
    }
    // Both spaces: results taken, of every kind, and results refused.
    try std.testing.expect(accepted_count >= 3);
    try std.testing.expect(refused_count >= 3);
}

test "worker RESULT: each limit, at it and one past it" {
    var buffer: [worker_result_payload_max + 1]u8 = undefined;
    const data_max: [worker_result_max]u8 = .{'a'} ** worker_result_max;
    const named_len = build_worker_result(&buffer, .{ .named = .{
        .operation = 9,
        .id = 0,
        .data = &data_max,
    } });
    try std.testing.expectEqual(@as(usize, worker_result_payload_max), named_len);
    try std.testing.expect(parse_worker_result(buffer[0..named_len]) != null);
    buffer[named_len] = 'a';
    try std.testing.expect(parse_worker_result(buffer[0 .. named_len + 1]) == null);

    const threw_len = build_worker_result(&buffer, .{ .threw = &data_max });
    try std.testing.expectEqual(@as(usize, 1 + worker_result_max), threw_len);
    try std.testing.expect(parse_worker_result(buffer[0..threw_len]) != null);
    buffer[threw_len] = 'a';
    try std.testing.expect(parse_worker_result(buffer[0 .. threw_len + 1]) == null);

    // Every cut of a named result short of its least data is refused.
    const least_len = build_worker_result(&buffer, .{ .named = .{
        .operation = 1,
        .id = 0x0102,
        .data = "{}",
    } });
    try std.testing.expectEqual(@as(usize, 1 + 2 + 16 + 2), least_len);
    for (0..least_len) |cut| {
        try std.testing.expect(parse_worker_result(buffer[0..cut]) == null);
    }
    try std.testing.expect(parse_worker_result(buffer[0..least_len]) != null);
}

test "submitted_prefetch args: the layout, the context read back, the most" {
    const sidecar_dispatch = @import("sidecar_dispatch.zig");
    const body_max = @import("http.zig").body_max;
    const seed: handler_random.Seed = .{0x5e} ** handler_random.seed_size;
    var buffer: [sidecar_dispatch.submitted_prefetch_args_max(body_max)]u8 = undefined;
    const body = "{\"worker\":\"charge\",\"ended\":\"threw\",\"data\":{}}";
    const args_len = sidecar_dispatch.build_submitted_prefetch_args(&buffer, &.{
        .context = .{
            .now_ms = 1_765_000_000_123,
            .visitor = 0,
            .user = 0,
            .seed = seed,
            .dispatch = http.Dispatch.none,
        },
        .operation = 0x0114,
        .id = 0x0102,
        .body = body,
    });
    const args_len_expected: usize = operation_context_size + 2 + 16 + 2 + body.len;
    try std.testing.expectEqual(args_len_expected, args_len);

    const context = operation_context_read(&buffer).?;
    try std.testing.expectEqual(@as(i64, 1_765_000_000_123), context.now_ms);
    try std.testing.expectEqual(@as(u128, 0), context.visitor);
    try std.testing.expectEqual(@as(u128, 0), context.user);
    var pos: usize = operation_context_size;
    // The operation big-endian, as every operation of a frame; the id
    // little-endian, as every id of a CALL.
    try std.testing.expectEqual(@as(u8, 0x01), buffer[pos]);
    try std.testing.expectEqual(@as(u8, 0x14), buffer[pos + 1]);
    pos += 2;
    try std.testing.expectEqual(@as(u8, 0x02), buffer[pos]);
    try std.testing.expectEqual(@as(u8, 0x01), buffer[pos + 1]);
    const id = std.mem.readInt(u128, buffer[pos..][0..16], .little);
    try std.testing.expectEqual(@as(u128, 0x0102), id);
    pos += 16;
    const body_len = std.mem.readInt(u16, buffer[pos..][0..2], .big);
    try std.testing.expectEqual(@as(u16, body.len), body_len);
    pos += 2;
    try std.testing.expectEqualStrings(body, buffer[pos..args_len]);

    // The longest body fills the args to their most.
    const body_longest: [body_max]u8 = .{'a'} ** body_max;
    const longest_len = sidecar_dispatch.build_submitted_prefetch_args(&buffer, &.{
        .context = .{
            .now_ms = 1,
            .visitor = 0,
            .user = 0,
            .seed = seed,
            .dispatch = http.Dispatch.none,
        },
        .operation = 1,
        .id = 0,
        .body = &body_longest,
    });
    try std.testing.expectEqual(@as(usize, buffer.len), longest_len);
}

test "cross-language CRC vector — verify CRC32 convention" {
    // Verify our CRC matches the committed crc_vectors.json values.
    // CRC convention: standard IEEE CRC32 (Crc32IsoHdlc / zlib).
    const Crc32 = std.hash.crc.Crc32;

    // Vector 1: empty → 0x00000000
    {
        var crc = Crc32.init();
        assert(crc.final() == 0x00000000);
    }
    // Vector 2: "hello" → 0x3610a686
    {
        var crc = Crc32.init();
        crc.update("hello");
        assert(crc.final() == 0x3610a686);
    }
    // Vector 3: SHM convention (u32 LE len ++ payload)
    // len=11 as LE → [0x0B, 0x00, 0x00, 0x00],
    // payload=[0x10, 0x00, 0x00, 0x00, 0x01, 0x00, 0x08, 0x70, 0x72, 0x65, 0x66]
    {
        var crc = Crc32.init();
        crc.update(&[_]u8{ 0x0B, 0x00, 0x00, 0x00 }); // len
        crc.update(
            &[_]u8{ 0x10, 0x00, 0x00, 0x00, 0x01, 0x00, 0x08, 0x70, 0x72, 0x65, 0x66 },
        ); // payload
        assert(crc.final() == 0xb1c7668a);
    }
}

// =====================================================================
// Comptime assertions — pin frame layout byte offsets.
// If the refactor shifts a field, compilation fails.
// =====================================================================

comptime {
    // CALL frame: [tag: u8][request_id: u64 BE][name_len: u16 BE][name][args...]
    assert(@intFromEnum(CallTag.call) == 0x10);
    assert(@intFromEnum(CallTag.result) == 0x11);
    assert(@intFromEnum(CallTag.query) == 0x12);
    assert(@intFromEnum(CallTag.query_result) == 0x13);
    assert(@intFromEnum(CallTag.ready) == 0x20);
    // CALL header: tag(1) + request_id(8) + name_len(2) = 11 bytes minimum
    const call_header_min = 1 + 8 + 2;
    assert(call_header_min == 11);
    // RESULT header: tag(1) + request_id(8) + flag(1) = 10 bytes minimum
    assert(result_prefix_size == 10);
    assert(frame_max - result_prefix_size == 262_134);
    // QUERY header: tag(1) + request_id(8) + query_id(2) + sql_len(2) = 13 bytes
    //               + sql + mode(1) + param_count(1).
    const query_header_min = 1 + 8 + 2 + 2;
    assert(query_header_min == 13);
    // QUERY_RESULT header: tag(1) + request_id(8) + query_id(2) = 11 bytes minimum
    const qr_header_min = 1 + 8 + 2;
    assert(qr_header_min == 11);
    // Result flags
    assert(@intFromEnum(ResultFlag.success) == 0x00);
    assert(@intFromEnum(ResultFlag.failure) == 0x01);
    assert(@intFromEnum(ResultFlag.route_declined) == 0x02);
    assert(@intFromEnum(ResultFlag.rerouted) == 0x03);
}

/// A handle answer's session part, right after its status: one byte,
/// then, for every byte but `none` and `sign_out`, the user id it
/// names, 16 bytes little-endian as every id of a frame
/// (`session_user_size`). The id is never zero.
///
/// - `sign_in`: this browser is signed in as the user.
/// - `sign_out`: this browser is signed out.
/// - `revoke`: every cookie of the user issued up to now stops naming
///   it, on every browser; this one is not changed
///   (`docs/internal/decision-sessions.md`).
/// - `revoke_sign_in`: `revoke`, then this browser is signed in as the
///   user, with a cookie issued after the cutoff.
///
/// A submitted operation and a cron's run have no browser: they may
/// answer `none` or `revoke`, nothing else. A revoke writes, so only a
/// mutation answers one. Anything else is refused: the answer is
/// refused whole (`sidecar_answer.zig`), and the SDK refuses the same
/// at the handle that returned it (`answer.ts`).
pub const SessionByte = enum(u8) {
    none = 0,
    sign_in = 1,
    sign_out = 2,
    revoke = 3,
    revoke_sign_in = 4,

    /// The byte is followed by a user id.
    pub fn names_user(byte: SessionByte) bool {
        return switch (byte) {
            .none, .sign_out => false,
            .sign_in, .revoke, .revoke_sign_in => true,
        };
    }
};

pub const session_user_size = 16;

/// What one item of a render's list is (protocol 19), its first byte
/// on the wire. The values start at 1 so that a zeroed byte is none.
/// - `html`: markup, as the render wrote it; valid UTF-8 with no control
///   byte but TAB, LF and CR.
/// - `js`: one line of JSON, `{"code":"...","values":{...}}`: the code
///   the developer wrote and the values beside it.
/// - `signals`: one line of JSON, an object of names to a boolean, a
///   number or a string.
/// A `js` or `signals` item holds no control byte at all and no `<`:
/// a line break would end its line in an event, a `<` the inert script
/// it is folded into in a document. Every SDK writes `<` as `\u003c`.
/// Their JSON is checked by `json_validate.zig`, nested at most
/// `json_validate.depth_max` deep.
///
/// Placement and removal (protocol 23; `page.html(markup, { append:
/// selector })` and its kin, `page.remove(selector)`):
/// - `append`, `prepend`, `before`, `after`: markup put at that place
///   of the one element `selector` names, as the DOM's methods of those
///   names put it; its bytes are the selector, one line feed, then the
///   markup. The selector holds no control byte (its line feed is the
///   first byte that is one) and is 1 to `selector_max` bytes; the
///   markup is held to an html item's rules.
/// - `remove`: the element `selector` names, taken away; its bytes are
///   the selector alone.
/// Only a call's answer and a stream's event carry one: a navigation's
/// document is the page whole, and a page that does not run the engine
/// cannot apply one (`items_undeliverable`, `items_unplaceable`).
pub const ItemKind = enum(u8) {
    html = 1,
    js = 2,
    signals = 3,
    append = 4,
    prepend = 5,
    before = 6,
    after = 7,
    remove = 8,

    /// Whether an item of the kind is a placement: a selector, a line
    /// feed, then markup.
    pub fn places(kind: ItemKind) bool {
        return switch (kind) {
            .append, .prepend, .before, .after => true,
            .html, .js, .signals, .remove => false,
        };
    }

    /// Whether an item of the kind names an element by a selector: a
    /// placement or a removal.
    pub fn targets(kind: ItemKind) bool {
        return kind.places() or kind == .remove;
    }
};

/// The most bytes of the selector of a placement or a removal.
///
/// What it bounds: the line the selector is on in an event
/// (`kissly.event_write`), the server's walk of it (`item_check`) and
/// the build's (`client_selector.zig`).
/// Why 256: a selector names one element its page marked beforehand
/// (`#order-7`, `.cart > li:last-child`, `[data-row="..."]`); a mark
/// is an id or a class, and an id in the example is a short prefix and
/// 32 hex digits. 256 holds such an id several times over, with
/// combinators and classes around it, and keeps 16 of them small
/// beside a page.
/// What an excess gets: the SDK refuses it at the call that wrote it,
/// in the render's name; the build refuses a literal one; the server
/// refuses an answer with one whole, as a violation, nothing applied.
/// Who checks: the build, the SDK at the call, the server at the RESULT.
pub const selector_max = 256;

/// The most items of a render's list (`ItemKind`), the count byte
/// after a handle answer's dispatches.
///
/// What it bounds: the server's loops over a list (`items_read` in
/// `sidecar_answer.zig`) and, later, the browser engine's.
/// Why 16: a render sends a picture, an instruction or two and a few
/// values; the 33 features written against the design never needed
/// more than three (`docs/plans/client-travel.md`, section 1).
/// What an excess gets: the SDK refuses the list where it is encoded,
/// naming the render (`answer.ts`, `itemsEncode`), failing the request;
/// the server refuses an answer with more whole, as a violation,
/// nothing of it applied.
/// Who checks: the SDK at the render, the server when it reads the RESULT.
pub const items_max = 16;

/// The bytes before an item's own: its kind and its length (u32 BE).
pub const item_header_size = 1 + 4;

comptime {
    assert(items_max <= std.math.maxInt(u8));
    assert(item_header_size == 5);
}

/// What a write of a handle answer says of the rows it changes
/// (`.expectRows`), checked against SQLite's count of the rows the
/// statement changed, in the transaction (`storage.zig`,
/// `WriteView.execute_raw`). Its count is zero but for `exactly`; any
/// other byte, or a count beside another kind, breaks the protocol.
pub const RowsKind = enum(u8) {
    /// Nothing said: a plain INSERT makes its row or fails.
    unstated = 0,
    exactly = 1,
    /// Any number, none included: said, and not checked.
    any = 2,
};

/// A write's kind and count, before the writes (`RowsKind`).
pub const rows_expectation_size = 1 + 4;

// Handle RESULT payload layout:
//   [status_len: u16 BE][status_str][session: u8]
//   [user: 16 LE, when the session byte names one (`names_user`)]
//   [keep: u8, 0 or 1][write_count: u8]
//   [rows: write_count x (kind: u8 `RowsKind`, rows: u32 BE)][writes...]
//   [dispatch_count: u8][dispatches...]
//   [item_count: u8, 0 .. items_max] then per item
//   [kind: u8 `ItemKind`][len: u32 BE][bytes]; nothing after the last.
// Each write: [sql_len: u16 BE][sql][param_count: u8][params...]
// Pin with comptime: offsets are fixed relative to start of result data.
pub const handle_result_status_offset = 0; // u16 BE status_len at byte 0
// status_len(2) + session(1) + keep(1) + write_count(1) +
// dispatch_count(1) + item_count(1) minimum (empty status, no session
// change, no items).
pub const handle_result_min_size = 2 + 1 + 1 + 1 + 1 + 1;

comptime {
    assert(handle_result_min_size == 7);
}

/// Write a render's list of one html item, `page`, at the start of
/// `buf`: `[item_count: 1][kind: html][len: u32 BE][page]`; for tests
/// and simulations that answer as a sidecar whose render returned a
/// string. Returns the bytes written.
pub fn items_write_page(buf: []u8, page: []const u8) usize {
    assert(page.len <= std.math.maxInt(u32));
    assert(buf.len >= 1 + item_header_size + page.len);
    buf[0] = 1;
    buf[1] = @intFromEnum(ItemKind.html);
    std.mem.writeInt(u32, buf[2..6], @intCast(page.len), .big);
    stdx.copy_disjoint(.exact, u8, buf[6..][0..page.len], page);
    return 1 + item_header_size + page.len;
}

// =====================================================================
// CALL/RESULT round-trip tests — encode then decode, assert fields match.
// These pin the wire format. If the format changes, these fail.
// =====================================================================

test "CALL frame round-trip" {
    var buf: [256]u8 = undefined;
    const len = build_call(&buf, 42, "route", "hello") orelse unreachable;
    const frame = buf[0..len];

    // Tag
    try std.testing.expectEqual(@as(u8, 0x10), frame[0]);
    // Request ID (8 bytes BE)
    try std.testing.expectEqual(@as(u64, 42), std.mem.readInt(u64, frame[1..9], .big));
    // Name
    const name_len = std.mem.readInt(u16, frame[9..11], .big);
    try std.testing.expectEqual(@as(u16, 5), name_len);
    try std.testing.expectEqualStrings("route", frame[11..16]);
    // Args
    try std.testing.expectEqualStrings("hello", frame[16..21]);
}

test "RESULT parse round-trip" {
    // Build a RESULT frame manually: [tag][request_id BE][flag][data]
    var buf: [64]u8 = undefined;
    buf[0] = @intFromEnum(CallTag.result);
    std.mem.writeInt(u64, buf[1..9], 99, .big);
    buf[9] = @intFromEnum(ResultFlag.success);
    stdx.copy_disjoint(.exact, u8, buf[10..15], "hello");

    const frame = parse_sidecar_frame(buf[0..15]) orelse unreachable;
    try std.testing.expectEqual(CallTag.result, frame.tag);
    try std.testing.expectEqual(@as(u64, 99), frame.request_id);

    const result = parse_result_payload(frame.payload) orelse unreachable;
    try std.testing.expectEqual(ResultFlag.success, result.flag);
    try std.testing.expectEqualStrings("hello", result.data);
}

test "build_result round-trip" {
    // Pair assertion: build_result produces frames that parse_sidecar_frame
    // + parse_result_payload accept. Catches format drift.
    var buf: [256]u8 = undefined;
    const data = "test_payload";
    const len = build_result(&buf, 42, .success, data) orelse unreachable;
    try std.testing.expectEqual(@as(usize, 1 + 8 + 1 + data.len), len);

    const frame = parse_sidecar_frame(buf[0..len]) orelse unreachable;
    try std.testing.expectEqual(CallTag.result, frame.tag);
    try std.testing.expectEqual(@as(u64, 42), frame.request_id);

    const result = parse_result_payload(frame.payload) orelse unreachable;
    try std.testing.expectEqual(ResultFlag.success, result.flag);
    try std.testing.expectEqualStrings(data, result.data);
}

test "result_prefix_size: the parsers take exactly that much before the data" {
    // The largest RESULT a frame holds: its data is frame_max minus the
    // prefix, and one byte more is not a frame.
    const buf = try std.testing.allocator.alloc(u8, frame_max + 1);
    defer std.testing.allocator.free(buf);

    const data_max = frame_max - result_prefix_size;
    const data = try std.testing.allocator.alloc(u8, data_max + 1);
    defer std.testing.allocator.free(data);

    @memset(data, 0x5A);
    try std.testing.expectEqual(null, build_result(buf, 7, .success, data));
    const built = build_result(buf, 7, .success, data[0..data_max]).?;
    try std.testing.expectEqual(@as(usize, frame_max), built);

    const frame = parse_sidecar_frame(buf[0..built]).?;
    const result = parse_result_payload(frame.payload).?;
    try std.testing.expectEqual(@as(usize, data_max), result.data.len);
    try std.testing.expectEqual(@as(usize, result_prefix_size), result.data.ptr - buf.ptr);
}

test "build_result — failure flag" {
    var buf: [64]u8 = undefined;
    const len = build_result(&buf, 7, .failure, "") orelse unreachable;
    const frame = parse_sidecar_frame(buf[0..len]) orelse unreachable;
    const result = parse_result_payload(frame.payload) orelse unreachable;
    try std.testing.expectEqual(ResultFlag.failure, result.flag);
    try std.testing.expectEqual(@as(usize, 0), result.data.len);
}

test "build_result — overflow returns null" {
    var buf: [9]u8 = undefined; // too small for header (10 bytes min)
    try std.testing.expect(build_result(&buf, 1, .success, "") == null);
}

test "QUERY_RESULT build round-trip" {
    var buf: [64]u8 = undefined;
    const row_set = "fake_rows";
    const len = build_query_result(&buf, 7, 3, row_set) orelse unreachable;
    const frame = buf[0..len];

    // QUERY_RESULT is sent by the server to the sidecar, not received
    // from the sidecar. parse_sidecar_frame rejects it (correct).
    // Verify raw byte layout instead.
    try std.testing.expectEqual(@as(u8, 0x13), frame[0]); // tag
    try std.testing.expectEqual(@as(u64, 7), std.mem.readInt(u64, frame[1..9], .big)); // request_id
    try std.testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, frame[9..11], .big)); // query_id
    try std.testing.expectEqualStrings(row_set, frame[11..20]); // payload
}

test "handle RESULT payload format" {
    // Pin the handle RESULT payload format used by TS dispatchHandle.
    // Layout: [status_len: u16 BE][status][session: u8][write_count: u8]
    var buf: [64]u8 = undefined;
    var pos: usize = 0;

    const status = "ok";
    std.mem.writeInt(u16, buf[pos..][0..2], @intCast(status.len), .big);
    pos += 2;
    stdx.copy_disjoint(.exact, u8, buf[pos..][0..status.len], status);
    pos += status.len;
    buf[pos] = 0; // session = none
    pos += 1;
    buf[pos] = 0; // write_count = 0
    pos += 1;

    // Parse it back — same offsets the Zig sidecar handler uses.
    const payload = buf[0..pos];
    const parsed_status_len = std.mem.readInt(u16, payload[0..2], .big);
    try std.testing.expectEqual(@as(u16, 2), parsed_status_len);
    try std.testing.expectEqualStrings("ok", payload[2..4]);
    try std.testing.expectEqual(@as(u8, 0), payload[4]); // session
    try std.testing.expectEqual(@as(u8, 0), payload[5]); // write_count
}

test "parse_sidecar_frame rejects garbage" {
    // Too short
    try std.testing.expect(parse_sidecar_frame("") == null);
    try std.testing.expect(parse_sidecar_frame("abcd") == null);
    // Invalid tag
    var bad_tag = [_]u8{ 0xFF, 0, 0, 0, 0 };
    try std.testing.expect(parse_sidecar_frame(&bad_tag) == null);
    // CALL tag — parse_sidecar_frame only accepts result/query (from sidecar)
    var call_tag = [_]u8{ 0x10, 0, 0, 0, 0 };
    try std.testing.expect(parse_sidecar_frame(&call_tag) == null);
}

/// Advance past `param_count` type-tagged parameters in a binary payload.
/// Returns the position after the last parameter, or null if the data is
/// truncated or contains an invalid type tag. Used by write execution to
/// skip past parameter bytes without copying.
pub fn skip_params(data: []const u8, start: usize, param_count: u8) ?usize {
    // Precondition: start must be within data (or at end for 0 params).
    assert(start <= data.len);

    var pos = start;
    for (0..param_count) |_| {
        if (pos >= data.len) return null;
        const tag = std.meta.intToEnum(TypeTag, data[pos]) catch return null;
        pos += 1;
        switch (tag) {
            .integer, .float => {
                if (pos + 8 > data.len) return null;
                pos += 8;
            },
            .text, .blob => {
                if (pos + 2 > data.len) return null;
                const vlen = std.mem.readInt(u16, data[pos..][0..2], .big);
                pos += 2;
                if (pos + vlen > data.len) return null;
                pos += vlen;
            },
            .null => {},
        }
    }

    // Postcondition: position advanced past all params, still in bounds.
    assert(pos >= start);
    assert(pos <= data.len);
    return pos;
}

test "parse_result_payload rejects garbage" {
    try std.testing.expect(parse_result_payload("") == null);
    // Invalid flag byte
    var bad_flag = [_]u8{0xFF};
    try std.testing.expect(parse_result_payload(&bad_flag) == null);
}

test "parse_query_payload rejects truncated" {
    try std.testing.expect(parse_query_payload("") == null);
    try std.testing.expect(parse_query_payload("ab") == null);
    // query_id + sql_len present but sql truncated
    var short: [6]u8 = undefined;
    std.mem.writeInt(u16, short[0..2], 0, .big); // query_id
    std.mem.writeInt(u16, short[2..4], 100, .big); // sql_len = 100 (way past end)
    try std.testing.expect(parse_query_payload(&short) == null);
}

test "skip_params valid round-trip" {
    // Build valid params: [integer: 42][text: "hi"][null]
    var buf: [32]u8 = undefined;
    buf[0] = @intFromEnum(TypeTag.integer); // tag
    std.mem.writeInt(i64, buf[1..9], 42, .little); // 8-byte value
    buf[9] = @intFromEnum(TypeTag.text); // tag
    std.mem.writeInt(u16, buf[10..12], 2, .big); // len=2
    buf[12] = 'h';
    buf[13] = 'i';
    buf[14] = @intFromEnum(TypeTag.null); // tag

    // 3 params starting at offset 0 → should land at 15.
    try std.testing.expectEqual(skip_params(&buf, 0, 3), 15);
    // 0 params → stays at start.
    try std.testing.expectEqual(skip_params(&buf, 0, 0), 0);
    // 1 param at offset 9 (text "hi") → 15.
    try std.testing.expectEqual(skip_params(&buf, 9, 1), 14);
}

test "skip_params rejects truncated and invalid" {
    // Empty data, any params → null.
    try std.testing.expect(skip_params("", 0, 1) == null);
    // Invalid tag byte.
    var bad = [_]u8{0xFF};
    try std.testing.expect(skip_params(&bad, 0, 1) == null);
    // Integer tag but truncated (only 4 bytes, need 8).
    var short: [5]u8 = undefined;
    short[0] = @intFromEnum(TypeTag.integer);
    try std.testing.expect(skip_params(&short, 0, 1) == null);
    // Text tag with length exceeding buffer.
    var text_trunc: [4]u8 = undefined;
    text_trunc[0] = @intFromEnum(TypeTag.text);
    std.mem.writeInt(u16, text_trunc[1..3], 100, .big); // claims 100 bytes
    try std.testing.expect(skip_params(&text_trunc, 0, 1) == null);
}
