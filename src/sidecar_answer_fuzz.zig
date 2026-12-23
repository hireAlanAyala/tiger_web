//! Sidecar answer fuzzer: whatever bytes a sidecar sends as a RESULT,
//! through the real server.
//!
//! The server reads two answers from bytes a sidecar controls: the
//! handle answer (status, session change, writes, dispatches, the
//! render's list of items whose html is joined into the page;
//! `parse_handle_answer` in `framework/sidecar_answer.zig`) and a
//! two-trip prefetch's route result (operation, id, body, declarations;
//! `parse_route_result`). Both are reached only through the server,
//! so this fuzzer reaches them as a sidecar does: a whole server
//! (`ServerType` over `SimIO`, SQLite in memory, a write-ahead log on
//! disk) is sent HTTP requests, and a simulated sidecar answers every
//! CALL with bytes made here: for a request of either runtime (one trip
//! or two, read or mutation; a navigation, a Datastar request or a call
//! of the browser's engine), for an operation a
//! worker's run submitted (the one it named, or the worker's failure
//! operation: a worker process, simulated too, answers each run with
//! protocol 16's RESULT) and for a cron's run (the project's crons run
//! from the sidecar's READY on, as their schedule says). Its binary is compiled
//! with the sidecar simulation's project, the TypeScript example's
//! (`build_fuzz` in `build.zig`).
//!
//! The property, for any bytes and any flag: the server does not stop,
//! and each RESULT is refused whole (no row changed, no log entry, no
//! dispatch, no large buffer held) or applied exactly (every write it
//! carried in the database and in the log, the page sent byte for
//! byte). Nothing is applied in part and nothing in it is cut.
//!
//! The oracle. The generator knows what it built: for every answer but
//! random bytes it says, from the construction, whether the server must
//! accept it, refuse it, fail it (a write the database refuses), answer
//! the request as unmapped, or may do either; the server must agree. A
//! limit answer one byte over is built over the limit, and the server
//! must refuse it; one at the limit, and it must take it. For random
//! bytes, and for a mutation whose outcome depends on how shifted bytes
//! read, the server's choice is checked whole: refused, nothing
//! changed; taken, every byte of the answer is accounted for by the
//! log entry and the page.
//!
//! Each request sends a cookie: one signed for a visitor (signed in or
//! not), one that does not verify, or none. Every CALL of the request
//! must name the cookie's visitor and user, or a new visitor and no
//! user; a submitted operation's and a cron's name none. The response's cookie
//! must name that visitor and the user after the session change the
//! answer made, when it was taken and shown, and be sent exactly when
//! there is a change or the visitor is new.
//!
//! Sessions end (`decision-sessions.md`). Cookies name users of a small
//! pool, stamped recently, over 30 days ago, ahead of the clock, or
//! around their user's cutoff; answers revoke users of the pool (alone,
//! or with a sign-in; a submitted operation and a cron too). The model of the
//! cutoffs is read from the log entries the revokes made, and the table
//! must hold it after every RESULT. The property: no cookie issued at or
//! before its user's cutoff, over 30 days old, or ahead of the clock
//! names its user in a CALL, and its response rewrites it; one issued
//! after names it; a sign-in is stamped after every cutoff committed.
//!
//! The answer's form (`framework/server_answers.zig`). A call of the
//! engine (`Kissly-Request` and the server's `Kissly-Build`) is answered
//! with one `kissly` event; a navigation routed to a page of the engine
//! (here, two trips to the login page or the collection's, a live page)
//! with the engine's document and its policy header; any other request
//! as before, its html items joined into one page. The engine's forms
//! keep the list whole, so a valid js or signals item is delivered, not
//! failed. Each form has its own limits: the engine's are its answer's
//! bytes in a large buffer, and for a live page's document its event in
//! a stream's, measured before any write is applied; limit answers are
//! built at them and one byte over. A taken answer's response is
//! checked byte for byte against a model of each form written here
//! (`engine_event_model`, `engine_document_model`), not the server's
//! writer, and a failure to a call is the engine's notice. A call of
//! another build, or of none, is told it is out of date, and no CALL is
//! made.
//!
//! The database and the log are read right before each RESULT is
//! written and right after the server took it: the server applies an
//! answer in the poll that reads it. The response is checked when the
//! client has it.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;
const fuzz = @import("fuzz_lib.zig");
const protocol = @import("framework/protocol.zig");
const constants = @import("framework/constants.zig");
const shm_layout = @import("framework/shm_layout.zig");
const auth = @import("framework/auth.zig");
const time_mod = @import("framework/time.zig");
const wal_mod = @import("framework/wal.zig");
const revocations = @import("framework/revocations.zig");
const App = @import("app.zig");
const sim_io = @import("sim_io.zig");
const failure_page = @import("framework/failure_page.zig");
const FailureOutcome = failure_page.Outcome;
const checksum = @import("framework/checksum.zig").checksum;
const http_response = @import("framework/http_response.zig");
const kissly = @import("framework/kissly.zig");
const SimIO = sim_io.SimIO;
const Trace = @import("trace.zig");

const Storage = App.Storage;
const Server = @import("framework/server.zig").ServerType(App, SimIO, Storage);
const StateMachine = App.StateMachineWithType(Storage);

const log = std.log.scoped(.fuzz);

/// The example's tables: a project without Zig code gives the server no
/// schema, so the database is made from the example's file.
const project_schema: [:0]const u8 = @embedFile("project_schema");

const test_key: *const [auth.key_length]u8 = "tiger-web-fuzz-key-0123456789ab!";

/// Comptime: the checksum walks the operations' names.
const registry_checksum = protocol.registry_checksum(App.Operation);

const sidecar_client: usize = 0;
const http_client: usize = 1;
/// The worker process: the server gives it the runs, and it answers
/// each with what the run came to (`worker_answer_maybe`).
const worker_client: usize = 2;
const http_listen_fd: SimIO.fd_t = 1;
const sidecar_listen_fd: SimIO.fd_t = 2;

/// The most data a RESULT carries: a frame less its tag, id and flag.
const answer_max: u32 = Server.handle_answer_max;

/// What one request may take, in ticks, before the server is stuck: a
/// sidecar response timeout, which an answer the server ignores waits
/// out, and as long again for the rest.
const request_ticks_max: u32 = 2 * constants.sidecar_response_timeout_ticks + 200;

/// The most bytes of page a response carries, worked out here as the
/// simulation's tests work it out, and checked against the server's
/// own numbers in `main`: a connection's send buffer (65,536) or a large
/// one (131,072), less the full page's header reserve (512), or less the
/// event stream's headers with room for a cookie (352) and one patch
/// event's framing (48).
fn page_max(buffer: Buffer, datastar: bool) u32 {
    return if (datastar) buffer_size(buffer) - 352 - 48 else buffer_size(buffer) - 512;
}

const Buffer = enum { connection, large };

fn buffer_size(buffer: Buffer) u32 {
    return switch (buffer) {
        .connection => 65_536,
        .large => 131_072,
    };
}

/// The clients a request can be: a navigation, a Datastar request, or a
/// call of the browser's engine. Never drawn: the model derives it from
/// the headers the request carries (`client_model`).
const RequestForm = enum { page, datastar, engine };

/// The headers that say which client a request is, each drawn on its
/// own (`headers_draw`), so that every combination is sent, the
/// contradictory ones too.
const Headers = struct {
    /// `Datastar-Request: true`.
    datastar: bool,
    /// `Kissly-Request: <page> <order>`: its order may be 0 (a page's
    /// stream, or its reopening: not a call).
    kissly: ?struct { page: u128, order: u32 },
    build: BuildMode,
    /// `Kissly-Stream: 1`, sent with or without `Kissly-Request`
    /// (meaningless without it).
    stream: bool,
};

/// `Kissly-Build`: the server's, another (another value, or the
/// server's in capitals, a shape no build has), or none.
const BuildMode = enum { right, wrong, absent };

/// Which client the request is, as the server must decide it, written
/// here from the rule and not with `server_answers.client_of`: with an
/// engine (every server of this binary has one), a request carrying
/// `Kissly-Request` is the engine's, whatever else it says, a
/// `Datastar-Request` beside it ignored; otherwise Datastar's when it
/// says so; otherwise a navigation.
fn client_model(headers: Headers) RequestForm {
    comptime assert(App.engine_build != 0);
    if (headers.kissly != null) return .engine;
    if (headers.datastar) return .datastar;
    return .page;
}

/// The order of dispatch every CALL of the request must carry: the
/// page and order `Kissly-Request` states when its order is not 0,
/// none otherwise.
fn dispatch_model(headers: Headers) @import("framework/http.zig").Dispatch {
    const stated = headers.kissly orelse return .none;
    if (stated.order == 0) return .none;
    assert(stated.page != 0);
    return .{ .page = stated.page, .order = stated.order };
}

/// The forms of an answer, as the server chooses them
/// (`server_answers.Form`), modelled here: a call's is the engine's
/// event whatever it is routed to; a navigation's is the engine's
/// document when its operation's page uses the engine. A request that
/// holds a stream's place and is routed to a live operation is answered
/// with its stream's first event: the engine's or Datastar's, sent from
/// a connection's own buffer, within a stream's event.
const AnswerForm = enum {
    page,
    datastar,
    engine_event,
    engine_document,
    stream_engine,
    stream_datastar,
};

fn answer_form_of(form: RequestForm, operation: App.Operation, stream: bool) AnswerForm {
    if (stream) {
        assert(App.is_live(operation));
        return switch (form) {
            .page => unreachable,
            .datastar => .stream_datastar,
            .engine => .stream_engine,
        };
    }
    return switch (form) {
        .page => if (App.engine_page(operation)) .engine_document else .page,
        .datastar => .datastar,
        .engine => .engine_event,
    };
}

/// The forms that keep the list whole: the engine's.
fn answer_form_engine(form: AnswerForm) bool {
    return form == .engine_event or form == .engine_document or form == .stream_engine;
}

fn answer_form_stream(form: AnswerForm) bool {
    return form == .stream_engine or form == .stream_datastar;
}

/// The most bytes of page a Datastar stream's first event carries, of
/// one line: a connection's buffer (65,536) less a stream's headers and
/// its chunk's size line (391), its CR LF (2) and the patch event's
/// framing (48). Checked against the server's in `main`.
const stream_datastar_page_max = 65_536 - 391 - 2 - 48;

/// The engine's limits, worked out here as `page_max` works out a
/// page's, and checked against the server's in `engine_budgets_check`:
/// an event stream's headers with room for a cookie (352); a document's
/// header reserve (512); a stream's event, what a connection's buffer
/// leaves after a stream's headers, its chunk's size line (391) and its
/// CR LF (2).
const engine_event_headers = 352;
const engine_document_headers = 512;
const engine_stream_event_max = 65_536 - 391 - 2;

/// The bytes the engine's forms add to one html item of letters, at
/// least one: an event's name, stamp and end (90) and the item's one
/// data line (12); a document's wrap (127), and its answer script (108,
/// and 5 for `live`).
const engine_event_one_overhead = 90 + 12;

fn engine_document_one_overhead(live: bool) u32 {
    return 127 + 108 + @as(u32, if (live) 5 else 0);
}

/// The most bytes of page an answer in `form` carries in `buffer`, as
/// one html item of letters for the engine's forms (the limit cases are
/// built so). A live page's document is held to a stream's event too.
/// A stream's first event is sent from the connection's own buffer,
/// whichever `buffer` is asked.
fn page_budget(form: AnswerForm, buffer: Buffer, live: bool) u32 {
    return switch (form) {
        .stream_datastar => stream_datastar_page_max,
        .stream_engine => engine_stream_event_max - engine_event_one_overhead,
        .page => page_max(buffer, false),
        .datastar => page_max(buffer, true),
        .engine_event => buffer_size(buffer) - engine_event_headers - engine_event_one_overhead,
        .engine_document => document: {
            const fits = buffer_size(buffer) - engine_document_headers -
                engine_document_one_overhead(live);
            if (buffer == .large and live) {
                break :document @min(fits, engine_stream_event_max - engine_event_one_overhead);
            }
            break :document fits;
        },
    };
}

/// The SDK's `page_max`: the page of one line every form of answer
/// delivers from a large buffer, the smallest of their budgets (the
/// CALL does not say which form a request is answered in): a full
/// page's, Datastar's, the engine's event's, and a live page's document
/// (the longest script), not held to a stream's event here.
fn sdk_page_max() u32 {
    const document = buffer_size(.large) - engine_document_headers -
        engine_document_one_overhead(true);
    return @min(
        @min(page_max(.large, false), page_max(.large, true)),
        @min(page_budget(.engine_event, .large, false), document),
    );
}

const datastar_event_head = "event: datastar-patch-elements\ndata: elements ";
const datastar_event_tail = "\n\n";
const sse = @import("framework/sse.zig");
const json_validate = @import("framework/json_validate.zig");
const unmapped_body = "invalid request\n";

/// The write every built answer makes: one row of `login_codes`, whose
/// email is the primary key. `taken` is there from the start, so a
/// write of it fails.
const insert_sql = "INSERT INTO login_codes (email, code, expires_at) VALUES (?1, ?2, 1);";
const taken_email = "taken";

/// The same row, from a statement of `parameters_max` placeholders: the
/// email, the code, and 253 nulls the statement reads.
const insert_sql_parameters_max = sql: {
    @setEvalBranchQuota(100_000);
    var sql: []const u8 = "INSERT INTO login_codes (email, code, expires_at) " ++
        "SELECT ?1, ?2, 1 WHERE coalesce(?3";
    for (4..protocol.parameters_max + 1) |n| sql = sql ++ std.fmt.comptimePrint(", ?{d}", .{n});
    break :sql sql ++ ") IS NULL;";
};

comptime {
    assert(insert_sql_parameters_max.len <= protocol.sql_max);
    assert(insert_sql.len < protocol.sql_max);
}

/// A prefetch query a two-trip declaration makes: rows of `login_codes`,
/// one text parameter.
const declaration_sql = "SELECT email FROM login_codes WHERE email = ?1";

/// The operations a sidecar's `route` may name: those of a route, but
/// the one this project gives a native handler.
const route_operations = operations: {
    var list: []const App.Operation = &.{};
    for (App.routes) |route| {
        if (route.operation == @import("project").native_operation) continue;
        for (list) |seen| {
            if (seen == route.operation) break;
        } else list = list ++ .{route.operation};
    }
    break :operations list;
};

const worker_operations = operations: {
    var list: []const App.Operation = &.{};
    for (std.enums.values(App.Operation)) |operation| {
        if (operation.is_worker()) list = list ++ .{operation};
    }
    break :operations list;
};

/// The operations a route may name whose pages use the engine: a
/// navigation routed to one is answered with the engine's document.
const engine_page_operations = operations: {
    var list: []const App.Operation = &.{};
    for (route_operations) |operation| {
        if (App.engine_page(operation)) list = list ++ .{operation};
    }
    break :operations list;
};

comptime {
    assert(route_operations.len > 0);
    assert(worker_operations.len > 0);
    assert(engine_page_operations.len > 0);
}

fn route_operation(value: u16) bool {
    for (route_operations) |operation| {
        if (@intFromEnum(operation) == value) return true;
    }
    return false;
}

// =====================================================================
// What the generator chooses.
// =====================================================================

/// What the server must do with a RESULT, as its construction says.
const Verdict = enum {
    accept,
    /// Refused whole as a protocol violation: not readable, or over a
    /// limit the SDK refuses at the call. The failure page, `.failed`,
    /// and the sidecar's connection is closed.
    refuse,
    /// Refused whole, the sidecar kept: it said it failed, or the answer
    /// is one the SDK does not refuse at the call (writes from a read, a
    /// Datastar page between the two budgets, a route body over
    /// `body_max`). The failure page, `.failed`.
    refuse_kept,
    /// Refused whole (`.failed`); whether as a violation depends on
    /// bytes the construction does not tell.
    refuse_any,
    /// Refused whole for what the server lacks now (room in the pending
    /// index, a large response buffer): asking again can work (the
    /// failure page, `.nothing_applied`).
    nothing_applied,
    /// Taken, and a write of it fails: rolled back, nothing kept (the
    /// failure page, `.failed`).
    fail,
    /// The handler's `route` declined: answered as a request no route
    /// matches.
    unmapped,
    /// Either way; checked whole, not by the construction.
    either,
};

/// `live_read`: a GET of a collection, routed by the server to a live
/// operation whose page uses the engine (`live_route_path`) and run in
/// two trips; with Datastar's header, or the engine's with
/// `Kissly-Stream`, a stream's request.
const RequestKind = enum { one_trip_mutation, one_trip_read, two_trip, live_read };

const FlagMode = enum {
    success,
    failure,
    route_declined,
    rerouted,
    /// A frame the server cannot read as a RESULT: a flag that is none,
    /// a tag that is not a RESULT's, or too short. Ignored, and the
    /// request waits out the sidecar response timeout.
    unreadable,
};

const AnswerMode = enum { valid, mutated, limit, truncated, random, write_fails };

const RouteMode = enum { valid, mutated, limit, truncated, random };

const HandleLimit = enum {
    writes_at,
    writes_over,
    sql_at,
    sql_over,
    sql_empty,
    parameters_max,
    cell_value_max,
    dispatches_at,
    dispatches_over,
    page_connection_at,
    page_connection_over,
    page_large_at,
    page_large_over,
    frame_full,
    session_unknown,
    session_user_zero,
    session_revoke_zero,
    /// A sign-in or sign-out, or a revoke with a sign-in: refused from
    /// a submitted operation or a cron, which have no browser.
    session_no_browser,
    /// A revoke: refused from a read, as its writes are.
    session_revoke_read,
    /// A page of a few bytes: refused from a submitted operation or a
    /// cron, which have no browser and no render.
    page_no_browser,
    /// A keep byte that is neither 0 nor 1: a violation.
    keep_byte_unknown,
    /// Keep beside `ok`: a violation.
    keep_beside_ok,
    /// A refusal with a write it does not keep: failed, none applied.
    refusal_unkept,
    /// A write's rows of a kind none of `RowsKind`: a violation.
    rows_kind_unknown,
    /// A write that expects 2 rows and changes 1: it fails, rolled back.
    rows_mismatch,
    /// Exactly `protocol.items_max` html items: taken, their join the
    /// page (protocol 19).
    items_at,
    /// One item past `protocol.items_max`: a violation.
    items_over,
    /// An item of a kind none of `ItemKind`: a violation.
    item_kind_unknown,
    /// An item cut short (no header, part of one, or bytes past the
    /// end): a violation.
    item_cut_short,
    /// Bytes after the last item: a violation.
    items_trailing,
    /// An html item holding a control byte but TAB, LF and CR: a
    /// violation.
    item_html_control,
    /// An html item that is not valid UTF-8: a violation.
    item_utf8_invalid,
    /// A js or signals item holding `<` or a control byte: a violation.
    item_script_byte,
    /// A js or signals item that is not JSON of its shape: a violation.
    item_script_json,
    /// A valid js or signals item beside the html items: taken in the
    /// engine's forms, which keep the list whole; in the others failed,
    /// the sidecar kept, nothing applied (`items_undeliverable`).
    item_script_valid,
};

const RouteLimit = enum {
    queries_at,
    queries_over,
    declarations_at,
    declarations_over,
    body_at,
    body_over,
    sql_at,
    sql_over,
    sql_empty,
    keys_fewer,
    keys_more,
    key_mode,
    trailing,
    no_query_count,
};

const HandleField = enum {
    status_len,
    write_count,
    sql_len,
    param_count,
    param_tag,
    param_len,
    dispatch_count,
    name_len,
    args_len,
    count_dropped,
    byte_inserted,
    /// The render's list: its count, an item's kind or length, or any
    /// byte of it.
    item_count,
    item_kind,
    item_len,
    item_byte,
};

const RouteField = enum {
    operation,
    body_len,
    query_count,
    query_mode,
    sql_len,
    param_count,
    param_len,
    key_count,
    key_len,
    key_mode,
    trailing,
};

const Weights = struct {
    request: PRNG.EnumWeightsType(RequestKind),
    /// How often each header is sent (`headers_draw`).
    datastar: PRNG.Ratio,
    kissly: PRNG.Ratio,
    stream: PRNG.Ratio,
    build: PRNG.EnumWeightsType(BuildMode),
    flag: PRNG.EnumWeightsType(FlagMode),
    answer: PRNG.EnumWeightsType(AnswerMode),
    route: PRNG.EnumWeightsType(RouteMode),
    handle_limit: PRNG.EnumWeightsType(HandleLimit),
    route_limit: PRNG.EnumWeightsType(RouteLimit),
    handle_field: PRNG.EnumWeightsType(HandleField),
    route_field: PRNG.EnumWeightsType(RouteField),

    /// Swarm weights, as the other fuzzers draw them, but for a few
    /// kept on: without a successful flag or a valid answer nothing is
    /// ever taken, and the property's other half goes unchecked; an
    /// unreadable frame costs a response timeout, so it stays rare.
    fn init(prng: *PRNG) Weights {
        var weights: Weights = .{
            .request = fuzz.random_enum_weights(prng, RequestKind),
            .datastar = PRNG.ratio(prng.int_inclusive(u64, 4), 4),
            .kissly = PRNG.ratio(prng.int_inclusive(u64, 4), 4),
            .stream = PRNG.ratio(prng.int_inclusive(u64, 4), 4),
            .build = fuzz.random_enum_weights(prng, BuildMode),
            .flag = fuzz.random_enum_weights(prng, FlagMode),
            .answer = fuzz.random_enum_weights(prng, AnswerMode),
            .route = fuzz.random_enum_weights(prng, RouteMode),
            .handle_limit = fuzz.random_enum_weights(prng, HandleLimit),
            .route_limit = fuzz.random_enum_weights(prng, RouteLimit),
            .handle_field = fuzz.random_enum_weights(prng, HandleField),
            .route_field = fuzz.random_enum_weights(prng, RouteField),
        };
        weights.flag.success = @max(weights.flag.success, 50);
        weights.flag.unreadable = @min(weights.flag.unreadable, 1);
        // At 1 in a few hundred, a seed could run 2,000 results with no
        // answer taken (seed 12, 2026-12-10).
        weights.answer.valid = @max(weights.answer.valid, 10);
        weights.route.valid = @max(weights.route.valid, 10);
        // A call of another build is told so before any CALL: kept to
        // about one in ten, or the engine's answers go unchecked.
        weights.build.right = @max(weights.build.right, 100);
        weights.build.wrong = @min(weights.build.wrong, 5);
        weights.build.absent = @min(weights.build.absent, 5);
        return weights;
    }
};

// =====================================================================
// Encoding.
// =====================================================================

const Encoder = struct {
    buf: []u8,
    len: u32 = 0,

    fn int(encoder: *Encoder, comptime T: type, value: T) void {
        std.mem.writeInt(T, encoder.buf[encoder.len..][0..@sizeOf(T)], value, .big);
        encoder.len += @sizeOf(T);
    }

    fn bytes(encoder: *Encoder, value: []const u8) void {
        stdx.copy_disjoint(.exact, u8, encoder.buf[encoder.len..][0..value.len], value);
        encoder.len += @intCast(value.len);
    }

    /// `count` letters, which a test can tell apart from any framing.
    fn letters(encoder: *Encoder, prng: *PRNG, count: u32) void {
        for (encoder.buf[encoder.len..][0..count]) |*byte| {
            byte.* = 'a' + prng.int_inclusive(u8, 25);
        }
        encoder.len += count;
    }

    fn room(encoder: *const Encoder) u32 {
        return @intCast(encoder.buf.len - encoder.len);
    }
};

/// The handle answer a request or a submitted operation is given, as
/// far as its verdict depends on them.
const HandleContext = struct {
    mutation: bool,
    /// The form of the request's answer; null for a submitted operation
    /// or a cron's run, which have no page.
    form: ?AnswerForm,
    /// The operation's page is live: an engine's document is held to a
    /// stream's event too.
    live: bool = false,
    pool_free: u8,
    /// The dispatches the pending index has room for.
    dispatch_room: u8,
};

/// How a built handle answer is made: valid but for what is named.
const HandleShape = struct {
    writes: u8 = 0,
    /// One write whose SQL is this many bytes (spaces after the insert;
    /// zero is none at all).
    sql_len_index: ?u8 = null,
    sql_len: u16 = 0,
    parameters_max_index: ?u8 = null,
    code_len_index: ?u8 = null,
    code_len: u32 = 0,
    /// One write of an email that is taken: the database refuses it.
    fails_index: ?u8 = null,
    dispatches: u8 = 0,
    page_len: u32 = 0,
    /// The last write's code makes the answer exactly `answer_max`
    /// bytes, with a page of `page_len`.
    frame_full: bool = false,
    session: SessionShape = .none,
    /// A status the project does not have, which the server takes as
    /// `storage_error`: a refusal. Otherwise `ok`.
    status_unknown: bool = false,
    /// The keep byte (protocol 17): 1 keeps a refusal's writes and
    /// dispatches, and is refused beside `ok`; past 1, refused.
    keep: u8 = 0,
    /// A write that expects 2 rows of the 1 it changes: it fails.
    rows_wrong_index: ?u8 = null,
    /// The first write's rows of a kind past the kinds: a violation.
    rows_kind: u8 = 0,
    /// The html items the page is split into (protocol 19): their join,
    /// in order, is the page. Past `protocol.items_max`, a violation.
    items: u8 = 0,
    /// What is wrong with the list, when something is.
    items_fault: ItemsFault = .none,
};

/// What is wrong with a built render's list (`HandleLimit`'s cases of
/// items). Each but `script_valid` is a violation.
const ItemsFault = enum {
    none,
    kind_unknown,
    cut_short,
    trailing,
    html_control,
    utf8_invalid,
    /// A js or signals item added beside the html items: one with `<` or
    /// a control byte, one that is not JSON of its shape, or a valid one.
    script_byte,
    script_json,
    script_valid,

    fn script(fault: ItemsFault) bool {
        return fault == .script_byte or fault == .script_json or fault == .script_valid;
    }
};

/// The most items a built list holds: one past the limit.
const items_built_max = protocol.items_max + 1;

/// The room a list with a fault is kept beside its page: a script item
/// and its header, or the bytes a fault appends.
const items_fault_room = 256;

/// A built list as the server must count it: the count byte it carries
/// and the length of its html items joined; for the engine's forms, the
/// bytes its answer takes in its buffer and whether it fits (its buffer,
/// and for a live page's document a stream's event), when it reads.
const List = struct {
    count: u8,
    page_len: u32,
    engine_size: usize = 0,
    engine_fits: bool = true,
};

/// The session part of a built handle answer: none, a sign-in (as a
/// user not zero), a sign-out, a revoke of a user of the pool, or a
/// revoke with a sign-in as it; or one the server refuses, a byte that
/// is none of them or one that names user zero.
const SessionShape = enum {
    none,
    sign_in,
    sign_out,
    revoke,
    revoke_sign_in,
    unknown_byte,
    sign_in_zero,
    revoke_zero,
};

/// The users cookies and revokes name, few so that they meet.
const users_pool = [_]u128{ 0x11, 0x22, 0x33, 0x44 };

const writes_built_max = protocol.writes_max + 1;
const dispatches_built_max = constants.dispatches_per_handle_max + 1;

/// A row a taken answer must leave in the database: its email and code,
/// where they are in the answer.
const Row = struct { email_at: u32, email_len: u32, code_at: u32, code_len: u32 };

/// Where the sections of a built handle answer are.
const HandleRecord = struct {
    verdict: Verdict,
    len: u32,
    /// The write count's byte; the rows each write expects follow it,
    /// then the writes (`writes_start`).
    write_count_at: u32,
    writes_start: u32,
    write_count: u8,
    /// The dispatch count's byte: where the writes end.
    dispatch_count_at: u32,
    dispatch_count: u8,
    /// The render's list: its count byte, after the dispatches, to the
    /// end; each item's header; the items written, and the length of
    /// the page their html joins into.
    items_at: u32,
    item_count: u8 = 0,
    item_at: [items_built_max]u32 = undefined,
    page_len: u32 = 0,
    rows: [writes_built_max]Row = undefined,
    /// The session change it carries, when it is one the server takes.
    session: App.SessionAction = .none,
    /// Each write's SQL length, and each dispatch's name length.
    write_at: [writes_built_max]u32 = undefined,
    dispatch_at: [dispatches_built_max]u32 = undefined,
};

/// Where the sections of a built route result are.
const RouteRecord = struct {
    verdict: Verdict,
    len: u32,
    operation: u16,
    body_len: u32,
    query_count: u8,
    /// Each declaration's mode byte, and each key's length byte.
    query_at: [queries_built_max]u32 = undefined,
    key_count_at: u32,
    key_at: [queries_built_max]u32 = undefined,
};

const queries_built_max = protocol.queries_max + 1;

const route_body_at = 2 + 16 + 2;

const RouteShape = struct {
    operation: u16,
    body_len: u32,
    queries: u8,
    /// Each query's text parameter: `text_len` bytes, or, for the
    /// declarations at their limit, the three of `text_lens`.
    text_len: u32,
    text_lens: ?[3]u32 = null,
    sql_len_index: ?u8 = null,
    sql_len: u16 = 0,
    /// Keys written past (or short of) one per query.
    keys_delta: i8 = 0,
    key_mode_wrong_index: ?u8 = null,
    trailing: u8 = 0,
    /// No declarations at all: the route result ends with its body.
    no_query_count: bool = false,
};

// =====================================================================
// The environment: a server, a sidecar, a client.
// =====================================================================

const Expect = enum {
    /// The request waits for a RESULT that decides its response.
    pending,
    /// As `pending`, but the sidecar was closed meanwhile: a response
    /// before a RESULT is the failure page, `.nothing_applied` (the
    /// request was given to the process that went, or found none). It
    /// may instead reach the process that replaces it.
    pending_or_nothing_applied,
    page,
    /// The failure page, `.failed`: its answer was refused.
    refused,
    /// The failure page, `.nothing_applied`.
    nothing_applied,
    /// The failure page, `.failed`: a write of its answer failed.
    failed,
    unmapped,
    /// A handle answer either way: its bytes are kept to account for
    /// the page sent against the log entry made.
    either_handle,
    /// A route result either way: refused, or a handle_render CALL
    /// comes whose operation, body and row set count are the route
    /// result's own bytes.
    either_route,
    /// A call of the engine of another build, or of none: the engine's
    /// notice, before any CALL.
    out_of_date,
};

/// A response in a stream's form: its headers, then its first chunk,
/// the first event (`event`), or the retry a refused stream request is
/// told (`retry`, then for the engine the terminating chunk).
const StreamResponse = enum { none, event, retry };

/// The request in flight, and what its response must be.
const Request = struct {
    active: bool = false,
    kind: RequestKind = undefined,
    /// The client the model says it is (`client_model`).
    form: RequestForm = .page,
    /// It asks for a stream (`stream_model`): it is answered with a
    /// stream's first event or told to ask again (`retry`), never with
    /// the failure page, while it holds its place.
    stream: bool = false,
    /// It holds a stream's place, as the model says: from its first
    /// CALL on, while every route result taken named a live operation.
    /// Paired with the server's at each CALL (`stream_place_check`).
    stream_held: bool = false,
    /// A route result either way named an operation that is not live:
    /// taken, the place is let go; refused, it is held.
    stream_ambiguous: bool = false,
    /// What its response turned out to be, when it is a stream's.
    stream_response: StreamResponse = .none,
    /// The form of the answer of its last handle_render CALL, and
    /// whether that operation's page is live.
    answer_form: AnswerForm = .page,
    live: bool = false,
    /// The order of dispatch a call states (`Kissly-Request`): every
    /// CALL of it carries it; none for any other request.
    dispatch: @import("framework/http.zig").Dispatch = .none,
    ticks: u32 = 0,
    expect: Expect = .pending,
    /// The list of `.page`, or the answer of `.either_handle`, or the
    /// route result of `.either_route`, or one a handle_render CALL must
    /// follow (`route_follows`).
    saved_len: u32 = 0,
    /// A route result was taken: the next CALL is its handle_render.
    route_follows: bool = false,
    /// What its first CALL carried (the time, the visitor and the
    /// user): every CALL of it carries the same. Null before its first
    /// CALL.
    context: ?protocol.OperationContext = null,
    /// The identity its cookie names, signed with the key; null when it
    /// sent none or one that does not verify: then it is a new visitor.
    cookie: ?auth.CookieIdentity = null,
    /// The cookie's bytes, which the client sends.
    cookie_buf: [auth.cookie_value_max]u8 = undefined,
    /// The session change of the answer `.page` shows.
    session: App.SessionAction = .none,
    /// The user the cookie's session names when the request starts:
    /// its user, or zero when the session is over (the model's).
    user_expected: u128 = 0,
    /// A revoke of the cookie's user committed while the request was
    /// in flight: its identity may have been resolved either side.
    user_ambiguous: bool = false,
    /// The newest cutoff committed when its answer was taken: a
    /// sign-in's cookie is stamped after it.
    stamp_floor_ms: i64 = 0,
    /// What `.either_handle` changed when it was taken.
    either_entry_len: u32 = 0,
    either_rows_delta: i64 = 0,
    either_changes_delta: i64 = 0,
};

const Stats = struct {
    requests: u64 = 0,
    results: u64 = 0,
    accepted: u64 = 0,
    refused: u64 = 0,
    failed: u64 = 0,
    unmapped: u64 = 0,
    either_accepted: u64 = 0,
    routes_accepted: u64 = 0,
    submitted: u64 = 0,
    submitted_accepted: u64 = 0,
    /// What the worker process answered its runs with, the stopped runs
    /// it said it was free of, and the times it was killed.
    runs_none: u64 = 0,
    runs_named: u64 = 0,
    runs_threw: u64 = 0,
    runs_stopped: u64 = 0,
    worker_kills: u64 = 0,
    crons: u64 = 0,
    crons_accepted: u64 = 0,
    pages_large: u64 = 0,
    /// Answers taken in the engine's forms, and calls of another build.
    engine_events: u64 = 0,
    engine_documents: u64 = 0,
    out_of_date: u64 = 0,
    /// Requests that carried both clients' headers, and those whose
    /// `Kissly-Request` stated order 0.
    both_headers: u64 = 0,
    order_zero: u64 = 0,
    /// Streams' first events checked (the engine's, Datastar's), and
    /// stream requests told to ask again.
    stream_events_engine: u64 = 0,
    stream_events_datastar: u64 = 0,
    stream_retries: u64 = 0,
    /// A stream's re-render CALL, answered with the failure flag.
    stream_rerenders: u64 = 0,
    timeouts: u64 = 0,
    violations: u64 = 0,
    kills: u64 = 0,
    /// Responses whose cookie signs in or out, and those whose cookie
    /// is a new visitor's.
    sessions: u64 = 0,
    new_visitors: u64 = 0,
    /// Revokes committed, and cookies whose session was over (expired,
    /// revoked, ahead of the clock) rewritten to name nobody.
    revokes: u64 = 0,
    sessions_ended: u64 = 0,
};

const Env = struct {
    allocator: std.mem.Allocator,
    prng: PRNG,
    weights: Weights,
    /// How often, each tick, a worker CALL is answered: rarely enough,
    /// for some seeds, that runs miss their deadline (and are stopped,
    /// and their process killed past its grace) and dispatches fill the
    /// pending index.
    worker_answer: PRNG.Ratio,

    io: SimIO,
    time_sim: time_mod.TimeSim,
    storage: Storage,
    sm: StateMachine,
    tracer: Trace.Tracer,
    wal: App.Wal,
    server: Server,
    /// The log, opened to read what the server appends (the server's
    /// descriptor is write-only).
    wal_read_fd: std.posix.fd_t,

    /// The simulated sidecar process: its id, and the last CALL it saw
    /// in each slot.
    process: u64,
    seen: [Server.pipeline_slots_max]u32,
    /// The simulated worker process's id: a new one each time it starts.
    worker_process: u64,

    answer: []u8,
    saved: []u8,
    entry: []u8,
    /// A Datastar page read back from its event, and the page as the
    /// browser gets it (`page_check`): each the size of a response.
    read_buf: []u8,
    expected_buf: []u8,
    /// The page an `either` answer taken gives: its html items joined.
    page_buf: []u8,
    request: Request,
    /// The model of `tiger_web_revoked` for the pool's users (zero for
    /// none), from the log entries the revokes made, and the newest
    /// cutoff of any user.
    revoked_ms: [users_pool.len]i64,
    cutoff_newest_ms: i64,
    email_next: u32,
    post_next: u32,
    stats: Stats,

    dir_buf: [128]u8,
    dir_len: usize,
    wal_path_buf: [160]u8,
};

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    comptime_check_budgets();
    scripts_check();
    const events_max = args.events_max orelse 2_000;

    const env = try allocator.create(Env);
    defer allocator.destroy(env);

    try env_init(env, allocator, args.seed);
    defer env_deinit(env);

    engine_budgets_check(env);
    sidecar_connect(env);
    worker_connect(env);
    while (env.stats.results < events_max) step(env);
    request_finish(env);
    drain(env);

    log.info("sidecar answer fuzz: requests={d} results={d} accepted={d} refused={d} " ++
        "failed={d} unmapped={d} either_accepted={d} routes_accepted={d} " ++
        "submitted={d} submitted_accepted={d} crons={d} crons_accepted={d} " ++
        "pages_large={d} engine_events={d} engine_documents={d} out_of_date={d} " ++
        "timeouts={d} violations={d} kills={d} sessions={d} " ++
        "new_visitors={d} revokes={d} sessions_ended={d} runs_none={d} runs_named={d} " ++
        "runs_threw={d} runs_stopped={d} worker_kills={d}", .{
        env.stats.requests,
        env.stats.results,
        env.stats.accepted,
        env.stats.refused,
        env.stats.failed,
        env.stats.unmapped,
        env.stats.either_accepted,
        env.stats.routes_accepted,
        env.stats.submitted,
        env.stats.submitted_accepted,
        env.stats.crons,
        env.stats.crons_accepted,
        env.stats.pages_large,
        env.stats.engine_events,
        env.stats.engine_documents,
        env.stats.out_of_date,
        env.stats.timeouts,
        env.stats.violations,
        env.stats.kills,
        env.stats.sessions,
        env.stats.new_visitors,
        env.stats.revokes,
        env.stats.sessions_ended,
        env.stats.runs_none,
        env.stats.runs_named,
        env.stats.runs_threw,
        env.stats.runs_stopped,
        env.stats.worker_kills,
    });
    log.info("sidecar answer fuzz: clients: both_headers={d} order_zero={d} " ++
        "stream_events_engine={d} stream_events_datastar={d} stream_retries={d} " ++
        "stream_rerenders={d}", .{
        env.stats.both_headers,
        env.stats.order_zero,
        env.stats.stream_events_engine,
        env.stats.stream_events_datastar,
        env.stats.stream_retries,
        env.stats.stream_rerenders,
    });
    assert(env.stats.results >= events_max);
    if (events_max >= 500) {
        // The run reached both halves of the property.
        assert(env.stats.accepted > 0);
        assert(env.stats.refused > 0);
    }
}

const FuzzArgs = fuzz.FuzzArgs;

fn comptime_check_budgets() void {
    // The budgets worked out here are the server's.
    for ([_]bool{ false, true }) |datastar| {
        assert(App.response_body_max(.connection, datastar) == page_max(.connection, datastar));
        assert(App.response_body_max(.large, datastar) == page_max(.large, datastar));
    }
    assert(sdk_page_max() == http_response.answer_page_max);
    assert(engine_event_headers == sse.headers_max);
    assert(engine_document_headers == http_response.header_reserve);
    assert(engine_stream_event_max == http_response.engine_stream_event_max);
    assert(stream_datastar_page_max == http_response.stream_page_max);
    assert(buffer_size(.connection) == @import("framework/http.zig").send_buf_max);
    assert(buffer_size(.large) == @import("framework/http.zig").response_large_max);
}

/// The engine's budgets worked out here are the server's: for each form,
/// buffer and liveness, one html item of letters at the budget is the
/// limit exactly, in this file's model and in the server's sizes
/// (`http_response`), and one more byte is past it.
fn engine_budgets_check(env: *Env) void {
    const letters = env.expected_buf;
    @memset(letters, 'a');
    for ([_]AnswerForm{ .engine_event, .engine_document }) |form| {
        for ([_]Buffer{ .connection, .large }) |buffer| {
            for ([_]bool{ false, true }) |live| {
                const budget = page_budget(form, buffer, live);
                for ([_]u32{ budget, budget + 1 }) |len| {
                    const bytes = letters[0..len];
                    const items = [_]ModelItem{.{ .kind = .html, .bytes = bytes }};
                    const kissly_items = [_]kissly.Item{.{ .kind = .html, .bytes = bytes }};
                    const sizes = engine_sizes(form, live, &items);
                    const size_server = if (form == .engine_event)
                        http_response.engine_event_size(&kissly_items)
                    else
                        http_response.engine_document_size(&kissly_items, live);
                    assert(sizes.size == size_server);
                    assert(sizes.event == kissly.event_size(&kissly_items));
                    const stream_bound = form == .engine_document and live and buffer == .large;
                    const limit = if (stream_bound)
                        sizes.event <= engine_stream_event_max
                    else
                        sizes.size <= buffer_size(buffer);
                    assert(limit == (len == budget));
                }
            }
        }
    }
    // A stream's first event: one item at its budget fits, one more
    // byte does not, in this file's model and in the server's.
    const budget = page_budget(.stream_engine, .connection, true);
    for ([_]u32{ budget, budget + 1 }) |len| {
        const items = [_]ModelItem{.{ .kind = .html, .bytes = letters[0..len] }};
        const kissly_items = [_]kissly.Item{.{ .kind = .html, .bytes = letters[0..len] }};
        const sizes = engine_sizes(.stream_engine, true, &items);
        assert(sizes.event == kissly.event_size(&kissly_items));
        const fits = http_response.engine_stream_event_fits(&kissly_items);
        assert(fits == (sizes.event <= engine_stream_event_max));
        assert(fits == (len == budget));
    }
    // A Datastar stream's page of one line, by the server's own rule.
    assert(http_response.stream_page_fits(letters[0..stream_datastar_page_max]));
    assert(!http_response.stream_page_fits(letters[0 .. stream_datastar_page_max + 1]));
}

fn env_init(env: *Env, allocator: std.mem.Allocator, seed: u64) !void {
    env.allocator = allocator;
    env.prng = PRNG.from_seed(seed);
    env.weights = Weights.init(&env.prng);
    env.worker_answer = switch (env.prng.int_inclusive(u8, 3)) {
        0 => PRNG.ratio(1, 1),
        1 => PRNG.ratio(1, 8),
        2 => PRNG.ratio(1, 100),
        3 => PRNG.ratio(1, 2_000),
        else => unreachable,
    };
    env.request = .{};
    env.revoked_ms = @splat(0);
    env.cutoff_newest_ms = 0;
    env.email_next = 0;
    env.post_next = 0;
    env.stats = .{};
    env.process = 0x5100;
    env.seen = @splat(0);
    env.worker_process = 0x7100;

    env.answer = try allocator.alloc(u8, answer_max);
    errdefer allocator.free(env.answer);
    env.saved = try allocator.alloc(u8, answer_max);
    errdefer allocator.free(env.saved);
    env.entry = try allocator.alloc(u8, @sizeOf(wal_mod.EntryHeader) + wal_mod.body_max);
    errdefer allocator.free(env.entry);
    env.read_buf = try allocator.alloc(u8, 131_072);
    errdefer allocator.free(env.read_buf);
    env.expected_buf = try allocator.alloc(u8, 131_072);
    errdefer allocator.free(env.expected_buf);
    env.page_buf = try allocator.alloc(u8, answer_max);
    errdefer allocator.free(env.page_buf);

    const dir = try std.fmt.bufPrint(&env.dir_buf, "/tmp/tiger_sidecar_answer_fuzz.{d}.{x}", .{
        std.os.linux.getpid(),
        seed,
    });
    env.dir_len = dir.len;
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    const wal_path = try std.fmt.bufPrintZ(&env.wal_path_buf, "{s}/app.db.wal", .{dir});

    env.storage = try Storage.init(":memory:");
    env.storage.script_execute(project_schema);
    const taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('taken', 'x', 1);";
    assert(env.storage.execute(taken, .{}));

    env.io.init_in_place(env.prng.int(u64));
    env.io.send_now_fault_probability = PRNG.ratio(env.prng.int_inclusive(u64, 3), 4);
    env.time_sim = time_mod.init_time(.{});
    env.sm = StateMachine.init(&env.storage, 0, test_key);
    env.tracer = try Trace.Tracer.init(allocator, env.time_sim.time(), .{});

    var pending_index = App.Wal.PendingIndex{};
    env.wal = try App.Wal.open(wal_path, &pending_index, &env.storage, env.prng.int(u128) | 1);
    env.wal_read_fd = try std.posix.open(wal_path, .{ .ACCMODE = .RDONLY }, 0);
    env.server = try Server.init(
        allocator,
        &env.io,
        &env.sm,
        &env.tracer,
        http_listen_fd,
        env.time_sim.time(),
        &env.wal,
        pending_index,
    );
    env.server.wire_connections();
    try env.server.wire_sidecar_test(allocator);
    env.server.sidecar_bus.listen_fd = sidecar_listen_fd;
    client_connect(env);
}

fn env_deinit(env: *Env) void {
    if (env.io.clients[sidecar_client].connected) env.io.disconnect_client(sidecar_client);
    if (env.io.clients[worker_client].connected) env.io.disconnect_client(worker_client);
    for (0..request_ticks_max) |_| {
        if (bus_connections_closed(env)) break;
        tick(env);
    } else @panic("sidecar answer fuzz: the sidecar's connection did not close");
    env.server.deinit(env.allocator);
    env.tracer.deinit(env.allocator);
    std.posix.close(env.wal_read_fd);
    env.wal.deinit();
    env.storage.deinit();
    std.fs.cwd().deleteTree(env.dir_buf[0..env.dir_len]) catch {};
    env.allocator.free(env.page_buf);
    env.allocator.free(env.expected_buf);
    env.allocator.free(env.read_buf);
    env.allocator.free(env.entry);
    env.allocator.free(env.saved);
    env.allocator.free(env.answer);
}

fn bus_connections_closed(env: *Env) bool {
    for (&env.server.sidecar_bus.connections) |*connection| {
        if (connection.state != .closed) return false;
    }
    return true;
}

fn tick(env: *Env) void {
    env.server.tick();
    _ = kills_take(env);
    env.io.run_for_ns(constants.tick_ms * std.time.ns_per_ms);
    _ = kills_take(env);
}

/// Take the kills the server asked for, as main.zig does after each
/// call into the server, by the pid each connection was accepted with:
/// of the request process, for an answer that broke the protocol; or
/// of the worker process, for a stopped run it did not say it was free
/// of within the grace, or after a run that did not end cleanly (it
/// threw, or was stopped), which replaces it (`worker_ensure` starts
/// another); or of a worker process whose connection closed with no
/// word of the server's, which the fuzzer closed itself, at its end:
/// gone already (`Server.sidecar_worker_closed`).
/// True when the request process's was one.
fn kills_take(env: *Env) bool {
    var killed = false;
    for (0..2 + 1) |_| {
        const pid = env.server.sidecar_kill_take() orelse return killed;
        const worker = &env.io.clients[worker_client];
        if (worker.fd > 0 and pid == env.io.client_peer_pid(worker_client)) {
            if (worker.connected) {
                env.io.disconnect_client(worker_client);
                env.stats.worker_kills += 1;
            }
            continue;
        }
        assert(pid == env.io.client_peer_pid(sidecar_client));
        // One request process: one kill at a time.
        assert(!killed);
        killed = true;
        env.stats.kills += 1;
    }
    unreachable;
}

/// No connection of the bus is the client's: the server has seen it
/// close.
fn connection_closed(env: *Env, client: usize) bool {
    const fd = env.io.clients[client].fd;
    for (&env.server.sidecar_bus.connections) |*connection| {
        if (connection.state != .closed and connection.fd == fd) return false;
    }
    return true;
}

fn client_connect(env: *Env) void {
    env.io.connect_client(http_client, http_listen_fd);
    for (0..request_ticks_max) |_| {
        tick(env);
        if (env.io.clients[http_client].accepted) return;
    }
    @panic("sidecar answer fuzz: the client's connection was not accepted");
}

/// A sidecar process connects and says READY. A new process each time:
/// it has seen no CALL.
fn sidecar_connect(env: *Env) void {
    assert(!env.server.sidecar_any_ready());
    env.process += 0x1_0000;
    env.seen = @splat(0);
    env.io.connect_client(sidecar_client, sidecar_listen_fd);
    for (0..request_ticks_max) |_| {
        tick(env);
        if (env.io.clients[sidecar_client].accepted) break;
    } else @panic("sidecar answer fuzz: the sidecar's connection was not accepted");

    var ready: [protocol.ready_frame_size]u8 = undefined;
    protocol.build_ready_frame(
        &ready,
        registry_checksum,
        env.process,
        0,
        App.build_digest,
        .requests,
    );
    var wire: [8 + protocol.ready_frame_size]u8 = undefined;
    env.io.inject_bytes(sidecar_client, sim_io.build_wire_frame(&wire, &ready));
    for (0..request_ticks_max) |_| {
        tick(env);
        if (env.server.sidecar_any_ready()) return;
    }
    @panic("sidecar answer fuzz: READY was not taken");
}

/// The server closed the sidecar's connection (it waited out a RESULT
/// it could not read, or one broke the protocol): the process is gone,
/// and another starts.
fn sidecar_ensure(env: *Env) void {
    if (env.server.sidecar_any_ready()) return;
    if (env.io.clients[sidecar_client].connected) env.io.disconnect_client(sidecar_client);
    for (0..request_ticks_max) |_| {
        if (connection_closed(env, sidecar_client)) break;
        tick(env);
    } else @panic("sidecar answer fuzz: the sidecar's connection did not close");
    sidecar_connect(env);
}

/// The worker process connects and says READY, as a worker: the server
/// gives it runs and never a request. A new process each time.
fn worker_connect(env: *Env) void {
    assert(!env.io.clients[worker_client].connected);
    env.worker_process += 0x1_0000;
    env.io.connect_client(worker_client, sidecar_listen_fd);
    for (0..request_ticks_max) |_| {
        tick(env);
        if (env.io.clients[worker_client].accepted) break;
    } else @panic("sidecar answer fuzz: the worker's connection was not accepted");

    var ready: [protocol.ready_frame_size]u8 = undefined;
    protocol.build_ready_frame(
        &ready,
        registry_checksum,
        env.worker_process,
        0,
        App.build_digest,
        .worker,
    );
    var wire: [8 + protocol.ready_frame_size]u8 = undefined;
    env.io.inject_bytes(worker_client, sim_io.build_wire_frame(&wire, &ready));
    for (0..request_ticks_max) |_| {
        tick(env);
        if (worker_ready(env)) return;
    }
    @panic("sidecar answer fuzz: the worker's READY was not taken");
}

fn worker_ready(env: *const Env) bool {
    for (&env.server.sidecar_channels) |*channel| {
        if (channel.ready and channel.process == env.worker_process) {
            assert(channel.role == .worker);
            return true;
        }
    }
    return false;
}

/// The server killed the worker process (`kills_take`): once it has
/// seen it close, another starts.
fn worker_ensure(env: *Env) void {
    if (env.io.clients[worker_client].connected) return;
    for (0..request_ticks_max) |_| {
        if (connection_closed(env, worker_client)) break;
        tick(env);
    } else @panic("sidecar answer fuzz: the worker's connection did not close");
    worker_connect(env);
}

// =====================================================================
// The driver.
// =====================================================================

fn step(env: *Env) void {
    // First: a violation answered in the last step closed the sidecar,
    // and a request sent before another starts would find none.
    sidecar_ensure(env);
    if (!env.request.active) request_start(env);
    tick(env);
    sidecar_ensure(env);
    worker_ensure(env);
    calls_answer(env);
    worker_answer_maybe(env);
    request_poll(env);
}

fn calls_answer(env: *Env) void {
    // Each answer may bring the next CALL (a route result's
    // handle_render, a submitted operation's): at most one per slot,
    // twice over, in one step.
    for (0..2 * Server.pipeline_slots_max) |_| {
        const call = call_next(env) orelse return;
        call_answer(env, call);
    }
}

/// The request in flight is done when its client has the response: then
/// it is checked.
fn request_poll(env: *Env) void {
    if (!env.request.active) return;
    env.request.ticks += 1;
    if (env.request.ticks > request_ticks_max) {
        std.debug.panic("sidecar answer fuzz: a request took over {d} ticks " ++
            "(kind={s} expect={s})", .{
            request_ticks_max,
            @tagName(env.request.kind),
            @tagName(env.request.expect),
        });
    }
    const response = response_complete(env) orelse return;
    response_check(env, response);
    request_end(env);
}

fn request_start(env: *Env) void {
    const kind = env.prng.enum_weighted(RequestKind, env.weights.request);
    const headers = headers_draw(env);
    const form = client_model(headers);
    env.request = .{
        .active = true,
        .kind = kind,
        .form = form,
        .dispatch = dispatch_model(headers),
    };
    if (headers.kissly != null and headers.build != .right) {
        // A call of another build, or of none: told so before any CALL,
        // whatever else it says.
        env.request.expect = .out_of_date;
    }
    env.request.stream = stream_model(kind, headers, form);
    if (headers.datastar and headers.kissly != null) env.stats.both_headers += 1;
    if (headers.kissly) |stated| {
        if (stated.order == 0) env.stats.order_zero += 1;
    }
    env.stats.requests += 1;
    cookie_choose(env);
    var headers_buf: [256]u8 = undefined;
    const headers_text = headers_write(headers, &headers_buf);
    switch (kind) {
        .one_trip_mutation => {
            env.post_next += 1;
            var body_buf: [128]u8 = undefined;
            const body = std.fmt.bufPrint(
                &body_buf,
                "{{\"id\":\"{x:0>32}\",\"name\":\"Widget\",\"price_cents\":100}}",
                .{@as(u128, env.post_next)},
            ) catch unreachable;
            env.io.inject_post_with_headers(http_client, "/products", body, headers_text);
        },
        // `list_collections`: the server runs its query, one trip.
        .one_trip_read => env.io.inject_get_with_headers(http_client, "/collections", headers_text),
        .two_trip => env.io.inject_post_with_headers(http_client, "/orders", "{}", headers_text),
        .live_read => {
            var path_buf: [live_route_path.len + 32]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, live_route_path ++ "{x:0>32}", .{
                env.prng.int(u128) | 1,
            }) catch unreachable;
            env.io.inject_get_with_headers(http_client, path, headers_text);
        },
    }
}

/// The path of `live_read` (an id follows): the server routes it to a
/// live operation whose page uses the engine, a sidecar's, with no
/// prefetch of the server's, so its first CALL is a route_prefetch.
const live_route_path = "/collections/";

const live_route_operation: App.Operation = operation: {
    var found: ?App.Operation = null;
    for (App.routes) |route| {
        if (!std.mem.eql(u8, route.pattern, live_route_path ++ ":id")) continue;
        if (route.method != .get) continue;
        assert(App.is_live(route.operation));
        assert(App.engine_page(route.operation));
        assert(!route.operation.is_mutation());
        assert(found == null);
        found = route.operation;
    }
    break :operation found.?;
};

comptime {
    assert(route_operation(@intFromEnum(live_route_operation)));
}

/// Each header drawn on its own: Datastar's; the engine's request, with
/// a random page and an order that may be 0; the build, right, wrong or
/// absent; `Kissly-Stream`.
fn headers_draw(env: *Env) Headers {
    const prng = &env.prng;
    const weights = &env.weights;
    return .{
        .datastar = prng.chance(weights.datastar),
        .kissly = if (prng.chance(weights.kissly)) .{
            .page = prng.int(u128) | 1,
            .order = switch (prng.int_inclusive(u8, 3)) {
                0 => 0,
                1 => std.math.maxInt(u32),
                2, 3 => prng.range_inclusive(u32, 1, std.math.maxInt(u32)),
                else => unreachable,
            },
        } else null,
        .build = prng.enum_weighted(BuildMode, weights.build),
        .stream = prng.chance(weights.stream),
    };
}

/// The headers as a client sends them. Datastar's with `Connection:
/// close`, as `SimIO.inject_post_datastar` sends it. A wrong build is
/// another value, or the server's in capitals (no build of that shape).
fn headers_write(headers: Headers, buf: *[256]u8) []const u8 {
    var stream = std.io.fixedBufferStream(buf);
    const writer = stream.writer();
    if (headers.datastar) {
        writer.writeAll("Datastar-Request: true\r\nConnection: close\r\n") catch unreachable;
    }
    if (headers.kissly) |stated| {
        writer.print("Kissly-Request: {x:0>32} {d}\r\n", .{ stated.page, stated.order }) catch
            unreachable;
    }
    switch (headers.build) {
        .right => writer.print("Kissly-Build: {x:0>32}\r\n", .{App.engine_build}) catch
            unreachable,
        .wrong => if (kissly_page_parity(headers)) {
            writer.print("Kissly-Build: {X:0>32}\r\n", .{App.engine_build}) catch unreachable;
        } else {
            const other = App.engine_build ^ (headers_other_bits(headers) | 1);
            writer.print("Kissly-Build: {x:0>32}\r\n", .{other}) catch unreachable;
        },
        .absent => {},
    }
    if (headers.stream) writer.writeAll("Kissly-Stream: 1\r\n") catch unreachable;
    return stream.getWritten();
}

/// Which wrong build a request sends, from its page so that it needs no
/// draw of its own: the capitals need a digit that is a letter.
fn kissly_page_parity(headers: Headers) bool {
    comptime {
        const digits = std.fmt.comptimePrint("{x:0>32}", .{App.engine_build});
        assert(std.mem.indexOfAny(u8, digits, "abcdef") != null);
    }
    const stated = headers.kissly orelse return false;
    return stated.page & 2 == 0;
}

fn headers_other_bits(headers: Headers) u128 {
    const stated = headers.kissly orelse return 0x5a5a;
    return stated.page;
}

/// The request asks for a stream, as the server must decide it
/// (`stream_open`): a GET routed to a live operation, of HTTP/1.1, from
/// Datastar, or from the engine with `Kissly-Stream: 1` and its build.
fn stream_model(kind: RequestKind, headers: Headers, form: RequestForm) bool {
    if (kind != .live_read) return false;
    return switch (form) {
        .page => false,
        .datastar => true,
        .engine => headers.stream and headers.build == .right,
    };
}

/// The cookie the request sends: signed for a visitor, signed in or
/// not; one with a character changed, which does not verify; or none.
fn cookie_choose(env: *Env) void {
    const prng = &env.prng;
    const request = &env.request;
    const user: u128 = switch (prng.int_inclusive(u8, 3)) {
        0 => 0,
        1, 2 => users_pool[prng.index(&users_pool)],
        3 => prng.int(u128) | 1,
        else => unreachable,
    };
    const identity: auth.CookieIdentity = .{
        .visitor = prng.int(u128) | 1,
        .user = user,
        .issued_ms = issued_choose(env, user),
    };
    env.io.cookie = switch (prng.int_inclusive(u8, 3)) {
        0 => .none,
        1, 2 => signed: {
            request.cookie = identity;
            request.user_expected = if (session_valid(env, identity)) user else 0;
            break :signed .{ .raw = auth.sign_cookie(&request.cookie_buf, identity, test_key) };
        },
        3 => forged: {
            const value = auth.sign_cookie(&request.cookie_buf, identity, test_key);
            const characters = "0123456789abcdefA.";
            const at = prng.index(value);
            var character = characters[prng.index(characters)];
            if (character == value[at]) character = if (value[at] == 'A') '0' else 'A';
            request.cookie_buf[at] = character;
            break :forged .{ .raw = value };
        },
        else => unreachable,
    };
}

/// A cookie's stamp: recent, over the lifetime ago, ahead of the
/// clock, or at, before or after its user's cutoff. Away from the
/// bounds by more than a request's ticks, so that the clock moving
/// while the request waits does not change what the session is.
fn issued_choose(env: *Env, user: u128) i64 {
    const prng = &env.prng;
    const now_ms = env.server.state_machine.now_ms;
    assert(now_ms > constants.session_lifetime_ms);
    const hour_ms: u64 = std.time.ms_per_hour;
    const cutoff_ms: i64 = if (pool_index(user)) |index| env.revoked_ms[index] else 0;
    const choice = prng.int_inclusive(u8, 5);
    if (choice >= 3 and cutoff_ms > 0) return cutoff_ms + @as(i64, choice) - 4;
    return switch (choice) {
        0, 3...5 => now_ms - @as(i64, @intCast(prng.int_inclusive(u64, 29 * 24 * hour_ms))),
        1 => now_ms - constants.session_lifetime_ms -
            @as(i64, @intCast(prng.range_inclusive(u64, hour_ms, 48 * hour_ms))),
        2 => now_ms + constants.session_issued_ahead_max_ms +
            @as(i64, @intCast(prng.range_inclusive(u64, hour_ms, 48 * hour_ms))),
        else => unreachable,
    };
}

/// The session a cookie names is valid now, as the model says: within
/// its lifetime, not ahead of the clock, after its user's cutoff.
fn session_valid(env: *const Env, cookie: auth.CookieIdentity) bool {
    if (cookie.user == 0) return true;
    const now_ms = env.server.state_machine.now_ms;
    if (cookie.issued_ms > now_ms + constants.session_issued_ahead_max_ms) return false;
    if (now_ms - cookie.issued_ms > constants.session_lifetime_ms) return false;
    const index = pool_index(cookie.user) orelse return true;
    return cookie.issued_ms > env.revoked_ms[index];
}

fn pool_index(user: u128) ?usize {
    return std.mem.indexOfScalar(u128, &users_pool, user);
}

/// The log entry a RESULT appended, if it records a revoke: the cutoff
/// is at least the operation's time and every cutoff before it, and
/// the table holds it. The model takes it. Then, whatever the entry,
/// the table holds the model for every user of the pool.
fn revoke_observe(env: *Env, call: Call, entry: ?[]const u8) void {
    if (entry) |bytes| {
        const header = entry_header(bytes);
        assert(header.revoke <= 1);
        if (header.revoke == 1) {
            assert(header.entry_flags != .dead_dispatch);
            const cutoff = header.revocation(bytes).?;
            assert(cutoff.before_ms >= call.context.now_ms);
            assert(cutoff.before_ms >= env.cutoff_newest_ms);
            assert(env.storage.revoked_read(cutoff.user).? == cutoff.before_ms);
            env.cutoff_newest_ms = cutoff.before_ms;
            if (pool_index(cutoff.user)) |index| env.revoked_ms[index] = cutoff.before_ms;
            if (env.request.active) {
                if (env.request.cookie) |cookie| {
                    if (cookie.user == cutoff.user) env.request.user_ambiguous = true;
                }
            }
            env.stats.revokes += 1;
        }
    }
    for (users_pool, env.revoked_ms) |user, before_ms| {
        const row = env.storage.revoked_read(user);
        if (before_ms == 0) assert(row == null) else assert(row.? == before_ms);
    }
}

fn request_end(env: *Env) void {
    assert(env.request.active);
    env.request.active = false;
    const client = &env.io.clients[http_client];
    client.recv_len = 0;
    // A stream, or a refusal the server holds: the client goes.
    if (env.request.stream_response != .none) stream_client_close(env);
    // Every large buffer is back: the response is sent, and no other
    // response is being sent.
    assert(env.server.response_pool.free_count() == constants.response_large_buffers_max);
    if (client.server_closed) client_connect(env);
}

/// The client closes its stream's connection (or a refusal's the
/// server holds or is ending), and connects again once the server has
/// let go of it: the stream's place with it.
fn stream_client_close(env: *Env) void {
    assert(!env.request.active);
    const client = &env.io.clients[http_client];
    const fd = client.fd;
    if (client.connected) env.io.disconnect_client(http_client);
    for (0..request_ticks_max) |_| {
        if (request_connection(env) == null) break;
        tick(env);
        sidecar_ensure(env);
        worker_ensure(env);
        calls_answer(env);
    } else @panic("sidecar answer fuzz: a stream's connection did not close");
    assert(client.fd == fd);
    client_connect(env);
}

/// Finish the request in flight, answering what comes, but with no new
/// request.
fn request_finish(env: *Env) void {
    for (0..request_ticks_max + 1) |_| {
        if (!env.request.active) return;
        tick(env);
        sidecar_ensure(env);
        worker_ensure(env);
        calls_answer(env);
        worker_answer_maybe(env);
        request_poll(env);
    }
    unreachable;
}

/// Every run answered and every operation submitted for one run to its
/// end: then nothing is pending, no slot is held, no buffer is out.
fn drain(env: *Env) void {
    assert(!env.request.active);
    env.worker_answer = PRNG.ratio(1, 1);
    const ticks_max = 8 * constants.worker_timeout_max_ticks;
    for (0..ticks_max) |_| {
        if (drained(env)) break;
        tick(env);
        sidecar_ensure(env);
        worker_ensure(env);
        calls_answer(env);
        worker_answer_maybe(env);
    } else @panic("sidecar answer fuzz: the workers did not drain");
    assert(env.server.mutation_turn == null);
    assert(env.server.response_pool.free_count() == constants.response_large_buffers_max);
}

fn drained(env: *Env) bool {
    if (env.server.pending_index.len != 0) return false;
    for (&env.server.worker_dispatch.entries) |*entry| {
        if (entry.state != .free) return false;
    }
    return pipeline_idle(env);
}

fn pipeline_idle(env: *Env) bool {
    for (env.server.pipeline_slots) |*slot| {
        if (slot.stage != .idle) return false;
    }
    return true;
}

/// The response, once the client has all of it and the server is done
/// with the connection: closed, or waiting for the next request.
fn response_complete(env: *Env) ?SimIO.HttpResponse {
    const client = &env.io.clients[http_client];
    const bytes = client.recv_buf[0..client.recv_len];
    const stream_head = sse.stream_status_and_headers;
    if (std.mem.startsWith(u8, bytes, stream_head)) return stream_response_read(env);
    // Not yet told apart from a stream's.
    if (bytes.len < stream_head.len and std.mem.startsWith(u8, stream_head, bytes)) return null;
    if (client.server_closed) return env.io.read_close_response(http_client);
    const response = env.io.read_response(http_client) orelse return null;
    for (env.server.connections) |*connection| {
        if (connection.fd == client.fd) {
            return if (connection.state == .receiving) response else null;
        }
    }
    return null;
}

/// A stream's response, once its first chunk is whole: the first event,
/// or a retry (for the engine, with the terminating chunk after it). Its
/// body is that chunk's bytes. A stream stays open; a Datastar refusal
/// is held: neither waits for the server to close.
fn stream_response_read(env: *Env) ?SimIO.HttpResponse {
    const client = &env.io.clients[http_client];
    const bytes = client.recv_buf[0..client.recv_len];
    const header_end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return null;
    const head = bytes[0 .. header_end + 2];
    // Chunked: no length.
    assert(std.mem.indexOf(u8, head, "Content-Length") == null);
    const rest = bytes[header_end + 4 ..];
    const line_end = std.mem.indexOf(u8, rest, "\r\n") orelse return null;
    const size = std.fmt.parseInt(u32, rest[0..line_end], 16) catch
        @panic("sidecar answer fuzz: a stream's chunk size is not hexadecimal");
    // Never the terminating chunk first.
    assert(size > 0);
    const data_at = line_end + 2;
    if (rest.len < data_at + size + 2) return null;
    const data = rest[data_at..][0..size];
    assert(std.mem.eql(u8, rest[data_at + size ..][0..2], "\r\n"));
    const after = rest[data_at + size + 2 ..];
    const retry = std.mem.startsWith(u8, data, "retry: ");
    if (retry and env.request.form == .engine) {
        // Ended cleanly: the terminating chunk, and nothing after it.
        if (after.len < sse.stream_end_chunk.len) return null;
        assert(std.mem.eql(u8, after, sse.stream_end_chunk));
    }
    if (retry and env.request.form == .datastar) {
        // A Datastar stream is never ended with the terminating chunk.
        assert(!std.mem.startsWith(u8, after, "0\r\n"));
    }
    env.request.stream_response = if (retry) .retry else .event;
    return .{ .status_code = 200, .body = data, .set_cookie = set_cookie_of(head) };
}

/// The `__Host-tiger_id` value a response's headers set, or null; at
/// most one.
fn set_cookie_of(head: []const u8) ?[]const u8 {
    const marker = "\r\nSet-Cookie: " ++ auth.cookie_name ++ "=";
    const at = std.mem.indexOf(u8, head, marker) orelse return null;
    assert(std.mem.lastIndexOf(u8, head, marker).? == at);
    const start = at + marker.len;
    const end = std.mem.indexOfScalarPos(u8, head, start, ';').?;
    return head[start..end];
}

// =====================================================================
// The sidecar: CALLs in, RESULTs out.
// =====================================================================

const CallKind = enum { handle_render, route_prefetch, submitted_prefetch };

const Call = struct {
    slot: u8,
    server_seq: u32,
    request_id: u64,
    kind: CallKind,
    /// The operation's context (its time, visitor and user), which
    /// every CALL here starts its args with
    /// (`protocol.operation_context_size`).
    context: protocol.OperationContext,
    /// The args after it.
    args: []const u8,
};

fn call_next(env: *Env) ?Call {
    // A process whose connection the server closed answers nothing more.
    if (!env.server.sidecar_any_ready()) return null;
    const region = env.server.shm_bus.region orelse return null;
    for (&region.slots, &env.seen, 0..) |*slot, *seen, index| {
        const server_seq = @atomicLoad(u32, &slot.header.server_seq, .acquire);
        if (server_seq <= seen.*) continue;
        seen.* = server_seq;
        if (@atomicLoad(u64, &slot.header.owner, .acquire) != env.process) continue;
        // A CRC of zero: no CALL here, or one withdrawn.
        if (slot.header.request_crc == 0) continue;
        const request_len = slot.header.request_len;
        assert(request_len <= protocol.frame_max);
        assert(shm_layout.crc_frame(request_len, &slot.request) == slot.header.request_crc);

        // [tag][request_id: u64 BE][name_len: u16 BE][name][args]
        const payload = slot.request[0..request_len];
        assert(payload[0] == @intFromEnum(protocol.CallTag.call));
        const name_len = std.mem.readInt(u16, payload[9..11], .big);
        const name = payload[11..][0..name_len];
        const kind = std.meta.stringToEnum(CallKind, name) orelse
            @panic("sidecar answer fuzz: a CALL for a function no sidecar has");
        const context = protocol.operation_context_read(payload[11 + name_len ..]).?;
        // The time of the operation the slot holds, whichever CALL of
        // it this is.
        assert(context.now_ms == env.server.pipeline_slots[index].now_ms);
        return .{
            .slot = @intCast(index),
            .server_seq = server_seq,
            .request_id = std.mem.readInt(u64, payload[1..9], .big),
            .kind = kind,
            .context = context,
            .args = payload[11 + name_len + protocol.operation_context_size ..],
        };
    }
    return null;
}

/// Write a RESULT into the CALL's slot: `[tag][request_id][flag][data]`,
/// or, for `frame`, exactly these bytes.
fn result_write(env: *Env, call: Call, flag: u8, data: []const u8) void {
    const slot = &env.server.shm_bus.region.?.slots[call.slot];
    slot.response[0] = @intFromEnum(protocol.CallTag.result);
    std.mem.writeInt(u64, slot.response[1..9], call.request_id, .big);
    slot.response[9] = flag;
    stdx.copy_disjoint(.exact, u8, slot.response[protocol.result_prefix_size..][0..data.len], data);
    result_publish(slot, @intCast(protocol.result_prefix_size + data.len));
}

fn result_publish(slot: anytype, response_len: u32) void {
    assert(response_len <= protocol.frame_max);
    slot.header.response_len = response_len;
    slot.header.response_crc = shm_layout.crc_frame(response_len, &slot.response);
    slot.header.slot_state = .result_written;
    const current = @atomicLoad(u32, &slot.header.sidecar_seq, .monotonic);
    @atomicStore(u32, &slot.header.sidecar_seq, current +% 1, .release);
}

/// A frame the server reads and cannot use: it is not waited for again,
/// and the request waits out the response timeout.
fn result_write_unreadable(env: *Env, call: Call) void {
    const slot = &env.server.shm_bus.region.?.slots[call.slot];
    var len: u32 = protocol.result_prefix_size;
    slot.response[0] = @intFromEnum(protocol.CallTag.result);
    std.mem.writeInt(u64, slot.response[1..9], call.request_id, .big);
    switch (env.prng.int_inclusive(u8, 2)) {
        // A flag that is none.
        0 => slot.response[9] = env.prng.range_inclusive(u8, 4, 255),
        // A tag that is not a RESULT's.
        1 => slot.response[0] = if (env.prng.boolean())
            @intFromEnum(protocol.CallTag.query)
        else
            env.prng.range_inclusive(u8, 0x14, 255),
        // Too short to be one.
        2 => len = env.prng.range_inclusive(u32, 1, 4),
        else => unreachable,
    }
    result_publish(slot, len);
}

/// The worker process answers one of its runs, now and then: a run
/// out to it with what the run came to (protocol 16: it named nothing,
/// it named one operation its worker may name, or it threw); a run the
/// server stopped with the empty answer, which says it is free. The
/// server takes it at once (`poll`), so that no RESULT here waits to be
/// taken in a poll that checks another: a run that named nothing is
/// resolved by an entry of its own, and the others submit an operation,
/// whose CALLs come to the request process.
fn worker_answer_maybe(env: *Env) void {
    if (!env.prng.chance(env.worker_answer)) return;
    if (!worker_ready(env)) return;
    const dispatch = &env.server.worker_dispatch;
    const region = dispatch.region orelse return;
    for (&dispatch.entries, 0..) |*entry, index| {
        if (entry.owner != env.worker_process) continue;
        const slot = &region.slots[index];
        const answered = @atomicLoad(u32, &slot.header.sidecar_seq, .acquire);
        if (answered == dispatch.server_seqs[index]) continue;
        switch (entry.state) {
            .in_flight => {
                assert(@atomicLoad(u64, &slot.header.owner, .acquire) == env.worker_process);
                worker_answer_run(env, @intCast(index));
            },
            .stopping => {
                assert(@atomicLoad(u64, &slot.header.owner, .acquire) == 0);
                const stopped = entry.dispatch_id();
                slot.header.response_len = 0;
                slot.header.response_crc = shm_layout.crc_frame(0, &slot.response);
                @atomicStore(u32, &slot.header.sidecar_seq, dispatch.server_seqs[index], .release);
                env.server.poll();
                // Settled, and replaced: its kill is asked at once.
                _ = kills_take(env);
                entry_released(entry, stopped);
                env.stats.runs_stopped += 1;
            },
            .free, .completed => unreachable,
        }
        return;
    }
}

fn worker_answer_run(env: *Env, index: u8) void {
    const dispatch = &env.server.worker_dispatch;
    const entry = &dispatch.entries[index];
    const slot = &dispatch.region.?.slots[index];
    const id = entry.dispatch_id();
    const worker: App.Operation = @enumFromInt(env.server.pending_index.find(id).?.operation);
    assert(worker.is_worker());
    const named = App.worker_operations[@intFromEnum(worker)];

    var payload: [protocol.worker_result_payload_max]u8 = undefined;
    const choice = env.prng.int_inclusive(u8, 4);
    var result: protocol.WorkerResult = .none;
    if (choice == 0) result = .{ .threw = "worker failed" };
    if (choice > 0 and choice <= 2 and named.len > 0) {
        result = .{ .named = .{
            .operation = @intFromEnum(named[env.prng.index(named)]),
            .id = env.prng.int(u128) | 1,
            .data = "{\"ok\":true}",
        } };
    }
    const payload_len = protocol.build_worker_result(&payload, result);
    slot.response[0] = @intFromEnum(protocol.CallTag.result);
    std.mem.writeInt(u64, slot.response[1..9], entry.request_id, .big);
    stdx.copy_disjoint(.exact, u8, slot.response[9..][0..payload_len], payload[0..payload_len]);
    const response_len: u32 = @intCast(9 + payload_len);
    slot.header.response_len = response_len;
    slot.header.response_crc = shm_layout.crc_frame(response_len, &slot.response);
    @atomicStore(u32, &slot.header.sidecar_seq, dispatch.server_seqs[index], .release);

    const before = snapshot(env);
    env.server.poll();
    _ = kills_take(env);
    const after = snapshot_after(env, before);
    const appended = entry_appended(env, before, after);
    entry_released(entry, id);
    assert(after.rows == before.rows);
    // Nothing but entries 3: a RESULT of a run commits nothing.
    assert(appended == null);
    assert(after.pending == before.pending);
    // Ended: resolved, or waiting behind an older dispatch that waits
    // for a slot (`Workers.submitted_start`, oldest first).
    if (env.server.pending_index.find(id)) |pending| {
        assert(pending.state == .ended);
        switch (result) {
            .none => assert(pending.end == .none),
            .named => assert(pending.end == .named),
            .threw => assert(pending.end == .failed and pending.end.failed == .threw),
        }
    } else {
        // Resolved by its own entry 3, which names it: only a run that
        // named nothing is resolved in a poll.
        assert(result == .none);
        assert(after.named_none > 0);
    }
    switch (result) {
        .none => env.stats.runs_none += 1,
        .named => env.stats.runs_named += 1,
        .threw => env.stats.runs_threw += 1,
    }
}

/// The entry of a run that answered, after the poll that took the
/// answer: released, and free, or taken in the same poll by another
/// dispatch that waited for a process (`Workers.dispatch_pending_workers`
/// runs after the answers are taken), never by the run that answered.
fn entry_released(
    entry: anytype,
    answered: @import("framework/pending_dispatch.zig").DispatchId,
) void {
    switch (entry.state) {
        .free => {},
        .in_flight => assert(!entry.dispatch_id().eql(answered)),
        .stopping, .completed => unreachable,
    }
}

// =====================================================================
// One CALL: an answer made, written, taken, and checked.
// =====================================================================

/// What a CALL's answer must do, and what it is checked against.
const Answered = struct {
    verdict: Verdict,
    /// A handle answer (record valid when `verdict != .either`), or a
    /// route result.
    handle: ?HandleRecord = null,
    route: ?RouteRecord = null,
    /// The answer's operation, for the log entry it makes.
    operation: u16,
    /// For an operation a run submitted: the dispatch it resolves, and
    /// whether it is the worker's failure operation (and not the one
    /// the run named).
    completes: ?@import("framework/pending_dispatch.zig").DispatchId = null,
    failure: bool = false,
    /// A cron's run: no request, no page sent.
    cron: bool = false,
};

fn call_answer(env: *Env, call: Call) void {
    if (call.kind == .submitted_prefetch) return submitted_prefetch_answer(env, call);
    if (env.server.pipeline_slots[call.slot].kind == .stream) {
        return stream_rerender_answer(env, call);
    }
    if (call.kind == .handle_render) {
        const operation: App.Operation = @enumFromInt(std.mem.readInt(u16, call.args[0..2], .big));
        if (App.is_cron(operation)) return cron_answer(env, call);
        if (env.server.pipeline_slots[call.slot].kind == .submitted) {
            return submitted_answer(env, call);
        }
    }
    // Every CALL but a submitted operation's or a cron's is for the
    // request in flight, and
    // carries the one time and identity it was given, on one trip or
    // two: its cookie's, or a new visitor with no user.
    assert(env.request.active);
    // A call of another build is told so before any CALL.
    assert(env.request.expect != .out_of_date);
    if (env.request.context == null) {
        // The order of dispatch a call stated, none for any other.
        assert(std.meta.eql(call.context.dispatch, env.request.dispatch));
        if (env.request.cookie) |cookie| {
            assert(call.context.visitor == cookie.visitor);
            // Its session as the model said when it started, or, with
            // a revoke of its user since, either side of it.
            if (call.context.user != env.request.user_expected) {
                assert(env.request.user_ambiguous);
                assert(env.request.user_expected == cookie.user);
                assert(call.context.user == 0);
            }
        } else {
            assert(call.context.visitor != 0);
            assert(call.context.user == 0);
        }
        env.request.context = call.context;
        // A stream's request took its place before its first CALL.
        env.request.stream_held = env.request.stream;
    }
    assert(std.meta.eql(call.context, env.request.context.?));
    if (call.kind == .handle_render and env.request.stream_ambiguous) {
        // The route result was taken: it named an operation that is not
        // live, and the place was let go.
        const operation: App.Operation =
            @enumFromInt(std.mem.readInt(u16, call.args[0..2], .big));
        assert(!App.is_live(operation));
        env.request.stream_held = false;
        env.request.stream_ambiguous = false;
    }
    if (!env.request.stream_ambiguous) stream_place_check(env);
    switch (call.kind) {
        .handle_render => handle_render_answer(env, call),
        .route_prefetch => route_prefetch_answer(env, call),
        .submitted_prefetch => unreachable,
    }
}

const Connection = @typeInfo(@FieldType(Server, "connections")).pointer.child;

/// The server's connection of the HTTP client, while it has one.
fn request_connection(env: *Env) ?*Connection {
    const fd = env.io.clients[http_client].fd;
    for (env.server.connections) |*connection| {
        if (connection.state != .free and connection.fd == fd) return connection;
    }
    return null;
}

/// Pair: the request holds a stream's place exactly when the model says
/// so (`stream_open`, `parse_route_prefetch_result_into_slot`).
fn stream_place_check(env: *Env) void {
    const conn = request_connection(env).?;
    const held = switch (env.server.live.place_of(env.server.connections, conn)) {
        .held => true,
        .none => false,
        // Ended by the server (a session change, its lifetime): no
        // request here changes its visitor's session or lives so long.
        .ended => unreachable,
    };
    assert(held == env.request.stream_held);
    if (held) assert(env.request.stream);
}

/// A stream's re-render (a write to a table its page read, before the
/// client closed it): answered with the failure flag, which applies
/// nothing and sends nothing; the stream is tried again after its
/// backoff, or is over when its client goes.
fn stream_rerender_answer(env: *Env, call: Call) void {
    const slot = &env.server.pipeline_slots[call.slot];
    assert(slot.kind == .stream);
    assert(slot.sidecar.request_id == call.request_id);
    assert(slot.stream != null);
    // Asked by no browser: no order of dispatch.
    assert(std.meta.eql(call.context.dispatch, @import("framework/http.zig").Dispatch.none));
    env.stats.results += 1;
    env.stats.stream_rerenders += 1;
    const before = snapshot(env);
    result_write(env, call, @intFromEnum(protocol.ResultFlag.failure), "");
    env.server.poll();
    const killed = kills_take(env);
    assert(!killed);
    const after = snapshot_after(env, before);
    nothing_changed(before, after, entry_appended(env, before, after));
}

/// The handle_render CALL's operation, route section and body:
///   [operation u16][id 16][route_len u16][route][params_len u16]
///   [params][body_len u16][body][row_set_count u8][rows]
const HandleRenderSeen = struct {
    operation: u16,
    routed: bool,
    body: []const u8,
    row_set_count: u8,

    fn parse(args: []const u8) HandleRenderSeen {
        const operation = std.mem.readInt(u16, args[0..2], .big);
        const route_len = std.mem.readInt(u16, args[18..20], .big);
        const params_at = 20 + @as(usize, route_len);
        const params_len = std.mem.readInt(u16, args[params_at..][0..2], .big);
        const body_at = params_at + 2 + params_len;
        const body_len = std.mem.readInt(u16, args[body_at..][0..2], .big);
        const body = args[body_at + 2 ..][0..body_len];
        return .{
            .operation = operation,
            .routed = route_len > 0,
            .body = body,
            .row_set_count = args[body_at + 2 + body_len],
        };
    }
};

fn handle_render_answer(env: *Env, call: Call) void {
    const seen = HandleRenderSeen.parse(call.args);
    if (env.request.route_follows) route_follows_check(env, seen);
    env.request.route_follows = false;
    const operation: App.Operation = @enumFromInt(seen.operation);
    // A route result that names a worker's operation is refused, from
    // any bytes: no request's CALL names one.
    assert(!operation.is_worker());
    // The form of the answer is the operation's, as this CALL names it
    // (a route result or a reroute may have named another), and a
    // stream's first event while the request holds its place, which
    // only a route to a live operation keeps (`route_checked`).
    env.request.live = App.is_live(operation);
    if (env.request.stream_held) assert(env.request.live);
    env.request.answer_form =
        answer_form_of(env.request.form, operation, env.request.stream_held);

    const flag = env.prng.enum_weighted(FlagMode, env.weights.flag);
    var answered: Answered = .{ .verdict = .refuse, .operation = seen.operation };
    var data: []const u8 = &.{};
    switch (flag) {
        .success => {
            const context = request_context(env, operation);
            const record = handle_make(env, context);
            answered.verdict = record.verdict;
            answered.handle = record;
            data = env.answer[0..record.len];
        },
        .failure => {
            answered.verdict = .refuse_kept;
            data = noise_make(env);
        },
        .unreadable => data = noise_make(env),
        .route_declined => {
            answered.verdict = if (seen.routed) .unmapped else .refuse;
            data = noise_make(env);
        },
        .rerouted => if (seen.routed) {
            const record = route_make(env);
            answered.verdict = record.verdict;
            answered.route = record;
            data = env.answer[0..record.len];
        } else {
            data = noise_make(env);
        },
    }
    result_check(env, call, flag, data, answered);
}

fn route_prefetch_answer(env: *Env, call: Call) void {
    const flag = env.prng.enum_weighted(FlagMode, env.weights.flag);
    var answered: Answered = .{ .verdict = .refuse, .operation = 0 };
    var data: []const u8 = &.{};
    switch (flag) {
        .success => {
            const record = route_make(env);
            answered.verdict = record.verdict;
            answered.route = record;
            data = env.answer[0..record.len];
        },
        .failure => {
            answered.verdict = .refuse_kept;
            data = noise_make(env);
        },
        .rerouted, .unreadable => data = noise_make(env),
        .route_declined => {
            answered.verdict = .unmapped;
            data = noise_make(env);
        },
    }
    result_check(env, call, flag, data, answered);
}

/// The first CALL of an operation a run submitted: its prefetch's
/// declarations, which here are none. Answered at once and taken, as
/// it is no request's: or, now and then, with the failure flag (its
/// prefetch threw), and then it did not commit.
fn submitted_prefetch_answer(env: *Env, call: Call) void {
    const slot = &env.server.pipeline_slots[call.slot];
    assert(slot.kind == .submitted);
    assert(slot.sidecar.request_id == call.request_id);
    assert(slot.connection == null);
    // No browser: no visitor, no user.
    assert(call.context.visitor == 0);
    assert(call.context.user == 0);
    const operation = std.mem.readInt(u16, call.args[0..2], .big);
    assert(App.is_submitted(@enumFromInt(operation)));
    const completes: @import("framework/pending_dispatch.zig").DispatchId = .{
        .op = slot.sidecar.worker_completes_op,
        .index = slot.sidecar.worker_completes_index,
    };
    const failure = slot.sidecar.worker_failure;
    const threw = env.prng.chance(PRNG.ratio(1, 8));

    const before = snapshot(env);
    const flag: protocol.ResultFlag = if (threw) .failure else .success;
    result_write(env, call, @intFromEnum(flag), "\x00\x00");
    env.server.poll();
    const killed = kills_take(env);
    assert(!killed);
    const after = snapshot_after(env, before);
    const entry = entry_appended(env, before, after);
    assert(after.rows == before.rows);
    if (threw) {
        submitted_not_committed(completes, failure, before, after, entry);
    } else {
        assert(entry == null);
        assert(after.pending == before.pending);
    }
}

/// An operation a run submitted did not commit. The one the run named:
/// its failure operation is submitted in its place, later, and nothing
/// is in the log yet. The failure operation: the dispatch is resolved
/// dead (entry 2).
fn submitted_not_committed(
    completes: @import("framework/pending_dispatch.zig").DispatchId,
    failure: bool,
    before: Snapshot,
    after: Snapshot,
    entry: ?[]const u8,
) void {
    assert(after.rows == before.rows);
    if (failure) {
        const header = entry_header(entry.?);
        assert(header.entry_flags == .dead_dispatch);
        assert(header.completes_op == completes.op);
        assert(header.completes_index == completes.index);
        assert(after.pending + 1 == before.pending);
    } else {
        assert(entry == null);
        assert(after.pending == before.pending);
    }
}

/// The handle_render of an operation a run submitted: its handle's
/// answer, made as a request's is, with no page (it has no browser).
fn submitted_answer(env: *Env, call: Call) void {
    const seen = HandleRenderSeen.parse(call.args);
    const operation: App.Operation = @enumFromInt(seen.operation);
    assert(App.is_submitted(operation));
    assert(operation.is_mutation());
    assert(!seen.routed);
    const slot = &env.server.pipeline_slots[call.slot];
    assert(slot.kind == .submitted);
    assert(slot.sidecar.request_id == call.request_id);
    assert(slot.connection == null);
    assert(call.context.visitor == 0);
    assert(call.context.user == 0);
    env.stats.submitted += 1;

    // Never unreadable: waiting it out would take the request in
    // flight down with it, past what its own answer decides.
    var flag = env.prng.enum_weighted(FlagMode, env.weights.flag);
    if (flag == .unreadable) flag = .success;
    var answered: Answered = .{
        .verdict = .refuse,
        .operation = seen.operation,
        .completes = .{
            .op = slot.sidecar.worker_completes_op,
            .index = slot.sidecar.worker_completes_index,
        },
        .failure = slot.sidecar.worker_failure,
    };
    var data: []const u8 = &.{};
    // The failure flag is not a violation; the others are, to a CALL
    // that carried no route.
    if (flag == .failure) answered.verdict = .refuse_kept;
    if (flag == .success) {
        const record = handle_make(env, .{
            .mutation = true,
            .form = null,
            .pool_free = env.server.response_pool.free_count(),
            .dispatch_room = dispatch_room(env, 1),
        });
        answered.verdict = record.verdict;
        answered.handle = record;
        data = env.answer[0..record.len];
    } else {
        data = noise_make(env);
    }
    result_check(env, call, flag, data, answered);
}

/// A cron's run: a handle_render CALL with no route and no body, and no
/// page. Answered as a submitted operation is, any flag but one the
/// server cannot read (waiting it out would take the request in flight
/// down with it).
fn cron_answer(env: *Env, call: Call) void {
    const seen = HandleRenderSeen.parse(call.args);
    const operation: App.Operation = @enumFromInt(seen.operation);
    assert(!seen.routed);
    assert(seen.body.len == 0);
    const slot = &env.server.pipeline_slots[call.slot];
    assert(slot.sidecar.request_id == call.request_id);
    // Only as a cron's run: a route result naming a cron is refused, so
    // no request's second trip names one.
    assert(slot.kind == .cron);
    assert(slot.connection == null);
    assert(slot.cron_index != null);
    // Nor has a cron's run.
    assert(call.context.visitor == 0);
    assert(call.context.user == 0);
    env.stats.crons += 1;

    var flag = env.prng.enum_weighted(FlagMode, env.weights.flag);
    if (flag == .unreadable) flag = .success;
    var answered: Answered = .{ .verdict = .refuse, .operation = seen.operation, .cron = true };
    var data: []const u8 = &.{};
    if (flag == .failure) answered.verdict = .refuse_kept;
    if (flag == .success) {
        const record = handle_make(env, .{
            .mutation = operation.is_mutation(),
            .form = null,
            .pool_free = env.server.response_pool.free_count(),
            .dispatch_room = dispatch_room(env, 0),
        });
        answered.verdict = record.verdict;
        answered.handle = record;
        data = env.answer[0..record.len];
    } else {
        data = noise_make(env);
    }
    result_check(env, call, flag, data, answered);
}

/// A cron's answer taken applied exactly, or nothing of it: it has no
/// response to check later.
fn cron_checked(
    env: *Env,
    answered: Answered,
    data: []const u8,
    before: Snapshot,
    after: Snapshot,
    entry: ?[]const u8,
) void {
    switch (answered.verdict) {
        .accept => {
            const record = answered.handle.?;
            entry_check(env, answered, record, entry, false);
            rows_check(env, record, before, after);
            assert(after.pending == before.pending + record.dispatch_count);
            env.stats.crons_accepted += 1;
        },
        .refuse, .refuse_kept, .refuse_any, .nothing_applied => {
            nothing_changed(before, after, entry);
        },
        .fail => {
            assert(entry == null);
            assert(after.rows == before.rows);
            assert(after.pending == before.pending);
        },
        .either => if (entry) |bytes| {
            assert(entry_header(bytes).entry_flags == .normal);
            entry_account(answered, data, bytes);
            env.stats.crons_accepted += 1;
        } else {
            assert(after.rows == before.rows);
            assert(after.pending == before.pending);
        },
        // A cron's CALL carries no route to decline.
        .unmapped => unreachable,
    }
}

fn request_context(env: *Env, operation: App.Operation) HandleContext {
    assert(env.request.answer_form ==
        answer_form_of(env.request.form, operation, env.request.stream_held));
    return .{
        .mutation = operation.is_mutation(),
        .form = env.request.answer_form,
        .live = env.request.live,
        .pool_free = env.server.response_pool.free_count(),
        .dispatch_room = dispatch_room(env, 0),
    };
}

/// The dispatches the pending index takes, once `completes` of those
/// waiting have ended.
fn dispatch_room(env: *Env, completes: u8) u8 {
    const index = &env.server.pending_index;
    assert(index.len >= completes);
    return @intCast(index.entries.len - (index.len - completes));
}

/// Bytes for a RESULT the server reads no data of: a failure's reason,
/// a declined route, a flag it does not take.
fn noise_make(env: *Env) []const u8 {
    const len = switch (env.prng.int_inclusive(u8, 3)) {
        0 => 0,
        1, 2 => env.prng.int_inclusive(u32, 64),
        3 => env.prng.int_inclusive(u32, answer_max),
        else => unreachable,
    };
    env.prng.fill(env.answer[0..len]);
    return env.answer[0..len];
}

/// What the server changed: read before a RESULT is written, and after
/// it is taken.
const Snapshot = struct {
    changes: i64,
    rows: i64,
    wal_size: u64,
    /// The pending dispatches. After a poll (`snapshot_after`), those
    /// it resolved by entry 3 are counted as pending still: any poll
    /// may resolve the runs that named none and waited
    /// (`Workers.submitted_start`), whatever RESULT it took.
    pending: u16,
    /// After a poll: the length of the one entry it appended that is
    /// not an entry 3, or 0; its bytes are in `env.entry`.
    entry_len: u32 = 0,
    /// After a poll: the entries 3 it appended.
    named_none: u8 = 0,
};

const Count = struct { n: i64 };

fn snapshot(env: *Env) Snapshot {
    const changes = env.storage.query(Count, "SELECT total_changes() AS n;", .{}).?.n;
    const rows = env.storage.query(Count, "SELECT count(*) AS n FROM login_codes;", .{}).?.n;
    const stat = std.posix.fstat(env.wal_read_fd) catch unreachable;
    return .{
        .changes = changes,
        .rows = rows,
        .wal_size = @intCast(stat.size),
        .pending = env.server.pending_index.len,
    };
}

/// The state after a poll, from `before` on: the entries 3 it appended
/// set aside (each resolved a dispatch whose run named none), and the
/// one other entry it may have appended (what one RESULT appends) read
/// into `env.entry`.
fn snapshot_after(env: *Env, before: Snapshot) Snapshot {
    var after = snapshot(env);
    assert(after.wal_size >= before.wal_size);
    var offset = before.wal_size;
    const header_size = @sizeOf(wal_mod.EntryHeader);
    var header_bytes: [header_size]u8 = undefined;
    // Bounded: an entry 3 for each pending dispatch at most, and one
    // other.
    for (0..env.server.pending_index.entries.len + 2) |_| {
        if (offset == after.wal_size) break;
        assert(offset + header_size <= after.wal_size);
        const read = std.posix.pread(env.wal_read_fd, &header_bytes, offset) catch unreachable;
        assert(read == header_size);
        const header = entry_header(&header_bytes);
        assert(header.entry_len >= header_size);
        assert(offset + header.entry_len <= after.wal_size);
        if (header.entry_flags == .run_named_none) {
            assert(header.write_count == 0);
            assert(header.dispatch_count == 0);
            // Resolved: no longer pending.
            assert(env.server.pending_index.find(header.completes()) == null);
            after.named_none += 1;
        } else {
            assert(after.entry_len == 0);
            assert(header.entry_len <= env.entry.len);
            const len = header.entry_len;
            const read_entry = std.posix.pread(env.wal_read_fd, env.entry[0..len], offset) catch
                unreachable;
            assert(read_entry == len);
            after.entry_len = len;
        }
        offset += header.entry_len;
    } else unreachable;
    after.pending += after.named_none;
    return after;
}

/// The entry the poll appended, other than entries 3: none, or one,
/// whole (`snapshot_after`).
fn entry_appended(env: *Env, before: Snapshot, after: Snapshot) ?[]const u8 {
    assert(after.wal_size >= before.wal_size);
    if (after.entry_len == 0) return null;
    return env.entry[0..after.entry_len];
}

fn entry_header(entry: []const u8) wal_mod.EntryHeader {
    return std.mem.bytesToValue(wal_mod.EntryHeader, entry[0..@sizeOf(wal_mod.EntryHeader)]);
}

fn result_check(env: *Env, call: Call, flag: FlagMode, data: []const u8, answered: Answered) void {
    env.stats.results += 1;
    if (flag == .unreadable) {
        result_write_unreadable(env, call);
        env.stats.timeouts += 1;
        request_expect(env, .nothing_applied);
        return;
    }
    const before = snapshot(env);
    const flag_value: protocol.ResultFlag = switch (flag) {
        .success => .success,
        .failure => .failure,
        .route_declined => .route_declined,
        .rerouted => .rerouted,
        .unreadable => unreachable,
    };
    // The server's clock, which only its tick moves: a poll reads it
    // and does not change it.
    const server_now_ms = env.server.state_machine.now_ms;
    result_write(env, call, @intFromEnum(flag_value), data);
    env.server.poll();
    assert(env.server.state_machine.now_ms == server_now_ms);
    const killed = kills_take(env);

    // Taken: the slot's CALL is over, or the slot has the next one.
    const slot = &env.server.shm_bus.region.?.slots[call.slot];
    assert(!env.server.shm_bus.call_outstanding[call.slot] or
        @atomicLoad(u32, &slot.header.server_seq, .acquire) != call.server_seq);

    const after = snapshot_after(env, before);
    const entry = entry_appended(env, before, after);
    // An entry is stamped in seconds, the log's unit. The operation's
    // entry with the operation's time, which its CALL carried; a dead
    // dispatch's, which the server writes on its own account
    // (`Workers.submitted_not_committed`), with the server's time, which may have
    // moved past the operation's into the next second.
    if (entry) |bytes| {
        const header = entry_header(bytes);
        const stamped_ms = if (header.entry_flags == .dead_dispatch)
            server_now_ms
        else
            call.context.now_ms;
        assert(header.timestamp == @divFloor(stamped_ms, std.time.ms_per_s));
    }
    revoke_observe(env, call, entry);
    if (answered.route != null) {
        route_checked(env, answered, before, after, entry);
    } else if (answered.completes != null) {
        submitted_checked(env, answered, data, before, after, entry);
    } else if (answered.cron) {
        cron_checked(env, answered, data, before, after, entry);
    } else {
        handle_checked(env, answered, data, before, after, entry);
    }
    close_check(env, answered.verdict, killed);
}

/// A violation closes the sidecar's connection, and nothing else here
/// does. A request still undecided then (not the one that violated,
/// which was answered) ends with nothing applied, or, not yet given to
/// the process that went, is served by the next.
fn close_check(env: *Env, verdict: Verdict, killed: bool) void {
    const closed = !env.server.sidecar_any_ready();
    // A violation also asks for its process to be killed, and nothing
    // else here does.
    assert(killed == closed);
    switch (verdict) {
        .refuse => assert(closed),
        .refuse_any, .either => {},
        .accept, .refuse_kept, .nothing_applied, .fail, .unmapped => assert(!closed),
    }
    if (!closed) return;
    env.stats.violations += 1;
    if (!env.request.active) return;
    switch (env.request.expect) {
        .pending => request_expect(env, .pending_or_nothing_applied),
        // Its route result was taken: its slot waits on the process
        // that is going, and is cancelled with it.
        .either_route => if (request_in_pipeline(env)) request_expect(env, .nothing_applied),
        else => {},
    }
}

/// The request's connection is in the pipeline: not yet answered.
fn request_in_pipeline(env: *Env) bool {
    for (env.server.connections) |*connection| {
        if (connection.fd == env.io.clients[http_client].fd) return connection.state == .ready;
    }
    return false;
}

fn request_expect(env: *Env, expect: Expect) void {
    assert(env.request.active);
    env.request.expect = expect;
}

/// A route result was answered: a route changes nothing, and decides
/// what comes next.
fn route_checked(
    env: *Env,
    answered: Answered,
    before: Snapshot,
    after: Snapshot,
    entry: ?[]const u8,
) void {
    assert(entry == null);
    assert(after.changes == before.changes);
    assert(after.pending == before.pending);
    const record = answered.route.?;
    switch (answered.verdict) {
        .accept => {
            env.stats.routes_accepted += 1;
            // Routed to an operation that is not live: a stream's
            // request lets its place go, and is answered once.
            if (!App.is_live(@enumFromInt(record.operation))) env.request.stream_held = false;
            request_expect(env, .pending);
            env.request.route_follows = true;
            // The route result, to hold the handle_render CALL to.
            stdx.copy_disjoint(.exact, u8, env.saved[0..record.len], env.answer[0..record.len]);
            env.request.saved_len = record.len;
        },
        .refuse, .refuse_kept => request_expect(env, .refused),
        .either => {
            if (env.request.stream_held) {
                const live = route_operation(record.operation) and
                    App.is_live(@enumFromInt(record.operation));
                if (!live) env.request.stream_ambiguous = true;
            }
            request_expect(env, .either_route);
            env.request.route_follows = true;
            stdx.copy_disjoint(.exact, u8, env.saved[0..record.len], env.answer[0..record.len]);
            env.request.saved_len = record.len;
        },
        .refuse_any, .nothing_applied, .fail, .unmapped => unreachable,
    }
}

/// The handle_render CALL that follows a taken route result carries what
/// the route result said: its operation, its body whole, and a row set
/// for each query it declared.
fn route_follows_check(env: *Env, seen: HandleRenderSeen) void {
    const route = env.saved[0..env.request.saved_len];
    assert(!seen.routed);
    assert(route.len >= route_body_at);
    assert(seen.operation == std.mem.readInt(u16, route[0..2], .big));
    const body_len = std.mem.readInt(u16, route[18..20], .big);
    assert(route.len > route_body_at + @as(usize, body_len));
    assert(std.mem.eql(u8, seen.body, route[route_body_at..][0..body_len]));
    assert(seen.row_set_count == route[route_body_at + body_len]);
    if (env.request.expect == .either_route) env.stats.either_accepted += 1;
}

/// A request's handle answer, taken or not, as its verdict says.
fn handle_checked(
    env: *Env,
    answered: Answered,
    data: []const u8,
    before: Snapshot,
    after: Snapshot,
    entry: ?[]const u8,
) void {
    switch (answered.verdict) {
        .accept => {
            const record = answered.handle.?;
            entry_check(env, answered, record, entry, false);
            rows_check(env, record, before, after);
            assert(after.pending == before.pending + record.dispatch_count);
            // The list, kept to hold the response to: in the engine's
            // forms each item apart, in the others the page its html
            // items join into.
            const list = env.answer[record.items_at..record.len];
            const form = env.request.answer_form;
            if (answer_form_engine(form)) {
                var items: [protocol.items_max]ModelItem = undefined;
                assert(items_parse(list, &items) != null);
            } else {
                assert(items_page(list, env.page_buf).? == record.page_len);
            }
            stdx.copy_disjoint(.exact, u8, env.saved[0..list.len], list);
            env.request.saved_len = @intCast(list.len);
            env.request.session = record.session;
            env.request.stamp_floor_ms = env.cutoff_newest_ms;
            if (record.page_len > page_budget(form, .connection, env.request.live)) {
                env.stats.pages_large += 1;
            }
            request_expect(env, .page);
        },
        .refuse, .refuse_kept, .refuse_any, .nothing_applied, .unmapped => {
            nothing_changed(before, after, entry);
            request_expect(env, switch (answered.verdict) {
                .refuse, .refuse_kept, .refuse_any => .refused,
                .nothing_applied => .nothing_applied,
                .unmapped => .unmapped,
                else => unreachable,
            });
        },
        .fail => {
            assert(entry == null);
            assert(after.rows == before.rows);
            assert(after.pending == before.pending);
            request_expect(env, .failed);
        },
        .either => {
            stdx.copy_disjoint(.exact, u8, env.saved[0..data.len], data);
            env.request.saved_len = @intCast(data.len);
            env.request.stamp_floor_ms = env.cutoff_newest_ms;
            env.request.either_entry_len = 0;
            if (entry) |bytes| {
                // Kept past the next RESULT: the entry buffer is reused.
                assert(data.len + bytes.len <= env.saved.len or bytes.len == 0);
                // Its revoke's record is not of the answer's bytes.
                const sections = entry_header(bytes).body_sections(bytes).?;
                env.request.either_entry_len =
                    @intCast(@sizeOf(wal_mod.EntryHeader) + sections.len);
                entry_account(answered, data, bytes);
            }
            env.request.either_rows_delta = after.rows - before.rows;
            env.request.either_changes_delta = after.changes - before.changes;
            assert(after.pending >= before.pending);
            request_expect(env, .either_handle);
        },
    }
}

fn nothing_changed(before: Snapshot, after: Snapshot, entry: ?[]const u8) void {
    assert(entry == null);
    assert(after.changes == before.changes);
    assert(after.rows == before.rows);
    assert(after.pending == before.pending);
}

/// Every row the answer wrote is there, every byte, and no other.
fn rows_check(env: *Env, record: HandleRecord, before: Snapshot, after: Snapshot) void {
    assert(after.rows == before.rows + record.write_count);
    for (record.rows[0..record.write_count]) |row| {
        const email = env.answer[row.email_at..][0..row.email_len];
        const code = env.answer[row.code_at..][0..row.code_len];
        const held = env.storage.query(
            Count,
            "SELECT count(*) AS n FROM login_codes WHERE email = ?1 AND code = ?2;",
            .{ email, code },
        ).?.n;
        assert(held == 1);
    }
}

/// The log entry a taken handle answer made: one if it wrote, dispatched
/// or resolved a dispatch, none otherwise; and its body is the answer's
/// writes and dispatches, byte for byte.
fn entry_check(
    env: *Env,
    answered: Answered,
    record: HandleRecord,
    entry: ?[]const u8,
    completion: bool,
) void {
    const revokes = record.session.revokes() != null;
    const logged = completion or record.write_count > 0 or record.dispatch_count > 0 or revokes;
    if (!logged) {
        assert(entry == null);
        return;
    }
    const bytes = entry.?;
    const header = entry_header(bytes);
    assert(header.operation == answered.operation);
    assert(header.write_count == record.write_count);
    assert(header.dispatch_count == record.dispatch_count);
    assert(header.revoke == @intFromBool(revokes));
    if (header.revocation(bytes)) |cutoff| assert(cutoff.user == record.session.revokes().?);
    if (completion) {
        assert(header.entry_flags ==
            if (answered.failure) wal_mod.EntryFlags.completion_failure else .completion);
        assert(header.completes_op == answered.completes.?.op);
        assert(header.completes_index == answered.completes.?.index);
    } else {
        assert(header.entry_flags == .normal);
    }
    entry_body_check(env, record, bytes);
}

/// A taken answer whose sections the construction does not tell: its
/// log entry must be its own bytes. The answer is
///   [status_len][status][session][user?][keep][write_count] writes
///   [dispatch_count] dispatches [item_count] items
/// and the entry's body is the writes and the dispatches; where the
/// writes end is read from the entry, which the log can always read.
fn entry_account(answered: Answered, answer: []const u8, entry: []const u8) void {
    const header = entry_header(entry);
    assert(header.operation == answered.operation);
    const writes_start = answer_header_len(answer);
    assert(answer[answer_write_count_at(answer)] == header.write_count);
    const body = header.body_sections(entry).?;
    const writes_len = App.Wal.skip_writes_section(body, header.write_count).?;
    const writes = answer[writes_start..][0..writes_len];
    assert(std.mem.eql(u8, writes, body[0..writes_len]));
    const count_at = writes_start + writes_len;
    assert(answer[count_at] == header.dispatch_count);
    const dispatches = body[writes_len..];
    assert(std.mem.eql(u8, answer[count_at + 1 ..][0..dispatches.len], dispatches));
}

fn submitted_checked(
    env: *Env,
    answered: Answered,
    data: []const u8,
    before: Snapshot,
    after: Snapshot,
    entry: ?[]const u8,
) void {
    const completes = answered.completes.?;
    var committed = false;
    if (entry) |bytes| committed = entry_header(bytes).entry_flags != .dead_dispatch;
    switch (answered.verdict) {
        .accept => {
            const record = answered.handle.?;
            assert(committed);
            entry_check(env, answered, record, entry, true);
            rows_check(env, record, before, after);
            assert(after.pending + 1 == before.pending + record.dispatch_count);
            env.stats.submitted_accepted += 1;
        },
        // Refused, a write of it failed (rolled back), or not taken:
        // it did not commit.
        .nothing_applied,
        .unmapped,
        .refuse,
        .refuse_kept,
        .refuse_any,
        .fail,
        => submitted_not_committed(completes, answered.failure, before, after, entry),
        .either => if (committed) {
            const header = entry_header(entry.?);
            assert(header.entry_flags ==
                if (answered.failure) wal_mod.EntryFlags.completion_failure else .completion);
            assert(header.completes_op == completes.op);
            assert(header.completes_index == completes.index);
            entry_account(answered, data, entry.?);
            env.stats.submitted_accepted += 1;
        } else {
            submitted_not_committed(completes, answered.failure, before, after, entry);
        },
    }
}

/// The body of the entry a built answer made is its writes section and
/// its dispatches, without the count between them, and its revoke's
/// record (`revoke_observe` checks it).
fn entry_body_check(env: *Env, record: HandleRecord, entry: []const u8) void {
    const header = entry_header(entry);
    const body = header.body_sections(entry).?;
    if (header.revoke == 1) {
        assert(body.len + revocations.record_size + @sizeOf(wal_mod.EntryHeader) == entry.len);
    }
    const writes = env.answer[record.writes_start..record.dispatch_count_at];
    const dispatches = env.answer[record.dispatch_count_at + 1 .. record.items_at];
    assert(body.len == writes.len + dispatches.len);
    assert(std.mem.eql(u8, body[0..writes.len], writes));
    assert(std.mem.eql(u8, body[writes.len..], dispatches));
}

fn response_check(env: *Env, response: SimIO.HttpResponse) void {
    const request = &env.request;
    if (request.stream_response != .none) return stream_response_check(env, response);
    // A stream's request that holds its place, or that was refused or
    // failed before any CALL, is told to ask again, or given its first
    // event; any other response only when no route takes it.
    if (request.stream and !request.stream_ambiguous) {
        if (request.context == null or request.stream_held) assert(request.expect == .unmapped);
    }
    // The session change the response shows: a taken answer's, when its
    // page is sent.
    const session: App.SessionAction = switch (request.expect) {
        .page => request.session,
        .either_handle => if (response.failure() == null)
            answer_session(env.saved[0..request.saved_len])
        else
            .none,
        else => .none,
    };
    cookie_check(env, response, session);
    switch (request.expect) {
        .pending => std.debug.panic(
            "sidecar answer fuzz: a response ({d}) before the RESULT that decides it",
            .{response.status_code},
        ),
        .pending_or_nothing_applied => {
            failure_check(env, response, .nothing_applied);
            env.stats.refused += 1;
        },
        .page => {
            assert(response.status_code == 200);
            assert(response.failure() == null);
            answer_check(env, response, env.saved[0..request.saved_len]);
            env.stats.accepted += 1;
        },
        .refused => {
            failure_check(env, response, .failed);
            env.stats.refused += 1;
        },
        .nothing_applied => {
            failure_check(env, response, .nothing_applied);
            env.stats.refused += 1;
        },
        .failed => {
            failure_check(env, response, .failed);
            env.stats.failed += 1;
        },
        .unmapped => {
            assert(response.status_code == 200);
            if (request.form == .engine) {
                // A call: the engine's notice that this could not be done.
                notice_check(response, .not_done);
            } else {
                assert(std.mem.eql(u8, response.body, unmapped_body));
            }
            env.stats.unmapped += 1;
        },
        .out_of_date => {
            assert(response.status_code == 200);
            assert(request.context == null);
            notice_check(response, .out_of_date);
            env.stats.out_of_date += 1;
        },
        .either_handle => either_handle_check(env, response),
        .either_route => {
            // Taken, the route result is followed by a handle_render
            // CALL, which sets another expectation; refused, or its
            // queries failed: the same request fails the same way.
            failure_check(env, response, .failed);
            env.stats.refused += 1;
        },
    }
}

/// A stream's response: the first event of the answer taken, every
/// byte; or the retry a request is told when its stream was refused (no
/// place, its operation paused) or its first page not given (refused,
/// failed, nothing applied), never the failure page. A stream's answer
/// changes no session: its cookie is a new visitor's or an ended
/// session's at most.
fn stream_response_check(env: *Env, response: SimIO.HttpResponse) void {
    const request = &env.request;
    assert(request.stream);
    assert(response.status_code == 200);
    cookie_check(env, response, .none);
    switch (request.stream_response) {
        .none => unreachable,
        .event => {
            assert(request.stream_held);
            assert(!request.stream_ambiguous);
            assert(answer_form_stream(request.answer_form));
            switch (request.expect) {
                .page => {
                    assert(request.session == .none);
                    answer_check(env, response, env.saved[0..request.saved_len]);
                    env.stats.accepted += 1;
                },
                .either_handle => either_handle_check(env, response),
                else => std.debug.panic("sidecar answer fuzz: a stream's first event " ++
                    "(expect={s})", .{@tagName(request.expect)}),
            }
        },
        .retry => {
            assert(request.context == null or request.stream_held or request.stream_ambiguous);
            retry_check(response.body);
            switch (request.expect) {
                .pending => assert(request.context == null),
                .pending_or_nothing_applied,
                .refused,
                .nothing_applied,
                .failed,
                .either_route,
                => {},
                .either_handle => {
                    assert(request.either_entry_len == 0);
                    assert(request.either_rows_delta == 0);
                },
                .page, .unmapped, .out_of_date => std.debug.panic("sidecar answer fuzz: a " ++
                    "stream's retry (expect={s})", .{@tagName(request.expect)}),
            }
            env.stats.stream_retries += 1;
            env.stats.refused += 1;
        },
    }
}

/// A stream's retry: one SSE `retry` field, a whole number of
/// milliseconds over zero, and the blank line.
fn retry_check(body: []const u8) void {
    const prefix = "retry: ";
    assert(std.mem.startsWith(u8, body, prefix));
    assert(std.mem.endsWith(u8, body, "\n\n"));
    const digits = body[prefix.len .. body.len - 2];
    const retry_ms = std.fmt.parseInt(u32, digits, 10) catch
        @panic("sidecar answer fuzz: a stream's retry is not a number");
    assert(retry_ms > 0);
}

/// The response's cookie: none for a request answered as unmapped;
/// otherwise sent exactly when the session changes or the visitor is
/// new, signed with the key, naming the visitor every CALL named (the
/// request's cookie's, or a new one) and the user after the change.
fn cookie_check(env: *Env, response: SimIO.HttpResponse, session: App.SessionAction) void {
    const request = &env.request;
    // The plain answer to a request no route takes; a call's notice
    // carries a cookie as a failure's does.
    if (request.expect == .unmapped and request.form != .engine) {
        assert(response.set_cookie == null);
        return;
    }
    const new_visitor = request.cookie == null;
    // The session the cookie named was over: from the CALLs when there
    // were any, else from the model (either way across a revoke).
    const user_resolved: ?u128 = if (request.context) |context|
        context.user
    else if (request.user_ambiguous) null else request.user_expected;
    const cookie_user: u128 = if (request.cookie) |cookie| cookie.user else 0;
    const ended: ?bool = if (user_resolved) |user| cookie_user != 0 and user == 0 else null;
    const value = response.set_cookie orelse {
        assert(!session.changes_browser());
        assert(!new_visitor);
        assert(ended != true);
        return;
    };
    assert(session.changes_browser() or new_visitor or ended != false);
    const identity = auth.verify_cookie(value, test_key).?;
    if (request.cookie) |cookie| assert(identity.visitor == cookie.visitor);
    if (request.context) |context| assert(identity.visitor == context.visitor);
    assert(identity.issued_ms > 0);
    if (session.changes_browser()) {
        assert(identity.user == session.user_after());
        if (identity.user != 0) {
            // A sign-in is stamped after every cutoff committed before
            // it, and not before its operation's time.
            assert(identity.issued_ms > request.stamp_floor_ms);
            if (request.context) |context| assert(identity.issued_ms >= context.now_ms);
        }
        env.stats.sessions += 1;
    } else {
        // A new visitor's or an ended session's: nobody signed in.
        assert(identity.user == 0);
        if (ended == true) env.stats.sessions_ended += 1;
    }
    if (new_visitor) env.stats.new_visitors += 1;
}

/// The length of a handle answer's header as the server reads it: the
/// status, the session part (a byte, and a user after a sign-in), the
/// keep byte, the write count and the rows each write expects.
fn answer_header_len(answer: []const u8) usize {
    const count_at = answer_write_count_at(answer);
    return count_at + 1 + @as(usize, answer[count_at]) * protocol.rows_expectation_size;
}

/// Where a handle answer's write count is.
fn answer_write_count_at(answer: []const u8) usize {
    const session_at = 2 + @as(usize, std.mem.readInt(u16, answer[0..2], .big));
    const byte: protocol.SessionByte = @enumFromInt(answer[session_at]);
    const user_len: usize = if (byte.names_user()) protocol.session_user_size else 0;
    return session_at + 1 + user_len + 1;
}

/// The session change of a handle answer the server took.
fn answer_session(answer: []const u8) App.SessionAction {
    const session_at = 2 + @as(usize, std.mem.readInt(u16, answer[0..2], .big));
    const byte: protocol.SessionByte = @enumFromInt(answer[session_at]);
    if (!byte.names_user()) return if (byte == .sign_out) .sign_out else .none;
    const user = std.mem.readInt(
        u128,
        answer[session_at + 1 ..][0..protocol.session_user_size],
        .little,
    );
    return switch (byte) {
        .none, .sign_out => unreachable,
        .sign_in => .{ .sign_in = user },
        .revoke => .{ .revoke = user },
        .revoke_sign_in => .{ .revoke_sign_in = user },
    };
}

/// The framework's failure page for `outcome`, answered 200, of the kind
/// the request is: a whole document, one event for Datastar, or the
/// engine's notice for a call (`failure_page.write_engine`), whatever
/// page its operation is.
fn failure_check(
    env: *const Env,
    response: SimIO.HttpResponse,
    outcome: FailureOutcome,
) void {
    assert(response.status_code == 200);
    assert(response.failure() == outcome);
    // A stream's request is told to ask again while it holds its place
    // (`request_failure_respond`), and never before its first CALL.
    if (env.request.stream and !env.request.stream_ambiguous) {
        assert(env.request.context != null);
        assert(!env.request.stream_held);
    }
    const event = "event: datastar-patch-elements\n";
    const datastar = env.request.form == .datastar;
    assert(std.mem.startsWith(u8, response.body, event) == datastar);
    if (env.request.form == .engine) {
        notice_check(response, failure_page.Notice.of(outcome));
    } else {
        assert(failure_page.notice_of(response.body) == null);
    }
}

/// The engine's notice: one `kissly` event, its element the engine's.
fn notice_check(response: SimIO.HttpResponse, notice: failure_page.Notice) void {
    assert(std.mem.startsWith(u8, response.body, "event: kissly\ndata: at "));
    assert(std.mem.endsWith(u8, response.body, "</div>\n\n"));
    assert(failure_page.notice_of(response.body) == notice);
}

/// The response to a taken answer, its list `list`, in the form the
/// request's answer takes: the page its html items join into, as is or
/// in one patch event for Datastar; or the engine's event or document,
/// every item apart, under the build and the list's sum, every byte as
/// this file's model writes it. A document of the engine is sent with
/// its policy header, and no other answer is.
fn answer_check(env: *Env, response: SimIO.HttpResponse, list: []const u8) void {
    const head = response_head(env);
    const policy = std.mem.indexOf(u8, head, engine_policy_header) != null;
    assert(policy == (env.request.answer_form == .engine_document));
    switch (env.request.answer_form) {
        .page, .datastar => {
            assert(std.mem.indexOf(u8, head, "Content-Security-Policy") == null);
            const page_len = items_page(list, env.page_buf).?;
            if (env.request.answer_form == .page) assert(response.body.len == page_len);
            page_check(env, response.body, env.page_buf[0..page_len]);
        },
        .stream_datastar => {
            // The first event of a Datastar stream: the page in one patch
            // event, an empty page too.
            const page_len = items_page(list, env.page_buf).?;
            datastar_event_check(env, response.body, env.page_buf[0..page_len]);
            env.stats.stream_events_datastar += 1;
        },
        .stream_engine => {
            var items_buf: [protocol.items_max]ModelItem = undefined;
            const items = items_parse(list, &items_buf).?;
            var out: ModelOut = .{ .buf = env.expected_buf };
            engine_event_model(&out, checksum(list), items);
            assert(std.mem.eql(u8, response.body, env.expected_buf[0..out.len]));
            env.stats.stream_events_engine += 1;
        },
        .engine_event, .engine_document => {
            var items_buf: [protocol.items_max]ModelItem = undefined;
            const items = items_parse(list, &items_buf).?;
            const sum = checksum(list);
            var out: ModelOut = .{ .buf = env.expected_buf };
            if (env.request.answer_form == .engine_event) {
                assert(std.mem.indexOf(u8, head, "Content-Type: text/event-stream\r\n") != null);
                engine_event_model(&out, sum, items);
                env.stats.engine_events += 1;
            } else {
                assert(std.mem.indexOf(u8, head, "Content-Type: text/html") != null);
                engine_document_model(&out, sum, env.request.live, items);
                env.stats.engine_documents += 1;
            }
            assert(std.mem.eql(u8, response.body, env.expected_buf[0..out.len]));
        },
    }
}

/// The head of the response the client has, to its last header's CR LF.
fn response_head(env: *const Env) []const u8 {
    const client = &env.io.clients[http_client];
    const bytes = client.recv_buf[0..client.recv_len];
    const end = std.mem.indexOf(u8, bytes, "\r\n\r\n").?;
    return bytes[0 .. end + 2];
}

/// The page the client was sent is the page the answer carried, every
/// byte: as is, or in one patch event for Datastar (none for no page).
fn page_check(env: *Env, body: []const u8, page: []const u8) void {
    assert(!answer_form_engine(env.request.answer_form));
    if (env.request.answer_form != .datastar) {
        assert(std.mem.eql(u8, body, page));
        return;
    }
    if (page.len == 0) {
        assert(body.len == 0);
        return;
    }
    datastar_event_check(env, body, page);
}

/// One Datastar patch event holding `page`, every byte: a data line for
/// each of its lines.
fn datastar_event_check(env: *Env, body: []const u8, page: []const u8) void {
    const head = datastar_event_head;
    const tail = datastar_event_tail;
    if (std.mem.indexOfAny(u8, page, "\r\n") == null) {
        assert(body.len == head.len + page.len + tail.len);
        assert(std.mem.eql(u8, body[0..head.len], head));
        assert(std.mem.eql(u8, body[head.len..][0..page.len], page));
        assert(std.mem.eql(u8, body[head.len + page.len ..], tail));
        return;
    }
    // A page of many lines (an `either` answer's random bytes): a data
    // line for each, read back as the browser reads it.
    assert(body.len == sse.patch_event_size(page));
    const read = sse.read_event_value(
        body,
        "datastar-patch-elements",
        "elements",
        env.read_buf[0..body.len],
    ).?;
    const expected = sse.line_breaks_as_lf(page, env.expected_buf[0..page.len]);
    assert(std.mem.eql(u8, read, expected));
}

/// An answer the server could take or not: refused, nothing changed;
/// taken, the answer's last bytes are a list the request's form reads
/// (`answer_check`: html items alone joined into the page, or the
/// engine's items apart); what comes before the list is the
/// header, the writes and dispatches the log entry holds
/// (`entry_account`, checked when it was taken), and the dispatch
/// count; none of it cut.
fn either_handle_check(env: *Env, response: SimIO.HttpResponse) void {
    const request = &env.request;
    const answer = env.saved[0..request.saved_len];
    assert(response.status_code == 200);
    if (response.failure()) |outcome| {
        failure_check(env, response, outcome);
        assert(request.either_entry_len == 0);
        assert(request.either_rows_delta == 0);
        switch (outcome) {
            // Refused whole: nothing of it ran.
            .nothing_applied => {
                assert(request.either_changes_delta == 0);
                env.stats.refused += 1;
            },
            // Refused whole, or taken and a write of it failed and was
            // rolled back: the page cannot say which.
            .failed => env.stats.failed += 1,
            .saved_not_shown => unreachable,
        }
        return;
    }
    // What is not the list: the header, then the log entry's body
    // and the dispatch count between its two sections. The list is
    // what is left, and it gives the response: its size in a Datastar
    // response or an engine's event depends on its line breaks, so it
    // is not read off the response.
    const header_len = answer_header_len(answer);
    const body_len = if (request.either_entry_len == 0)
        0
    else
        request.either_entry_len - @sizeOf(wal_mod.EntryHeader);
    assert(header_len + body_len + 1 <= answer.len);
    const list = answer[header_len + body_len + 1 ..];
    answer_check(env, response, list);
    env.stats.either_accepted += 1;
    env.stats.accepted += 1;
}

/// The page a render's list gives the client, its html items joined in
/// order into `page`, as the server must read the list (`items_read` in
/// `sidecar_answer.zig`): the count, then each item's kind, length and
/// bytes, nothing after the last. Null when the server must not deliver
/// the list: one it refuses as a violation (over `items_max`, cut short,
/// bytes after it, a kind none of `ItemKind`, html that is not UTF-8 or
/// holds a control byte but TAB, LF and CR), or one holding a js or
/// signals item, which a form that joins the list fails whether or not
/// it is valid (the engine's forms read it with `items_parse`).
fn items_page(list: []const u8, page: []u8) ?u32 {
    assert(page.len >= list.len);
    if (list.len == 0) return null;
    const count = list[0];
    if (count > protocol.items_max) return null;
    var pos: usize = 1;
    var page_len: u32 = 0;
    for (0..count) |_| {
        if (list.len - pos < protocol.item_header_size) return null;
        if (list[pos] != @intFromEnum(protocol.ItemKind.html)) return null;
        const len = std.mem.readInt(u32, list[pos + 1 ..][0..4], .big);
        pos += protocol.item_header_size;
        if (list.len - pos < len) return null;
        const bytes = list[pos..][0..len];
        if (!std.unicode.utf8ValidateSlice(bytes)) return null;
        for (bytes) |byte| {
            const control = byte < 0x20 or byte == 0x7f;
            if (control and byte != '\t' and byte != '\n' and byte != '\r') return null;
        }
        stdx.copy_disjoint(.exact, u8, page[page_len..][0..len], bytes);
        page_len += len;
        pos += len;
    }
    if (pos != list.len) return null;
    assert(page_len + 1 + @as(usize, count) * protocol.item_header_size == list.len);
    return page_len;
}

// =====================================================================
// The engine's answers, modelled: written here from the rules
// (`docs/plans/client-travel.md`, section 3; the vectors of
// `packages/vectors/answer_vectors.json`), not with `kissly.zig`, so
// that a change to the server's writer is a difference here.
// =====================================================================

/// One item of a list the engine keeps: its kind and its bytes, a slice
/// of the list.
const ModelItem = struct { kind: protocol.ItemKind, bytes: []const u8 };

/// The policy a document of the engine is sent with.
const engine_policy_header = "Content-Security-Policy: script-src 'self'; " ++
    "object-src 'none'; base-uri 'none'\r\n";

/// The items of a list the engine's forms keep, as the server must read
/// it (`items_read`, `item_check`): the count, then each item's kind,
/// length and bytes, nothing after the last; each item UTF-8, html with
/// no control byte but TAB, LF and CR, a js or signals item with no
/// control byte and no `<`, and JSON of its shape. Null when the server
/// must refuse it.
fn items_parse(list: []const u8, out: *[protocol.items_max]ModelItem) ?[]const ModelItem {
    if (list.len == 0) return null;
    const count = list[0];
    if (count > protocol.items_max) return null;
    var pos: usize = 1;
    for (out[0..count]) |*item| {
        if (list.len - pos < protocol.item_header_size) return null;
        const kind = std.meta.intToEnum(protocol.ItemKind, list[pos]) catch return null;
        const len = std.mem.readInt(u32, list[pos + 1 ..][0..4], .big);
        pos += protocol.item_header_size;
        if (list.len - pos < len) return null;
        const bytes = list[pos..][0..len];
        if (!std.unicode.utf8ValidateSlice(bytes)) return null;
        for (bytes) |byte| {
            const control = byte < 0x20 or byte == 0x7f;
            const allowed = switch (kind) {
                .html => !control or byte == '\t' or byte == '\n' or byte == '\r',
                .js, .signals => !control and byte != '<',
            };
            if (!allowed) return null;
        }
        if (kind != .html) {
            if (json_validate.validate(bytes, script_shape(kind)) != null) return null;
        }
        item.* = .{ .kind = kind, .bytes = bytes };
        pos += len;
    }
    if (pos != list.len) return null;
    return out[0..count];
}

/// Where the model writes, or, with no buffer, only counts.
const ModelOut = struct {
    buf: ?[]u8,
    len: usize = 0,

    fn raw(out: *ModelOut, bytes: []const u8) void {
        if (out.buf) |buf| stdx.copy_disjoint(.exact, u8, buf[out.len..][0..bytes.len], bytes);
        out.len += bytes.len;
    }

    /// 32 lowercase hex digits.
    fn hex(out: *ModelOut, value: u128) void {
        var digits: [32]u8 = undefined;
        assert((std.fmt.bufPrint(&digits, "{x:0>32}", .{value}) catch unreachable).len == 32);
        out.raw(&digits);
    }

    fn stamp(out: *ModelOut, sum: u128) void {
        out.hex(App.engine_build);
        out.raw(" ");
        out.hex(sum);
    }
};

/// A call's answer: one event named `kissly`; its stamp line, `at` and
/// the build and the sum; each item in the list's order, markup one
/// data line a line of it (cut at CR LF, CR or LF; `html` begins an
/// item, `+` continues it, the line after one space, none for an empty
/// line), a js or signals item one data line of its kind and bytes;
/// then the blank line.
fn engine_event_model(out: *ModelOut, sum: u128, items: []const ModelItem) void {
    out.raw("event: kissly\ndata: at ");
    out.stamp(sum);
    out.raw("\n");
    for (items) |item| {
        switch (item.kind) {
            .html => {
                var start: usize = 0;
                // Bounded: a line for each line break, and the last.
                for (0..item.bytes.len + 1) |line_index| {
                    const end = std.mem.indexOfAnyPos(u8, item.bytes, start, "\r\n");
                    const line = item.bytes[start .. end orelse item.bytes.len];
                    out.raw(if (line_index == 0) "data: html" else "data: +");
                    if (line.len > 0) {
                        out.raw(" ");
                        out.raw(line);
                    }
                    out.raw("\n");
                    const at = end orelse break;
                    const crlf = item.bytes[at] == '\r' and at + 1 < item.bytes.len and
                        item.bytes[at + 1] == '\n';
                    start = at + @as(usize, if (crlf) 2 else 1);
                } else unreachable;
            },
            .js, .signals => {
                out.raw("data: ");
                out.raw(@tagName(item.kind));
                out.raw(" ");
                out.raw(item.bytes);
                out.raw("\n");
            },
        }
    }
    out.raw("\n");
}

/// A navigation's document: the html items as they are, inside the
/// document that loads the engine unless their markup begins (after
/// spaces, tabs and line breaks, in any case) with `<!doctype` or
/// `<html`; then the inert answer script, its stamp, ` live` for a live
/// page, and each js or signals item a line of its kind and bytes.
fn engine_document_model(out: *ModelOut, sum: u128, live: bool, items: []const ModelItem) void {
    if (engine_document_wraps(items)) {
        out.raw("<!DOCTYPE html><html><head><meta charset=\"utf-8\"><script src=/kissly-");
        out.hex(App.engine_build);
        out.raw(".js></script></head><body>");
    }
    for (items) |item| {
        if (item.kind == .html) out.raw(item.bytes);
    }
    out.raw("<script type=\"kissly-answer\">\nat ");
    out.stamp(sum);
    if (live) out.raw(" live");
    out.raw("\n");
    for (items) |item| {
        if (item.kind == .html) continue;
        out.raw(@tagName(item.kind));
        out.raw(" ");
        out.raw(item.bytes);
        out.raw("\n");
    }
    out.raw("</script>");
}

/// Whether a document's markup is put inside the one that loads the
/// engine: its first nine bytes after white space, lowercased, begin
/// with neither word.
fn engine_document_wraps(items: []const ModelItem) bool {
    var prefix: [9]u8 = undefined;
    var prefix_len: usize = 0;
    var started = false;
    for (items) |item| {
        if (item.kind != .html) continue;
        for (item.bytes) |byte| {
            if (prefix_len == prefix.len) break;
            const space = byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
            if (!started and space) continue;
            started = true;
            prefix[prefix_len] = std.ascii.toLower(byte);
            prefix_len += 1;
        }
    }
    const markup = prefix[0..prefix_len];
    if (std.mem.startsWith(u8, markup, "<!doctype")) return false;
    return !std.mem.startsWith(u8, markup, "<html");
}

/// The bytes an answer in the engine's `form` takes in its buffer (its
/// headers' room, then its event or document), and its event's bytes,
/// which a live page's document is held to as a stream's.
fn engine_sizes(form: AnswerForm, live: bool, items: []const ModelItem) struct {
    size: usize,
    event: usize,
} {
    var event: ModelOut = .{ .buf = null };
    engine_event_model(&event, 0, items);
    switch (form) {
        .engine_event => return .{ .size = engine_event_headers + event.len, .event = event.len },
        .engine_document => {
            var document: ModelOut = .{ .buf = null };
            engine_document_model(&document, 0, live, items);
            return .{ .size = engine_document_headers + document.len, .event = event.len };
        },
        .stream_engine => return .{ .size = event.len, .event = event.len },
        .page, .datastar, .stream_datastar => unreachable,
    }
}

// =====================================================================
// Handle answers.
// =====================================================================

fn handle_make(env: *Env, context: HandleContext) HandleRecord {
    const mode = env.prng.enum_weighted(AnswerMode, env.weights.answer);
    var encoder: Encoder = .{ .buf = env.answer };
    return switch (mode) {
        .valid => handle_build(env, &encoder, context, handle_shape_valid(env, context)),
        .write_fails => handle_build(env, &encoder, context, handle_shape_fails(env, context)),
        .limit => handle_build(env, &encoder, context, handle_shape_limit(env, context)),
        .mutated => handle_mutate(env, &encoder, context),
        .truncated => handle_truncate(env, &encoder, context),
        .random => handle_random(env, &encoder),
    };
}

fn handle_shape_valid(env: *Env, context: HandleContext) HandleShape {
    const prng = &env.prng;
    var shape: HandleShape = .{ .page_len = page_len_random(env, context) };
    // A request's answer signs in or out now and then; a submitted
    // operation's or a cron's does not (`.session_no_browser`). A mutation's, any
    // of them, revokes now and then (`.session_revoke_read`).
    if (prng.chance(PRNG.ratio(1, 4))) {
        const browser = context.form != null;
        shape.session = switch (prng.int_inclusive(u8, 3)) {
            0 => if (browser) .sign_in else .none,
            1 => if (browser) .sign_out else .none,
            2 => if (context.mutation) .revoke else .none,
            3 => if (context.mutation and browser) .revoke_sign_in else .none,
            else => unreachable,
        };
    }
    if (context.mutation) {
        if (!prng.chance(PRNG.ratio(1, 4))) {
            shape.writes = if (prng.chance(PRNG.ratio(1, 8)))
                prng.range_inclusive(u8, 1, protocol.writes_max)
            else
                prng.range_inclusive(u8, 1, 4);
        }
        const room = @min(context.dispatch_room, constants.dispatches_per_handle_max);
        if (room > 0 and prng.chance(PRNG.ratio(1, 4))) {
            shape.dispatches = prng.range_inclusive(u8, 1, room);
        }
    }
    // A refusal now and then, keeping its writes when it has some
    // (`.refusal_unkept` is the one that does not).
    if (prng.chance(PRNG.ratio(1, 8))) {
        shape.status_unknown = true;
        if (shape.writes > 0 or shape.dispatches > 0 or prng.boolean()) shape.keep = 1;
    }
    items_settle(prng, &shape, context.form != null);
    return shape;
}

/// The html items a page is split into, unless the shape named them: one
/// to four for a page; for none, none at all (a submitted operation or a
/// cron has no render) or, for a request, up to two empty ones.
fn items_settle(prng: *PRNG, shape: *HandleShape, browser: bool) void {
    if (shape.items > 0) return;
    if (shape.page_len > 0) {
        shape.items = prng.range_inclusive(u8, 1, 4);
    } else if (browser) {
        shape.items = prng.int_inclusive(u8, 2);
    }
    assert(shape.items <= 4);
    if (shape.page_len > 0) assert(shape.items > 0);
}

fn handle_shape_fails(env: *Env, context: HandleContext) HandleShape {
    var shape = handle_shape_valid(env, context);
    shape.writes = @max(shape.writes, 1);
    shape.fails_index = env.prng.int_inclusive(u8, shape.writes - 1);
    // Now and then with a page in a large buffer, which the failure
    // must give back.
    if (context.form) |form| {
        if (env.prng.boolean() and !answer_form_stream(form)) {
            shape.page_len = env.prng.range_inclusive(
                u32,
                page_budget(form, .connection, context.live) + 1,
                page_budget(form, .large, context.live),
            );
        }
    }
    items_settle(&env.prng, &shape, context.form != null);
    return shape;
}

/// A page under the response's budgets, mostly short, now and then at
/// or past what a connection's own buffer holds.
fn page_len_random(env: *Env, context: HandleContext) u32 {
    const prng = &env.prng;
    // A submitted operation and a cron have no render: no page
    // (`.page_no_browser`).
    const form = context.form orelse return 0;
    const connection_max = page_budget(form, .connection, context.live);
    const large_max = page_budget(form, .large, context.live);
    // A stream's first event has one budget, a connection's buffer's.
    assert((connection_max == large_max) == answer_form_stream(form));
    if (connection_max == large_max) {
        return switch (prng.int_inclusive(u8, 7)) {
            0 => 0,
            1...5 => prng.int_inclusive(u32, 300),
            6 => connection_max,
            7 => prng.range_inclusive(u32, connection_max - 16, connection_max + 16),
            else => unreachable,
        };
    }
    return switch (prng.int_inclusive(u8, 9)) {
        0 => 0,
        1...5 => prng.int_inclusive(u32, 300),
        6 => connection_max,
        7 => prng.range_inclusive(u32, connection_max - 16, connection_max + 16),
        8 => prng.range_inclusive(u32, connection_max + 1, large_max),
        9 => large_max,
        else => unreachable,
    };
}

fn handle_shape_limit(env: *Env, context: HandleContext) HandleShape {
    const prng = &env.prng;
    const limit = prng.enum_weighted(HandleLimit, env.weights.handle_limit);
    // A submitted operation's or a cron's page is refused: none, but where the
    // limit is a page's.
    var shape: HandleShape = .{
        .page_len = if (context.form == null) 0 else prng.int_inclusive(u32, 64),
    };
    // With no browser, a budget of either form of a page.
    const form = context.form orelse if (prng.boolean()) AnswerForm.datastar else .page;
    switch (limit) {
        .writes_at => shape.writes = protocol.writes_max,
        .writes_over => shape.writes = protocol.writes_max + 1,
        .sql_at, .sql_over, .sql_empty => {
            shape.writes = prng.range_inclusive(u8, 1, 3);
            shape.sql_len_index = prng.int_inclusive(u8, shape.writes - 1);
            shape.sql_len = switch (limit) {
                .sql_at => protocol.sql_max,
                .sql_over => protocol.sql_max + 1,
                .sql_empty => 0,
                else => unreachable,
            };
        },
        .parameters_max => {
            shape.writes = prng.range_inclusive(u8, 1, 3);
            shape.parameters_max_index = prng.int_inclusive(u8, shape.writes - 1);
        },
        .cell_value_max => {
            shape.writes = prng.range_inclusive(u8, 1, 3);
            shape.code_len_index = prng.int_inclusive(u8, shape.writes - 1);
            shape.code_len = protocol.cell_value_max;
        },
        .dispatches_at => shape.dispatches = constants.dispatches_per_handle_max,
        .dispatches_over => shape.dispatches = constants.dispatches_per_handle_max + 1,
        .page_connection_at, .page_connection_over, .page_large_at, .page_large_over => {
            const buffer: Buffer = switch (limit) {
                .page_connection_at, .page_connection_over => .connection,
                else => .large,
            };
            const over = limit == .page_connection_over or limit == .page_large_over;
            shape.page_len = page_budget(form, buffer, context.live) + @intFromBool(over);
            // The engine's budgets are of one item: split, each item
            // adds its own line.
            if (answer_form_engine(form)) shape.items = 1;
        },
        .session_unknown => shape.session = .unknown_byte,
        .session_user_zero => shape.session = .sign_in_zero,
        .session_revoke_zero => shape.session = .revoke_zero,
        .session_no_browser => shape.session = switch (prng.int_inclusive(u8, 2)) {
            0 => .sign_in,
            1 => .sign_out,
            2 => .revoke_sign_in,
            else => unreachable,
        },
        .session_revoke_read => shape.session = .revoke,
        .page_no_browser => {
            shape.page_len = prng.range_inclusive(u32, 1, 64);
            shape.items = 1;
        },
        .keep_byte_unknown => {
            shape.status_unknown = prng.boolean();
            shape.keep = prng.range_inclusive(u8, 2, 255);
        },
        .keep_beside_ok => shape.keep = 1,
        .rows_kind_unknown => {
            shape.writes = prng.range_inclusive(u8, 1, 3);
            shape.rows_kind = prng.range_inclusive(u8, 3, 255);
        },
        .rows_mismatch => {
            shape.writes = prng.range_inclusive(u8, 1, 3);
            shape.rows_wrong_index = prng.int_inclusive(u8, shape.writes - 1);
        },
        .refusal_unkept => {
            shape.status_unknown = true;
            shape.writes = prng.int_inclusive(u8, 2);
            if (shape.writes == 0) shape.dispatches = 1;
        },
        .frame_full => {
            // A mutation's rows fill the frame; a read's page does,
            // over every budget.
            shape.frame_full = true;
            shape.writes = if (context.mutation) 4 else 0;
            shape.page_len = if (context.mutation)
                prng.range_inclusive(u32, 1_000, 2_000)
            else
                answer_max;
        },
        else => handle_shape_limit_items(prng, &shape, limit),
    }
    items_settle(prng, &shape, context.form != null);
    if (shape.items_fault == .kind_unknown) shape.items = @max(shape.items, 1);
    return shape;
}

/// The limits of the render's list (protocol 19).
fn handle_shape_limit_items(prng: *PRNG, shape: *HandleShape, limit: HandleLimit) void {
    switch (limit) {
        .items_at => shape.items = protocol.items_max,
        .items_over => shape.items = protocol.items_max + 1,
        .item_kind_unknown => shape.items_fault = .kind_unknown,
        .item_cut_short => shape.items_fault = .cut_short,
        .items_trailing => shape.items_fault = .trailing,
        .item_html_control, .item_utf8_invalid => {
            // A byte of the page is the fault: a page of one at least.
            shape.page_len = prng.range_inclusive(u32, 1, 64);
            shape.items_fault = if (limit == .item_html_control) .html_control else .utf8_invalid;
        },
        .item_script_byte => shape.items_fault = .script_byte,
        .item_script_json => shape.items_fault = .script_json,
        .item_script_valid => shape.items_fault = .script_valid,
        else => unreachable,
    }
}

/// What the server must do with an answer built from `shape`, with the
/// list `list`: the limits, in the order the server reads them, then
/// what the request can take.
fn handle_verdict(context: HandleContext, shape: HandleShape, list: List) Verdict {
    switch (shape.session) {
        .none, .revoke => {},
        .sign_in, .sign_out, .revoke_sign_in => if (context.form == null) return .refuse,
        .unknown_byte, .sign_in_zero, .revoke_zero => return .refuse,
    }
    if (shape.keep > 1) return .refuse;
    if (shape.keep == 1 and !shape.status_unknown) return .refuse;
    if (shape.writes > protocol.writes_max) return .refuse;
    if (shape.rows_kind != 0) return .refuse;
    if (shape.sql_len_index != null) {
        if (shape.sql_len == 0 or shape.sql_len > protocol.sql_max) return .refuse;
    }
    if (shape.dispatches > constants.dispatches_per_handle_max) return .refuse;
    // The list is read with the answer, before what it asks is weighed.
    if (list.count > protocol.items_max) return .refuse;
    switch (shape.items_fault) {
        .none, .script_valid => {},
        .kind_unknown,
        .cut_short,
        .trailing,
        .html_control,
        .utf8_invalid,
        .script_byte,
        .script_json,
        => return .refuse,
    }
    // The page, its html items together, over the SDK's `page_max`,
    // whatever form the request is answered in: read with the list.
    if (list.page_len > sdk_page_max()) return .refuse;
    const revokes = shape.session == .revoke or shape.session == .revoke_sign_in;
    if (!context.mutation and (shape.writes > 0 or shape.dispatches > 0 or revokes)) {
        return .refuse_kept;
    }
    // A refusal that writes or dispatches and does not keep them.
    if (shape.status_unknown and shape.keep == 0 and (shape.writes > 0 or shape.dispatches > 0)) {
        return .refuse_kept;
    }
    // A js or signals item: failed, the sidecar kept, whatever the page,
    // but to the engine's forms, which keep the list whole.
    const engine = if (context.form) |form| answer_form_engine(form) else false;
    if (shape.items_fault == .script_valid and !engine) return .refuse_kept;
    const stream = if (context.form) |form| answer_form_stream(form) else false;
    // A live operation's answer that opens a stream changes no session:
    // a violation (`stream_page_refused`). A revoke from a read is
    // refused above.
    if (stream and (shape.session == .sign_in or shape.session == .sign_out)) return .refuse;
    const page_len = list.page_len;
    assert(page_len <= sdk_page_max());
    if (context.form) |form| {
        // Within the SDK's `page_max` (above) and over what the request's
        // form fits: the render's failure.
        if (engine) {
            if (!list.engine_fits) return .refuse_kept;
        } else {
            // Letters: one line, its event's size its page's and the
            // framing.
            const fits = if (form == .stream_datastar)
                page_len <= stream_datastar_page_max
            else
                page_len <= page_max(.large, form == .datastar);
            if (!fits) return .refuse_kept;
        }
    } else if (list.count > 0) {
        // A submitted operation's or a cron's: no browser, no render,
        // and so no item, empty or not.
        return .refuse;
    }
    if (shape.dispatches > context.dispatch_room) return .nothing_applied;
    // Over a connection's own buffer: a large one, or none free. A
    // stream's event is sent from the connection's own.
    if (context.form != null and !stream) {
        const form = context.form.?;
        const large = if (engine)
            list.engine_size > buffer_size(.connection)
        else
            page_len > page_max(.connection, form == .datastar);
        if (large and context.pool_free == 0) return .nothing_applied;
    }
    if (shape.fails_index != null) return .fail;
    if (shape.rows_wrong_index != null) return .fail;
    return .accept;
}

fn handle_build(
    env: *Env,
    encoder: *Encoder,
    context: HandleContext,
    shape: HandleShape,
) HandleRecord {
    const prng = &env.prng;
    // The status: "ok", or one the project does not have, which the
    // server takes as `storage_error`.
    const status: []const u8 = if (shape.status_unknown) "zz" else "ok";
    encoder.int(u16, @intCast(status.len));
    encoder.bytes(status);
    const session = session_build(prng, encoder, shape.session);
    encoder.int(u8, shape.keep);
    const write_count_at = encoder.len;
    encoder.int(u8, shape.writes);
    rows_build(prng, encoder, shape);
    var record: HandleRecord = .{
        .verdict = undefined,
        .len = 0,
        .write_count_at = write_count_at,
        .writes_start = encoder.len,
        .write_count = shape.writes,
        .dispatch_count_at = 0,
        .dispatch_count = shape.dispatches,
        .items_at = 0,
        .session = session,
    };
    for (0..shape.writes) |index| {
        record.write_at[index] = encoder.len;
        record.rows[index] = write_build(env, encoder, shape, @intCast(index));
    }
    record.dispatch_count_at = encoder.len;
    encoder.int(u8, shape.dispatches);
    for (0..shape.dispatches) |index| {
        record.dispatch_at[index] = encoder.len;
        dispatch_build(env, encoder);
    }
    var list = items_build(env, encoder, shape, &record);
    if (shape.frame_full) assert(encoder.len == answer_max);
    record.len = encoder.len;
    if (context.form) |form| {
        if (answer_form_engine(form)) {
            engine_measure(&list, encoder.buf[record.items_at..record.len], form, context.live);
        }
    }
    record.verdict = handle_verdict(context, shape, list);
    return record;
}

/// The bytes the engine's answer of a built list takes, and whether it
/// fits: its buffer, a large one at most; for a live page's document,
/// its event within a stream's too. A list the server refuses on sight
/// is measured as nothing: its verdict says so first.
fn engine_measure(list: *List, bytes: []const u8, form: AnswerForm, live: bool) void {
    var items_buf: [protocol.items_max]ModelItem = undefined;
    const items = items_parse(bytes, &items_buf) orelse {
        assert(list.engine_size == 0);
        return;
    };
    const sizes = engine_sizes(form, live, items);
    if (form == .stream_engine) {
        // A stream's first event, in the connection's own buffer.
        list.engine_size = sizes.event;
        list.engine_fits = sizes.event <= engine_stream_event_max;
        return;
    }
    list.engine_size = sizes.size;
    const fits_buffer = sizes.size <= buffer_size(.large);
    const fits_stream = form != .engine_document or !live or
        sizes.event <= engine_stream_event_max;
    list.engine_fits = fits_buffer and fits_stream;
}

/// The render's list (protocol 19): `shape.items` html items of letters
/// whose join is the page, `shape.page_len` bytes (less what the frame
/// has no room for), split at random; a script item among them for a
/// script fault; then the shape's fault made.
fn items_build(env: *Env, encoder: *Encoder, shape: HandleShape, record: *HandleRecord) List {
    const prng = &env.prng;
    const html_count = shape.items;
    const script = shape.items_fault.script();
    const count: u8 = html_count + @intFromBool(script);
    assert(count <= items_built_max);
    if (shape.page_len > 0) assert(html_count > 0);
    record.items_at = encoder.len;
    encoder.int(u8, count);
    const headers = @as(u32, html_count) * protocol.item_header_size;
    const reserve: u32 = if (shape.items_fault == .none) 0 else items_fault_room;
    assert(encoder.room() >= headers + reserve);
    const page_len = @min(shape.page_len, encoder.room() - headers - reserve);
    if (shape.items_fault != .none) assert(page_len == shape.page_len);

    const script_index: ?u8 = if (script) prng.int_inclusive(u8, html_count) else null;
    var left = page_len;
    var html_index: u8 = 0;
    for (0..count) |index| {
        record.item_at[index] = encoder.len;
        if (script_index != null and script_index.? == index) {
            item_script_build(prng, encoder, shape.items_fault);
            continue;
        }
        const len = if (html_index + 1 == html_count)
            left
        else if (prng.boolean())
            prng.int_inclusive(u32, left)
        else
            left / (html_count - html_index);
        encoder.int(u8, @intFromEnum(protocol.ItemKind.html));
        encoder.int(u32, len);
        encoder.letters(prng, len);
        left -= len;
        html_index += 1;
    }
    assert(left == 0);
    assert(html_index == html_count);
    record.item_count = count;
    record.page_len = page_len;
    items_fault_make(prng, encoder, shape.items_fault, record);
    return .{ .count = encoder.buf[record.items_at], .page_len = page_len };
}

/// A list's fault, made on the list written: an item's kind, one item
/// more than there are (with none of it or part of its header) or the
/// last item's length past the end, bytes after the last item, or a
/// byte of an html item that is a control byte or not UTF-8.
fn items_fault_make(
    prng: *PRNG,
    encoder: *Encoder,
    fault: ItemsFault,
    record: *const HandleRecord,
) void {
    const buf = encoder.buf;
    switch (fault) {
        .none, .script_byte, .script_json, .script_valid => {},
        .kind_unknown => {
            const at = record.item_at[prng.int_inclusive(u8, record.item_count - 1)];
            buf[at] = if (prng.boolean()) 0 else prng.range_inclusive(u8, 4, 255);
        },
        .cut_short => switch (prng.int_inclusive(u8, 2)) {
            0 => buf[record.items_at] += 1,
            1 => {
                buf[record.items_at] += 1;
                const part = prng.range_inclusive(u32, 1, protocol.item_header_size - 1);
                prng.fill(buf[encoder.len..][0..part]);
                encoder.len += part;
            },
            2 => if (record.item_count == 0) {
                buf[record.items_at] += 1;
            } else {
                const len_at = record.item_at[record.item_count - 1] + 1;
                const len = std.mem.readInt(u32, buf[len_at..][0..4], .big);
                const over = prng.range_inclusive(u32, 1, 8);
                std.mem.writeInt(u32, buf[len_at..][0..4], len + over, .big);
            },
            else => unreachable,
        },
        .trailing => {
            const extra = prng.range_inclusive(u32, 1, 8);
            prng.fill(buf[encoder.len..][0..extra]);
            encoder.len += extra;
        },
        .html_control, .utf8_invalid => {
            // An html item with bytes: the page has one at least.
            assert(record.page_len > 0);
            const first = prng.int_inclusive(u8, record.item_count - 1);
            for (0..record.item_count) |offset| {
                const at = record.item_at[(first + offset) % record.item_count];
                assert(buf[at] == @intFromEnum(protocol.ItemKind.html));
                const len = std.mem.readInt(u32, buf[at + 1 ..][0..4], .big);
                if (len == 0) continue;
                const byte_at = at + protocol.item_header_size + prng.int_inclusive(u32, len - 1);
                buf[byte_at] = if (fault == .html_control)
                    control_forbidden(prng)
                else if (prng.boolean())
                    // A continuation byte after a letter, or first.
                    prng.range_inclusive(u8, 0x80, 0xbf)
                else
                    // Never in UTF-8.
                    prng.range_inclusive(u8, 0xf8, 0xff);
                return;
            } else unreachable;
        },
    }
}

/// A control byte an html item may not hold: below 0x20 but TAB, LF
/// and CR, or DEL.
fn control_forbidden(prng: *PRNG) u8 {
    const byte = prng.int_inclusive(u8, 0x20);
    const forbidden = switch (byte) {
        '\t', '\n', '\r' => 0x00,
        0x20 => 0x7f,
        else => byte,
    };
    assert(forbidden < 0x20 or forbidden == 0x7f);
    assert(forbidden != '\t' and forbidden != '\n' and forbidden != '\r');
    return forbidden;
}

const ScriptItem = struct { kind: protocol.ItemKind, json: []const u8 };

/// A js item's values nested `depth` deep in all, the outermost object
/// counted: at `json_validate.depth_max` valid, one more refused. The
/// outer object is one, so `values` is `depth - 1` objects.
fn script_nested(comptime depth: u32) []const u8 {
    comptime {
        assert(depth >= 2);
        var values: []const u8 = "1";
        for (1..depth) |_| values = "{\"a\":" ++ values ++ "}";
        return "{\"code\":\"f(a)\",\"values\":" ++ values ++ "}";
    }
}

/// js and signals items the server must find valid: JSON of their shape,
/// no control byte and no `<` (written `\u003c`, as every SDK does).
const scripts_valid = [_]ScriptItem{
    .{ .kind = .js, .json = "{\"code\":\"x()\",\"values\":{}}" },
    .{ .kind = .js, .json = "{\"values\":{\"n\":[1,2.5,\"s\",null]},\"code\":\"f(n)\"}" },
    .{ .kind = .js, .json = " { \"code\" : \"a \\u003c b\" , \"values\" : { } } " },
    .{ .kind = .js, .json = script_nested(json_validate.depth_max) },
    .{ .kind = .signals, .json = "{\"a\":1}" },
    .{ .kind = .signals, .json = "{}" },
    .{ .kind = .signals, .json = "{\"a\":true,\"b\":\"\\u003cs\",\"c\":-1.5e3,\"a\":false}" },
};

/// js and signals items that are not JSON of their shape, with no
/// control byte and no `<`.
const scripts_invalid = [_]ScriptItem{
    .{ .kind = .js, .json = "{\"code\":\"x()\"}" },
    .{ .kind = .js, .json = "{\"code\":1,\"values\":{}}" },
    .{ .kind = .js, .json = "{\"code\":\"x\",\"values\":[]}" },
    .{ .kind = .js, .json = "{\"code\":\"x\",\"values\":{},\"z\":1}" },
    .{ .kind = .js, .json = "{\"code\":\"x\",\"code\":\"y\",\"values\":{}}" },
    .{ .kind = .js, .json = "{\"c\\u006fde\":\"x\",\"values\":{}}" },
    .{ .kind = .js, .json = "{\"code\":\"x\",\"values\":{}" },
    .{ .kind = .js, .json = "{\"code\":\"x\",\"values\":{}} x" },
    .{ .kind = .js, .json = script_nested(json_validate.depth_max + 1) },
    .{ .kind = .js, .json = "" },
    .{ .kind = .signals, .json = "{\"a\":null}" },
    .{ .kind = .signals, .json = "{\"a\":{}}" },
    .{ .kind = .signals, .json = "{\"a\":[1]}" },
    .{ .kind = .signals, .json = "[1]" },
    .{ .kind = .signals, .json = "{\"a\":1,}" },
    .{ .kind = .signals, .json = "\"a\"" },
    .{ .kind = .signals, .json = "{a:1}" },
    .{ .kind = .signals, .json = "{\"a\":01}" },
    .{ .kind = .signals, .json = "{\"a\":\"\\x\"}" },
    .{ .kind = .signals, .json = "{\"a\":\"\\udc00\"}" },
};

comptime {
    @setEvalBranchQuota(10_000);
    for (scripts_valid ++ scripts_invalid) |item| {
        assert(item.json.len < items_fault_room - protocol.item_header_size - 1);
        for (item.json) |byte| assert(byte >= 0x20 and byte != 0x7f and byte != '<');
    }
}

/// The tables above against the validator the server runs, at every
/// start: a table that says "invalid" of an item the server finds valid
/// makes the model expect a refusal the server never gives (seed 92,
/// a depth one short of its doc).
fn scripts_check() void {
    for (scripts_valid) |item| {
        assert(json_validate.validate(item.json, script_shape(item.kind)) == null);
    }
    for (scripts_invalid) |item| {
        assert(json_validate.validate(item.json, script_shape(item.kind)) != null);
    }
}

fn script_shape(kind: protocol.ItemKind) json_validate.Shape {
    return switch (kind) {
        .html => unreachable,
        .js => .js,
        .signals => .signals,
    };
}

/// A js or signals item, with its header: a valid one, one that is not
/// JSON of its shape, or a valid one with `<` or a control byte put in
/// at random (in a string, between tokens, or anywhere: refused for the
/// byte, whether or not it leaves the JSON valid).
fn item_script_build(prng: *PRNG, encoder: *Encoder, fault: ItemsFault) void {
    const item = switch (fault) {
        .script_valid, .script_byte => scripts_valid[prng.index(&scripts_valid)],
        .script_json => scripts_invalid[prng.index(&scripts_invalid)],
        else => unreachable,
    };
    encoder.int(u8, @intFromEnum(item.kind));
    if (fault != .script_byte) {
        encoder.int(u32, @intCast(item.json.len));
        encoder.bytes(item.json);
        return;
    }
    const at = prng.int_inclusive(usize, item.json.len);
    const byte: u8 = if (prng.boolean()) '<' else switch (prng.int_inclusive(u8, 0x20)) {
        0x20 => 0x7f,
        else => |control| control,
    };
    encoder.int(u32, @intCast(item.json.len + 1));
    encoder.bytes(item.json[0..at]);
    encoder.int(u8, byte);
    encoder.bytes(item.json[at..]);
}

/// The session part, `[byte]` or `[byte][user 16 LE]`; returns the
/// change the server takes from it (none for one it refuses). A revoke
/// names a user of the pool; a sign-in now and then one too.
fn session_build(prng: *PRNG, encoder: *Encoder, shape: SessionShape) App.SessionAction {
    const unknown_min = @intFromEnum(protocol.SessionByte.revoke_sign_in) + 1;
    switch (shape) {
        .none, .sign_out, .unknown_byte => {
            encoder.int(u8, switch (shape) {
                .none => @intFromEnum(protocol.SessionByte.none),
                .sign_out => @intFromEnum(protocol.SessionByte.sign_out),
                .unknown_byte => prng.range_inclusive(u8, unknown_min, 255),
                else => unreachable,
            });
            return if (shape == .sign_out) .sign_out else .none;
        },
        .sign_in, .sign_in_zero, .revoke, .revoke_sign_in, .revoke_zero => {
            const byte: protocol.SessionByte = switch (shape) {
                .sign_in, .sign_in_zero => .sign_in,
                .revoke, .revoke_zero => .revoke,
                .revoke_sign_in => .revoke_sign_in,
                else => unreachable,
            };
            const pool_user = users_pool[prng.index(&users_pool)];
            const user: u128 = switch (shape) {
                .sign_in_zero, .revoke_zero => 0,
                .sign_in => if (prng.boolean()) pool_user else prng.int(u128) | 1,
                .revoke, .revoke_sign_in => pool_user,
                else => unreachable,
            };
            encoder.int(u8, @intFromEnum(byte));
            encoder.int(u128, @byteSwap(user));
            if (user == 0) return .none;
            return switch (byte) {
                .sign_in => .{ .sign_in = user },
                .revoke => .{ .revoke = user },
                .revoke_sign_in => .{ .revoke_sign_in = user },
                else => unreachable,
            };
        },
    }
}

/// The rows each write expects: each insert changes its one row, so
/// unstated, `any` or exactly 1 is taken; the one `rows_wrong_index`
/// names expects 2, and its write fails, rolled back
/// (`.rows_mismatch`); `rows_kind` other than 0 is a byte past the kinds
/// (`.rows_kind_unknown`), a violation.
fn rows_build(prng: *PRNG, encoder: *Encoder, shape: HandleShape) void {
    for (0..shape.writes) |index| {
        if (shape.rows_kind != 0 and index == 0) {
            encoder.int(u8, shape.rows_kind);
            encoder.int(u32, 0);
            continue;
        }
        if (shape.rows_wrong_index == @as(u8, @intCast(index))) {
            encoder.int(u8, @intFromEnum(protocol.RowsKind.exactly));
            encoder.int(u32, 2);
            continue;
        }
        const kind = prng.enum_uniform(protocol.RowsKind);
        encoder.int(u8, @intFromEnum(kind));
        encoder.int(u32, if (kind == .exactly) 1 else 0);
    }
}

/// `[sql_len][sql][param_count][params]`: the insert of one row, its
/// email new (or taken, for the write that fails).
fn write_build(env: *Env, encoder: *Encoder, shape: HandleShape, index: u8) Row {
    const prng = &env.prng;
    const parameters_max = shape.parameters_max_index == index;
    const sql: []const u8 = if (parameters_max) insert_sql_parameters_max else insert_sql;
    const sql_len: usize = if (shape.sql_len_index == index) shape.sql_len else sql.len;
    encoder.int(u16, @intCast(sql_len));
    if (sql_len >= sql.len) {
        encoder.bytes(sql);
        @memset(encoder.buf[encoder.len..][0 .. sql_len - sql.len], ' ');
        encoder.len += @intCast(sql_len - sql.len);
    } else {
        // Shorter than the insert: none at all.
        assert(sql_len == 0);
    }
    const parameters: u8 = if (parameters_max) protocol.parameters_max else 2;
    encoder.int(u8, parameters);

    var email_buf: [16]u8 = undefined;
    const email = if (shape.fails_index == index)
        taken_email
    else
        std.fmt.bufPrint(&email_buf, "f{d}", .{env.email_next}) catch unreachable;
    env.email_next += 1;
    encoder.int(u8, @intFromEnum(protocol.TypeTag.text));
    encoder.int(u16, @intCast(email.len));
    const email_at = encoder.len;
    encoder.bytes(email);

    const code_len: u32 = if (shape.code_len_index == index)
        shape.code_len
    else if (shape.frame_full and index + 1 == shape.writes)
        frame_full_code_len(encoder, shape, index)
    else if (shape.frame_full)
        65_300
    else
        prng.int_inclusive(u32, 24);
    assert(code_len <= protocol.cell_value_max);
    encoder.int(u8, @intFromEnum(protocol.TypeTag.text));
    encoder.int(u16, @intCast(code_len));
    const code_at = encoder.len;
    encoder.letters(prng, code_len);
    if (parameters_max) {
        for (2..protocol.parameters_max) |_| encoder.int(u8, @intFromEnum(protocol.TypeTag.null));
    }
    return .{
        .email_at = email_at,
        .email_len = @intCast(email.len),
        .code_at = code_at,
        .code_len = code_len,
    };
}

/// The code of the last write of a full frame: what is left once the
/// dispatch count and the list are kept room for.
fn frame_full_code_len(encoder: *const Encoder, shape: HandleShape, index: u8) u32 {
    _ = index;
    // Written so far of this write: SQL length, SQL, parameter count,
    // the email's tag, length and bytes; to come: the code's tag and
    // length, then the dispatch count and the list: its count, each
    // item's header, and the page.
    const headers = @as(u32, shape.items) * protocol.item_header_size;
    const after = 1 + 2 + 1 + 1 + headers + shape.page_len;
    assert(encoder.room() >= after);
    return encoder.room() - after;
}

/// `[name_len][name][args_len][args]`: a worker of this project, with an
/// id and a JSON body.
fn dispatch_build(env: *Env, encoder: *Encoder) void {
    const prng = &env.prng;
    const name = @tagName(worker_operations[prng.index(worker_operations)]);
    encoder.int(u8, @intCast(name.len));
    encoder.bytes(name);
    const body = "{\"n\":1}";
    encoder.int(u16, 16 + body.len);
    var id: [16]u8 = undefined;
    prng.fill(&id);
    encoder.bytes(&id);
    encoder.bytes(body);
}

fn handle_random(env: *Env, encoder: *Encoder) HandleRecord {
    const prng = &env.prng;
    const len = switch (prng.int_inclusive(u8, 9)) {
        0...4 => prng.int_inclusive(u32, 16),
        5...7 => prng.int_inclusive(u32, 256),
        8 => prng.int_inclusive(u32, 8_192),
        9 => prng.int_inclusive(u32, answer_max),
        else => unreachable,
    };
    prng.fill(encoder.buf[0..len]);
    // Now and then a header the server reads past: a short status, no
    // session action, keep now and then, a few writes.
    if (len >= 7 and prng.boolean()) {
        const status_len = prng.int_inclusive(u16, 2);
        std.mem.writeInt(u16, encoder.buf[0..2], status_len, .big);
        encoder.buf[2 + status_len] = 0;
        encoder.buf[3 + status_len] = prng.int_inclusive(u8, 1);
        encoder.buf[4 + status_len] = prng.int_inclusive(u8, 3);
        // Now and then no writes, no dispatches, and a list that fills
        // the rest: one the server may take.
        const dispatch_count_at = 5 + @as(u32, status_len);
        if (dispatch_count_at < len and prng.boolean()) {
            encoder.buf[4 + status_len] = 0;
            encoder.buf[dispatch_count_at] = 0;
            items_random(prng, encoder.buf[dispatch_count_at + 1 .. len]);
        }
    }
    encoder.len = len;
    return .{
        .verdict = .either,
        .len = len,
        .write_count_at = 0,
        .writes_start = 0,
        .write_count = 0,
        .dispatch_count_at = 0,
        .dispatch_count = 0,
        .items_at = len,
    };
}

/// A list of items that fills `list` exactly, when it can: up to four,
/// their lengths at random, mostly html, of letters and the bytes a
/// page may hold (TAB, LF, CR, `<`), now and then random bytes or a
/// random kind.
fn items_random(prng: *PRNG, list: []u8) void {
    if (list.len == 0) return;
    const header = protocol.item_header_size;
    const count: u8 = @intCast(@min(prng.int_inclusive(u8, 4), (list.len - 1) / header));
    list[0] = count;
    var pos: usize = 1;
    for (0..count) |index| {
        const after = (count - index - 1) * header;
        const room = list.len - pos - header - after;
        const len = if (index + 1 == count) room else prng.int_inclusive(usize, room);
        list[pos] = if (prng.chance(PRNG.ratio(1, 8)))
            prng.int(u8)
        else
            @intFromEnum(protocol.ItemKind.html);
        std.mem.writeInt(u32, list[pos + 1 ..][0..4], @intCast(len), .big);
        pos += header;
        // Random bytes, as the buffer holds them, now and then.
        if (!prng.chance(PRNG.ratio(1, 4))) {
            for (list[pos..][0..len]) |*byte| {
                byte.* = if (prng.chance(PRNG.ratio(1, 16)))
                    "\t\n\r<"[prng.int_inclusive(u8, 3)]
                else
                    'a' + prng.int_inclusive(u8, 25);
            }
        }
        pos += len;
    }
    // A count of none leaves the rest: bytes after the list.
    if (count > 0) assert(pos == list.len);
}

/// A valid answer cut at one byte: refused wherever it is cut (a header,
/// write or dispatch cut short, no dispatch count or item count, or an
/// item cut short: the list runs to the answer's end).
fn handle_truncate(env: *Env, encoder: *Encoder, context: HandleContext) HandleRecord {
    const prng = &env.prng;
    const shape = handle_shape_valid(env, context);
    var record = handle_build(env, encoder, context, shape);
    if (record.len == 0) return record;
    // Mostly at or around a section's edge.
    const edges = [_]u32{
        0,
        2,
        record.write_count_at + 1,
        record.writes_start,
        record.dispatch_count_at,
        record.items_at,
        record.items_at + 1,
        if (record.item_count > 0) record.item_at[record.item_count - 1] else record.items_at,
    };
    const cut = if (prng.boolean())
        prng.int_inclusive(u32, record.len - 1)
    else
        @min(record.len - 1, edges[prng.index(&edges)] +| prng.int_inclusive(u32, 2) -| 1);
    assert(cut < record.len);
    record.len = cut;
    record.verdict = .refuse;
    return record;
}

/// A valid answer with one field changed. The verdict is the server's
/// to choose unless the change refuses the answer whatever follows it.
fn handle_mutate(env: *Env, encoder: *Encoder, context: HandleContext) HandleRecord {
    const prng = &env.prng;
    var shape = handle_shape_valid(env, context);
    if (context.mutation) {
        shape.writes = @max(shape.writes, 1);
        if (context.dispatch_room > 0) shape.dispatches = @max(shape.dispatches, 1);
    }
    var record = handle_build(env, encoder, context, shape);
    var field = prng.enum_weighted(HandleField, env.weights.handle_field);
    const writes_fields = field == .sql_len or field == .param_count or
        field == .param_tag or field == .param_len;
    if (writes_fields and record.write_count == 0) field = .write_count;
    const dispatch_fields = field == .name_len or field == .args_len;
    if (dispatch_fields and record.dispatch_count == 0) field = .dispatch_count;
    const item_fields = field == .item_kind or field == .item_len;
    if (item_fields and record.item_count == 0) field = .item_count;
    record.verdict = handle_field_mutate(env, encoder, context, &record, field);
    record.len = encoder.len;
    return record;
}

fn handle_field_mutate(
    env: *Env,
    encoder: *Encoder,
    context: HandleContext,
    record: *HandleRecord,
    field: HandleField,
) Verdict {
    const prng = &env.prng;
    const buf = encoder.buf;
    const len = record.len;
    switch (field) {
        .status_len => {
            const value = value_mutate(prng, 2, u16, len);
            std.mem.writeInt(u16, buf[0..2], value, .big);
            if (value == 2) return record.verdict;
            return if (2 + @as(u32, value) + 3 > len) .refuse else .either;
        },
        .write_count => {
            const at = record.write_count_at;
            const value = value_mutate(prng, record.write_count, u8, 255);
            buf[at] = value;
            if (value == record.write_count) return record.verdict;
            if (value > protocol.writes_max) return .refuse;
            if (!context.mutation and value > 0) return .refuse_any;
            return .either;
        },
        .sql_len => {
            const at = record.write_at[prng.int_inclusive(u8, record.write_count - 1)];
            const actual = std.mem.readInt(u16, buf[at..][0..2], .big);
            const value = value_mutate(prng, actual, u16, len - @as(u32, @intCast(at)));
            std.mem.writeInt(u16, buf[at..][0..2], value, .big);
            if (value == actual) return record.verdict;
            if (value == 0 or value > protocol.sql_max) return .refuse;
            return if (at + 2 + @as(u32, value) + 1 > len) .refuse else .either;
        },
        .param_count => {
            const at = record.write_at[prng.int_inclusive(u8, record.write_count - 1)];
            const count_at = at + 2 + std.mem.readInt(u16, buf[at..][0..2], .big);
            buf[count_at] = value_mutate(prng, buf[count_at], u8, 255);
            return if (buf[count_at] == 2) record.verdict else .either;
        },
        .param_tag => {
            const row = record.rows[prng.int_inclusive(u8, record.write_count - 1)];
            const tag_at = (if (prng.boolean()) row.email_at else row.code_at) - 3;
            buf[tag_at] = prng.int(u8);
            if (buf[tag_at] == @intFromEnum(protocol.TypeTag.text)) return record.verdict;
            _ = std.meta.intToEnum(protocol.TypeTag, buf[tag_at]) catch return .refuse;
            return .either;
        },
        .param_len => {
            const row = record.rows[prng.int_inclusive(u8, record.write_count - 1)];
            const len_at = (if (prng.boolean()) row.email_at else row.code_at) - 2;
            const actual = std.mem.readInt(u16, buf[len_at..][0..2], .big);
            const value = value_mutate(prng, actual, u16, len - len_at);
            std.mem.writeInt(u16, buf[len_at..][0..2], value, .big);
            return if (value == actual) record.verdict else .either;
        },
        .item_count, .item_kind, .item_len, .item_byte => {
            return handle_items_mutate(env, encoder, record, field);
        },
        else => return handle_dispatch_mutate(env, encoder, context, record, field),
    }
}

/// The render's list of a valid answer, html items of letters, changed.
/// Its count changed, the list is refused: fewer items leave bytes after
/// the last, more are cut short. An item's kind changed to any other is
/// refused: none of `ItemKind`, or js or signals that are letters, not
/// JSON. Its length or any byte changed: the server's to choose.
fn handle_items_mutate(
    env: *Env,
    encoder: *Encoder,
    record: *HandleRecord,
    field: HandleField,
) Verdict {
    const prng = &env.prng;
    const buf = encoder.buf;
    const len = record.len;
    assert(record.items_at < len);
    switch (field) {
        .item_count => {
            const actual = buf[record.items_at];
            assert(actual == record.item_count);
            buf[record.items_at] = value_mutate(prng, actual, u8, 255);
            return if (buf[record.items_at] == actual) record.verdict else .refuse;
        },
        .item_kind => {
            const at = record.item_at[prng.int_inclusive(u8, record.item_count - 1)];
            assert(buf[at] == @intFromEnum(protocol.ItemKind.html));
            buf[at] = prng.int(u8);
            if (buf[at] == @intFromEnum(protocol.ItemKind.html)) return record.verdict;
            return .refuse;
        },
        .item_len => {
            const len_at = record.item_at[prng.int_inclusive(u8, record.item_count - 1)] + 1;
            const actual = std.mem.readInt(u32, buf[len_at..][0..4], .big);
            const value = value_mutate(prng, actual, u32, len - len_at);
            std.mem.writeInt(u32, buf[len_at..][0..4], value, .big);
            return if (value == actual) record.verdict else .either;
        },
        .item_byte => {
            const at = prng.range_inclusive(u32, record.items_at, len - 1);
            const actual = buf[at];
            buf[at] = prng.int(u8);
            return if (buf[at] == actual) record.verdict else .either;
        },
        else => unreachable,
    }
}

fn handle_dispatch_mutate(
    env: *Env,
    encoder: *Encoder,
    context: HandleContext,
    record: *HandleRecord,
    field: HandleField,
) Verdict {
    const prng = &env.prng;
    const buf = encoder.buf;
    const len = record.len;
    switch (field) {
        .dispatch_count => {
            const at = record.dispatch_count_at;
            const value = value_mutate(prng, record.dispatch_count, u8, 255);
            buf[at] = value;
            if (value == record.dispatch_count) return record.verdict;
            if (value > constants.dispatches_per_handle_max) return .refuse;
            if (!context.mutation and value > 0) return .refuse_any;
            return .either;
        },
        .name_len => {
            const at = record.dispatch_at[prng.int_inclusive(u8, record.dispatch_count - 1)];
            const actual = buf[at];
            buf[at] = value_mutate(prng, actual, u8, 255);
            if (buf[at] == actual) return record.verdict;
            if (buf[at] == 0 or buf[at] > constants.worker_name_max) return .refuse;
            return .either;
        },
        .args_len => {
            const at = record.dispatch_at[prng.int_inclusive(u8, record.dispatch_count - 1)];
            const args_at = at + 1 + buf[at];
            const actual = std.mem.readInt(u16, buf[args_at..][0..2], .big);
            const value = value_mutate(prng, actual, u16, len - args_at);
            std.mem.writeInt(u16, buf[args_at..][0..2], value, .big);
            if (value == actual) return record.verdict;
            if (value < 16 or value > constants.worker_args_max) return .refuse;
            return if (args_at + 2 + @as(u32, value) > len) .refuse else .either;
        },
        .count_dropped => {
            // The dispatch count's byte taken out: the writes run on
            // into the dispatches.
            const at = record.dispatch_count_at;
            stdx.copy_left(.inexact, u8, buf[at .. len - 1], buf[at + 1 .. len]);
            encoder.len = len - 1;
            return .either;
        },
        .byte_inserted => {
            if (len == answer_max) return record.verdict;
            const edges = [_]u32{
                record.write_count_at + 1,
                record.writes_start,
                record.dispatch_count_at,
                record.items_at,
                record.items_at + 1,
            };
            const at = edges[prng.index(&edges)];
            stdx.copy_right(.inexact, u8, buf[at + 1 .. len + 1], buf[at..len]);
            buf[at] = prng.int(u8);
            encoder.len = len + 1;
            return .either;
        },
        else => unreachable,
    }
}

/// A length or count changed as the generator's modes say: one off
/// either way, zero, the type's most, past the end of what is there,
/// or any value.
fn value_mutate(prng: *PRNG, actual: anytype, comptime T: type, left: u32) T {
    const max = std.math.maxInt(T);
    return switch (prng.int_inclusive(u8, 5)) {
        0 => actual +| 1,
        1 => actual -| 1,
        2 => 0,
        3 => max,
        4 => @intCast(@min(max, left +| 1)),
        5 => prng.int(T),
        else => unreachable,
    };
}

// =====================================================================
// Route results.
// =====================================================================

fn route_make(env: *Env) RouteRecord {
    const mode = env.prng.enum_weighted(RouteMode, env.weights.route);
    var encoder: Encoder = .{ .buf = env.answer };
    return switch (mode) {
        .valid => route_build(env, &encoder, route_shape_valid(env)),
        .limit => route_build(env, &encoder, route_shape_limit(env)),
        .mutated => route_mutate(env, &encoder),
        .truncated => route_truncate(env, &encoder),
        .random => route_random(env, &encoder),
    };
}

fn route_shape_valid(env: *Env) RouteShape {
    const prng = &env.prng;
    const queries = if (prng.chance(PRNG.ratio(1, 8)))
        prng.int_inclusive(u8, protocol.queries_max)
    else
        prng.int_inclusive(u8, 3);
    // Now and then a page of the engine: two of the many operations,
    // too rare otherwise for a navigation to reach its document.
    const operations = if (prng.chance(PRNG.ratio(1, 4)))
        engine_page_operations
    else
        route_operations;
    var operation = operations[prng.index(operations)];
    // A collection's GET, mostly to the live operation its route names,
    // so that a stream's request keeps its place; now and then to
    // another, live or not, and it lets it go.
    if (env.request.active and env.request.kind == .live_read and
        prng.chance(PRNG.ratio(3, 4)))
    {
        operation = live_route_operation;
    }
    return .{
        .operation = @intFromEnum(operation),
        .body_len = if (prng.chance(PRNG.ratio(1, 8)))
            prng.int_inclusive(u32, App.body_max)
        else
            prng.int_inclusive(u32, 64),
        .queries = queries,
        .text_len = prng.int_inclusive(u32, 32),
    };
}

fn route_shape_limit(env: *Env) RouteShape {
    const prng = &env.prng;
    var shape = route_shape_valid(env);
    shape.body_len = prng.int_inclusive(u32, 16);
    shape.queries = @max(shape.queries, 1);
    switch (prng.enum_weighted(RouteLimit, env.weights.route_limit)) {
        .queries_at => shape.queries = protocol.queries_max,
        .queries_over => shape.queries = protocol.queries_max + 1,
        .declarations_at => return route_shape_declarations(shape, false),
        .declarations_over => return route_shape_declarations(shape, true),
        .body_at => shape.body_len = App.body_max,
        .body_over => shape.body_len = App.body_max + 1,
        .sql_at, .sql_over, .sql_empty => |limit| {
            shape.sql_len_index = prng.int_inclusive(u8, shape.queries - 1);
            shape.sql_len = switch (limit) {
                .sql_at => protocol.sql_max,
                .sql_over => protocol.sql_max + 1,
                .sql_empty => 0,
                else => unreachable,
            };
        },
        .keys_fewer => shape.keys_delta = -1,
        .keys_more => shape.keys_delta = 1,
        .key_mode => shape.key_mode_wrong_index = prng.int_inclusive(u8, shape.queries - 1),
        .trailing => shape.trailing = prng.range_inclusive(u8, 1, 8),
        .no_query_count => shape.no_query_count = true,
    }
    return shape;
}

/// Three queries whose text parameters make the declarations exactly
/// `declarations_max` bytes, or one more:
///   [query_count] 3 × ([mode][sql_len][sql][param_count][tag][len][text])
///   [key_count] 3 × ([key_len][key][mode]), keys of one byte.
fn route_shape_declarations(shape_in: RouteShape, over: bool) RouteShape {
    var shape = shape_in;
    const query_fixed = 1 + 2 + declaration_sql.len + 1 + 1 + 2;
    const fixed = 1 + 3 * query_fixed + 1 + 3 * (1 + 1 + 1);
    const texts: u32 = protocol.declarations_max + @as(u32, @intFromBool(over)) - @as(u32, fixed);
    shape.queries = 3;
    shape.keys_delta = 0;
    shape.text_lens = .{ texts / 3, texts / 3, texts - 2 * (texts / 3) };
    for (shape.text_lens.?) |text_len| assert(text_len <= protocol.cell_value_max);
    return shape;
}

/// What the server must do with a route result built from `shape`, its
/// declarations `declarations_len` bytes.
fn route_verdict(shape: RouteShape, declarations_len: u32) Verdict {
    if (shape.no_query_count) return .refuse;
    if (shape.body_len > App.body_max) return .refuse_kept;
    if (declarations_len > protocol.declarations_max) return .refuse;
    if (shape.queries > protocol.queries_max) return .refuse;
    if (shape.sql_len_index != null) {
        if (shape.sql_len == 0 or shape.sql_len > protocol.sql_max) return .refuse;
    }
    if (shape.keys_delta != 0) return .refuse;
    if (shape.key_mode_wrong_index != null) return .refuse;
    if (shape.trailing > 0) return .refuse;
    return .accept;
}

fn route_build(env: *Env, encoder: *Encoder, shape: RouteShape) RouteRecord {
    const prng = &env.prng;
    encoder.int(u16, shape.operation);
    var id: [16]u8 = undefined;
    prng.fill(&id);
    encoder.bytes(&id);
    encoder.int(u16, @intCast(shape.body_len));
    encoder.letters(prng, shape.body_len);
    var record: RouteRecord = .{
        .verdict = undefined,
        .len = 0,
        .operation = shape.operation,
        .body_len = shape.body_len,
        .query_count = shape.queries,
        .key_count_at = 0,
    };
    const declarations_at = encoder.len;
    if (!shape.no_query_count) {
        encoder.int(u8, shape.queries);
        var modes: [queries_built_max]protocol.QueryMode = undefined;
        for (modes[0..shape.queries], 0..) |*mode, index| {
            record.query_at[index] = encoder.len;
            mode.* = if (prng.boolean()) .query else .query_all;
            declaration_build(env, encoder, shape, @intCast(index), mode.*);
        }
        record.key_count_at = encoder.len;
        const keys: u8 = @intCast(@as(i16, shape.queries) + shape.keys_delta);
        encoder.int(u8, keys);
        for (0..keys) |index| {
            record.key_at[index] = encoder.len;
            const mode: protocol.QueryMode = if (index < shape.queries) modes[index] else .query;
            const wrong = shape.key_mode_wrong_index == @as(u8, @intCast(index));
            encoder.int(u8, 1);
            encoder.bytes("k");
            encoder.int(u8, @intFromEnum(mode) ^ @intFromBool(wrong));
        }
        encoder.letters(prng, shape.trailing);
    }
    record.len = encoder.len;
    record.verdict = route_verdict(shape, encoder.len - declarations_at);
    return record;
}

/// `[mode][sql_len][sql][param_count][params]`: a query of
/// `login_codes` by one text parameter.
fn declaration_build(
    env: *Env,
    encoder: *Encoder,
    shape: RouteShape,
    index: u8,
    mode: protocol.QueryMode,
) void {
    encoder.int(u8, @intFromEnum(mode));
    const sql_len: u32 = if (shape.sql_len_index == index) shape.sql_len else declaration_sql.len;
    encoder.int(u16, @intCast(sql_len));
    if (sql_len > 0) {
        assert(sql_len >= declaration_sql.len);
        encoder.bytes(declaration_sql);
        @memset(encoder.buf[encoder.len..][0 .. sql_len - declaration_sql.len], ' ');
        encoder.len += sql_len - @as(u32, declaration_sql.len);
    }
    encoder.int(u8, 1);
    const text_len = if (shape.text_lens) |lens| lens[index] else shape.text_len;
    encoder.int(u8, @intFromEnum(protocol.TypeTag.text));
    encoder.int(u16, @intCast(text_len));
    encoder.letters(&env.prng, text_len);
}

/// A valid route result cut at one byte: refused, wherever the cut is
/// (nothing may follow the keys, so nothing may be missing either).
fn route_truncate(env: *Env, encoder: *Encoder) RouteRecord {
    var record = route_build(env, encoder, route_shape_valid(env));
    assert(record.verdict == .accept);
    const prng = &env.prng;
    const edges = [_]u32{
        2,
        18,
        route_body_at,
        route_body_at + record.body_len,
        record.key_count_at,
    };
    record.len = if (prng.boolean())
        prng.int_inclusive(u32, record.len - 1)
    else
        @min(record.len - 1, edges[prng.index(&edges)] +| prng.int_inclusive(u32, 2) -| 1);
    record.verdict = .refuse;
    return record;
}

fn route_random(env: *Env, encoder: *Encoder) RouteRecord {
    const prng = &env.prng;
    const len = switch (prng.int_inclusive(u8, 3)) {
        0, 1 => prng.int_inclusive(u32, 64),
        2 => prng.int_inclusive(u32, 1_024),
        3 => prng.int_inclusive(u32, 140_000),
        else => unreachable,
    };
    prng.fill(encoder.buf[0..len]);
    // Now and then an operation and a short body the server reads past.
    if (len >= route_body_at and prng.boolean()) {
        const operation = route_operations[prng.index(route_operations)];
        std.mem.writeInt(u16, encoder.buf[0..2], @intFromEnum(operation), .big);
        std.mem.writeInt(u16, encoder.buf[18..20], prng.int_inclusive(u16, 8), .big);
    }
    encoder.len = len;
    return .{
        .verdict = .either,
        .len = len,
        .operation = 0,
        .body_len = 0,
        .query_count = 0,
        .key_count_at = 0,
    };
}

/// A valid route result with one field changed. Refused whatever follows
/// when the change is to a value the server refuses on sight, or to a
/// mode or a key count, which the keys must repeat; otherwise the
/// server's to choose.
fn route_mutate(env: *Env, encoder: *Encoder) RouteRecord {
    const prng = &env.prng;
    var shape = route_shape_valid(env);
    shape.queries = @max(shape.queries, 1);
    var record = route_build(env, encoder, shape);
    assert(record.verdict == .accept);
    const field = prng.enum_weighted(RouteField, env.weights.route_field);
    record.verdict = route_field_mutate(env, encoder, &record, field);
    record.len = encoder.len;
    return record;
}

fn route_field_mutate(
    env: *Env,
    encoder: *Encoder,
    record: *RouteRecord,
    field: RouteField,
) Verdict {
    const prng = &env.prng;
    const buf = encoder.buf;
    const len = record.len;
    const query = prng.int_inclusive(u8, record.query_count - 1);
    switch (field) {
        .operation => {
            const value: u16 = switch (prng.int_inclusive(u8, 2)) {
                0 => prng.int(u16),
                1 => @intFromEnum(prng.enum_uniform(App.Operation)),
                2 => @intFromEnum(App.Operation.root),
                else => unreachable,
            };
            std.mem.writeInt(u16, buf[0..2], value, .big);
            // The operation the route result names now (`route_checked`).
            record.operation = value;
            const operation = std.meta.intToEnum(App.Operation, value) catch return .refuse;
            if (operation == .root) return .refuse;
            // No request runs a worker's function, nor a cron's
            // handle.
            if (operation.is_worker()) return .refuse;
            if (App.is_cron(operation)) return .refuse;
            return if (route_operation(value)) .accept else .either;
        },
        .body_len => {
            const actual: u16 = @intCast(record.body_len);
            const value = value_mutate(prng, actual, u16, len - route_body_at);
            std.mem.writeInt(u16, buf[18..20], value, .big);
            if (value == record.body_len) return .accept;
            if (route_body_at + @as(u32, value) > len) return .refuse;
            if (value > App.body_max) return .refuse_kept;
            return .either;
        },
        .query_count => {
            const at = route_body_at + record.body_len;
            buf[at] = value_mutate(prng, record.query_count, u8, 255);
            if (buf[at] == record.query_count) return .accept;
            if (buf[at] > protocol.queries_max) return .refuse;
            return .either;
        },
        .query_mode => {
            const at = record.query_at[query];
            const actual = buf[at];
            buf[at] = value_mutate(prng, actual, u8, 255);
            return if (buf[at] == actual) .accept else .refuse;
        },
        .sql_len => {
            const at = record.query_at[query] + 1;
            const actual = std.mem.readInt(u16, buf[at..][0..2], .big);
            const value = value_mutate(prng, actual, u16, len - @as(u32, @intCast(at)));
            std.mem.writeInt(u16, buf[at..][0..2], value, .big);
            if (value == actual) return .accept;
            if (value == 0 or value > protocol.sql_max) return .refuse;
            return .either;
        },
        .param_count => {
            const at = record.query_at[query] + 1 + 2 + declaration_sql.len;
            buf[at] = value_mutate(prng, buf[at], u8, 255);
            return if (buf[at] == 1) .accept else .either;
        },
        .param_len => {
            const at = record.query_at[query] + 1 + 2 + declaration_sql.len + 1 + 1;
            const actual = std.mem.readInt(u16, buf[at..][0..2], .big);
            const value = value_mutate(prng, actual, u16, len - @as(u32, @intCast(at)));
            std.mem.writeInt(u16, buf[at..][0..2], value, .big);
            return if (value == actual) .accept else .either;
        },
        .key_count => {
            const at = record.key_count_at;
            buf[at] = value_mutate(prng, record.query_count, u8, 255);
            return if (buf[at] == record.query_count) .accept else .refuse;
        },
        .key_len => {
            const at = record.key_at[query];
            buf[at] = value_mutate(prng, buf[at], u8, 255);
            return if (buf[at] == 1) .accept else .either;
        },
        .key_mode => {
            const at = record.key_at[query] + 2;
            const actual = buf[at];
            buf[at] = value_mutate(prng, actual, u8, 255);
            return if (buf[at] == actual) .accept else .refuse;
        },
        .trailing => {
            const count = prng.range_inclusive(u32, 1, 16);
            encoder.letters(prng, count);
            return .refuse;
        },
    }
}
