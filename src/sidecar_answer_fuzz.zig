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
//! or two, read or mutation; a navigation or a call of the browser's
//! engine), for an operation a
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
//! Now and then a request's RESULT is sent as a frame on the process's
//! control socket and not in its slot: whatever it holds, the server
//! ends the connection, and the request ends with nothing applied.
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
const paths = @import("framework/testing/paths.zig");
const assert = std.debug.assert;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;
const fuzz = @import("fuzz_lib.zig");
const protocol = @import("framework/protocol.zig");
const constants = @import("framework/constants.zig");
const shm_process = @import("framework/shm_process.zig");
const auth = @import("framework/auth.zig");
const time_mod = @import("framework/time.zig");
const wal_mod = @import("framework/wal.zig");
const revocations = @import("framework/revocations.zig");
pub const App = @import("app.zig");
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

const fuzz_streams = @import("sidecar_answer_fuzz_streams.zig");
const fuzz_answers = @import("sidecar_answer_fuzz_answers.zig");
const cookie_planned = fuzz_streams.cookie_planned;
const headers_planned = fuzz_streams.headers_planned;
const native_page = fuzz_streams.native_page;
const park_answer = fuzz_streams.park_answer;
const park_of_fd = fuzz_streams.park_of_fd;
const park_release = fuzz_streams.park_release;
const park_start = fuzz_streams.park_start;
const parks_large = fuzz_streams.parks_large;
const parks_release_all = fuzz_streams.parks_release_all;
const pipeline_answer = fuzz_streams.pipeline_answer;
const pipeline_run = fuzz_streams.pipeline_run;
const stream_adopt = fuzz_streams.stream_adopt;
const stream_client_close = fuzz_streams.stream_client_close;
const stream_client_end = fuzz_streams.stream_client_end;
const stream_client_free = fuzz_streams.stream_client_free;
const stream_end_client = fuzz_streams.stream_end_client;
const stream_end_expect = fuzz_streams.stream_end_expect;
const stream_ended = fuzz_streams.stream_ended;
const stream_first_keep = fuzz_streams.stream_first_keep;
const stream_place_check = fuzz_streams.stream_place_check;
const stream_plan_make = fuzz_streams.stream_plan_make;
const stream_rerender_answer = fuzz_streams.stream_rerender_answer;
const stream_response_check = fuzz_streams.stream_response_check;
const stream_response_read = fuzz_streams.stream_response_read;
const stream_room_refused = fuzz_streams.stream_room_refused;
const streams_close_all = fuzz_streams.streams_close_all;
const streams_live_out = fuzz_streams.streams_live_out;
const streams_poll = fuzz_streams.streams_poll;
const streams_visitor_end = fuzz_streams.streams_visitor_end;
const handle_make = fuzz_answers.handle_make;
const handle_valid_only = fuzz_answers.handle_valid_only;
const route_make = fuzz_answers.route_make;
const route_valid_only = fuzz_answers.route_valid_only;
const script_shape = fuzz_answers.script_shape;
const scripts_check = fuzz_answers.scripts_check;

pub const test_key: *const [auth.key_length]u8 = "tiger-web-fuzz-key-0123456789ab!";

/// Comptime: the checksum walks the operations' names.
const registry_checksum = protocol.registry_checksum(App.Operation);

const sidecar_client: usize = 0;
pub const http_client: usize = 1;
/// The worker process: the server gives it the runs, and it answers
/// each with what the run came to (`worker_answer_maybe`).
const worker_client: usize = 2;
/// The clients whose streams are kept open across requests
/// (`StreamClient`): large ones, which hold a stream's first event.
pub const stream_client_first: usize = 3;
pub const stream_clients_count = 5;
/// The clients a request is parked on (`park_start`): small ones that
/// stop reading, so that a large response is never sent and its buffer
/// is held. One more than the large buffers, for a park that finds
/// none.
pub const park_client_first: usize = SimIO.client_small_first;
pub const parks_max = constants.response_large_buffers_max + 1;
/// The client of another tab of a planned stream request's browser,
/// whose sign-out commits while that request's first render runs
/// (`session_aside`): a small one, after the parks'. Ours, as the rest
/// of this file.
const aside_client: usize = park_client_first + parks_max;
const http_listen_fd: SimIO.fd_t = 1;

comptime {
    assert(stream_client_first > worker_client);
    assert(stream_client_first + stream_clients_count <= SimIO.clients_large);
    assert(aside_client < SimIO.max_clients);
    // One more client than a visitor's places: the request a visitor's
    // full places refuse (`stream_room_refused`).
    assert(stream_clients_count > constants.live_streams_per_visitor_max);
}

/// The visitors the kept streams' requests are made by, and the pages
/// of the engine they name: few, so that one visitor fills its places
/// and asks for the key of a stream it holds.
pub const visitors_pool = [_]u128{ 0xa1a1, 0xb2b2 };
/// More pages than streams kept, so that one of a visitor's that holds
/// no stream is always there (`stream_plan_fill`).
pub const pages_pool = [_]u128{ 0x5a01, 0x5a02, 0x5a03, 0x5a04, 0x5a05, 0x5a06 };

comptime {
    assert(pages_pool.len > stream_clients_count);
}
const sidecar_listen_fd: SimIO.fd_t = 2;

/// The most data a RESULT carries: a frame less its tag, id and flag.
pub const answer_max: u32 = Server.handle_answer_max;

/// What one request may take, in ticks, before the server is stuck: a
/// sidecar response timeout, which an answer the server ignores waits
/// out, and as long again for the rest.
pub const request_ticks_max: u32 = 2 * constants.sidecar_response_timeout_ticks + 200;

/// The most bytes of page a response carries, worked out here as the
/// simulation's tests work it out, and checked against the server's
/// own numbers in `main`: a connection's send buffer (65,536) or a large
/// one (131,072), less the full page's header reserve (512).
pub fn page_max(buffer: Buffer) u32 {
    return buffer_size(buffer) - 512;
}

pub const Buffer = enum { connection, large };

pub fn buffer_size(buffer: Buffer) u32 {
    return switch (buffer) {
        .connection => 65_536,
        .large => 131_072,
    };
}

/// The clients a request can be: a navigation, or a call of the
/// browser's engine. Never drawn: the model derives it from the headers
/// the request carries (`client_model`).
pub const RequestForm = enum { page, engine };

/// The headers that say which client a request is, each drawn on its
/// own (`headers_draw`), so that every combination is sent, the
/// contradictory ones too.
pub const Headers = struct {
    /// `Kissly-Request: <page> <order>`: its order may be 0 (a page's
    /// stream, or its reopening: not a call).
    kissly: ?struct { page: u128, order: u32 },
    build: BuildMode,
    /// `Kissly-Stream: 1`, sent with or without `Kissly-Request`
    /// (meaningless without it).
    stream: bool,
    /// `Connection`: not sent, `close` or `keep-alive`.
    connection: ConnectionAsk = .unstated,
};

/// What a request's `Connection` header says, if it has one.
pub const ConnectionAsk = enum { unstated, close, keep_alive };

/// Whether the request asks its connection closed after its answer, as
/// the server must read it, written here from the rule: its
/// `Connection` header when it has one, else its version (HTTP/1.0
/// closes, HTTP/1.1 keeps).
fn close_asked_model(headers: Headers, http_1_0: bool) bool {
    return switch (headers.connection) {
        .close => true,
        .keep_alive => false,
        .unstated => http_1_0,
    };
}

/// `Kissly-Build`: the server's, another (another value, or the
/// server's in capitals, a shape no build has), or none.
const BuildMode = enum { right, wrong, absent };

/// Which client the request is, as the server must decide it, written
/// here from the rule and not with `server_answers.client_of`: with an
/// engine (every server of this binary has one), a request carrying
/// `Kissly-Request` is the engine's, whatever else it says; any other
/// is a navigation.
fn client_model(headers: Headers) RequestForm {
    comptime assert(App.engine_build != 0);
    return if (headers.kissly != null) .engine else .page;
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
/// with its stream's first event, sent from a connection's own buffer,
/// within a stream's event.
pub const AnswerForm = enum { page, engine_event, engine_document, stream_event };

pub fn answer_form_of(form: RequestForm, operation: App.Operation, stream: bool) AnswerForm {
    if (stream) {
        assert(App.is_live(operation));
        assert(form == .engine);
        return .stream_event;
    }
    return switch (form) {
        .page => if (App.engine_page(operation)) .engine_document else .page,
        .engine => .engine_event,
    };
}

/// The forms that keep the list whole: the engine's.
pub fn answer_form_engine(form: AnswerForm) bool {
    return form != .page;
}

/// The engine's limits, worked out here as `page_max` works out a
/// page's, and checked against the server's in `engine_budgets_check`:
/// an event stream's headers with room for a cookie (352); a document's
/// header reserve (512); a stream's event, what a connection's buffer
/// leaves after a stream's headers, its chunk's size line (391) and its
/// CR LF (2).
const engine_event_headers = 352;
const engine_document_headers = 512;
pub const engine_stream_event_max = 65_536 - 391 - 2;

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
pub fn page_budget(form: AnswerForm, buffer: Buffer, live: bool) u32 {
    return switch (form) {
        .stream_event => engine_stream_event_max - engine_event_one_overhead,
        .page => page_max(buffer),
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
/// page's, the engine's event's, and a live page's document (the longest
/// script), not held to a stream's event here.
pub fn sdk_page_max() u32 {
    const document = buffer_size(.large) - engine_document_headers -
        engine_document_one_overhead(true);
    const event = page_budget(.engine_event, .large, false);
    return @min(page_max(.large), @min(event, document));
}

pub const sse = @import("framework/sse.zig");
pub const json_validate = @import("framework/json_validate.zig");
const unmapped_body = "invalid request\n";

/// The write every built answer makes: one row of `login_codes`, whose
/// email is the primary key. `taken` is there from the start, so a
/// write of it fails.
pub const insert_sql = "INSERT INTO login_codes (email, code, expires_at) VALUES (?1, ?2, 1);";
pub const taken_email = "taken";

/// The same row, from a statement of `parameters_max` placeholders: the
/// email, the code, and 253 nulls the statement reads.
pub const insert_sql_parameters_max = sql: {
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
pub const declaration_sql = "SELECT email FROM login_codes WHERE email = ?1";
/// One that finds two rows whatever the database holds, as long.
pub const declaration_sql_two_rows = sql: {
    const sql = "SELECT ?1 AS email UNION ALL SELECT 'two'";
    break :sql sql ++ " " ** (declaration_sql.len - sql.len);
};

/// The operations a sidecar's `route` may name: those of a route, but
/// the one this project gives a native handler.
pub const route_operations = operations: {
    var list: []const App.Operation = &.{};
    for (App.routes) |route| {
        if (route.operation == @import("project").native_operation) continue;
        for (list) |seen| {
            if (seen == route.operation) break;
        } else list = list ++ .{route.operation};
    }
    break :operations list;
};

pub const worker_operations = operations: {
    var list: []const App.Operation = &.{};
    for (std.enums.values(App.Operation)) |operation| {
        if (operation.is_worker()) list = list ++ .{operation};
    }
    break :operations list;
};

/// The operations a route may name whose pages use the engine: a
/// navigation routed to one is answered with the engine's document.
pub const engine_page_operations = operations: {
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

pub fn route_operation(value: u16) bool {
    for (route_operations) |operation| {
        if (@intFromEnum(operation) == value) return true;
    }
    return false;
}

// =====================================================================
// What the generator chooses.
// =====================================================================

/// What the server must do with a RESULT, as its construction says.
pub const Verdict = enum {
    accept,
    /// Refused whole as a protocol violation: not readable, or over a
    /// limit the SDK refuses at the call. The failure page, `.failed`,
    /// and the sidecar's connection is closed.
    refuse,
    /// Refused whole, the sidecar kept: it said it failed, or the answer
    /// is one the SDK does not refuse at the call (writes from a read, a
    /// page over what its answer's form fits, a route body over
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
/// two trips; with the engine's header and `Kissly-Stream`, a stream's
/// request.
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

pub const AnswerMode = enum { valid, mutated, limit, truncated, random, write_fails };

pub const RouteMode = enum { valid, mutated, limit, truncated, random };

pub const HandleLimit = enum {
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
    /// a submitted operation or a cron, which have no browser, and from
    /// a GET, which only reads.
    session_no_browser,
    /// A revoke: refused from a read, as its writes are.
    session_revoke_read,
    /// A page of a few bytes: refused from a submitted operation or a
    /// cron, which have no browser and no render.
    page_no_browser,
    /// A keep byte that is neither 0 nor 1: a violation.
    keep_byte_unknown,
    /// A status the build did not read in the operation's handle,
    /// keeping what it writes: failed, none applied.
    status_unknown,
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

pub const RouteLimit = enum {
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
    /// A query for one row that finds two: read whole, and the request
    /// fails with the sidecar kept.
    rows_two,
};

pub const HandleField = enum {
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

pub const RouteField = enum {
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
    kissly: PRNG.Ratio,
    stream: PRNG.Ratio,
    build: PRNG.EnumWeightsType(BuildMode),
    flag: PRNG.EnumWeightsType(FlagMode),
    /// How often a request's RESULT is sent on the process's control
    /// socket and not in its slot (`result_write_socket`).
    socket: PRNG.Ratio,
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
            .kissly = PRNG.ratio(prng.int_inclusive(u64, 4), 4),
            .stream = PRNG.ratio(prng.int_inclusive(u64, 4), 4),
            .build = fuzz.random_enum_weights(prng, BuildMode),
            .flag = fuzz.random_enum_weights(prng, FlagMode),
            // Kept rare: each one is an answer whose reading goes
            // unchecked, and a process started again.
            .socket = PRNG.ratio(prng.int_inclusive(u64, 2), 100),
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

pub const Encoder = struct {
    buf: []u8,
    len: u32 = 0,

    pub fn int(encoder: *Encoder, comptime T: type, value: T) void {
        std.mem.writeInt(T, encoder.buf[encoder.len..][0..@sizeOf(T)], value, .big);
        encoder.len += @sizeOf(T);
    }

    pub fn bytes(encoder: *Encoder, value: []const u8) void {
        stdx.copy_disjoint(.exact, u8, encoder.buf[encoder.len..][0..value.len], value);
        encoder.len += @intCast(value.len);
    }

    /// `count` letters, which a test can tell apart from any framing.
    pub fn letters(encoder: *Encoder, prng: *PRNG, count: u32) void {
        for (encoder.buf[encoder.len..][0..count]) |*byte| {
            byte.* = 'a' + prng.int_inclusive(u8, 25);
        }
        encoder.len += count;
    }

    pub fn room(encoder: *const Encoder) u32 {
        return @intCast(encoder.buf.len - encoder.len);
    }
};

/// The handle answer a request or a submitted operation is given, as
/// far as its verdict depends on them.
pub const HandleContext = struct {
    operation: App.Operation,
    mutation: bool,
    /// A GET asks for it: it may only read (`get_writes`).
    get: bool = false,
    /// The form of the request's answer; null for a submitted operation
    /// or a cron's run, which have no page.
    form: ?AnswerForm,
    /// The operation's page is live: an engine's document is held to a
    /// stream's event too.
    live: bool = false,
    pool_free: u8,
    /// An operation a worker's run submitted: it dispatches at most
    /// `submitted_dispatches_max`, in the place of the dispatch it
    /// resolves, and is never refused for room.
    submitted: bool,
    /// The dispatches the pending index has room for.
    dispatch_room: u8,
};

/// How a built handle answer is made: valid but for what is named.
pub const HandleShape = struct {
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
    status: StatusShape = .ok,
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
    /// Line breaks among the html items' letters (a short page's: its
    /// budgets are one line's).
    line_breaks: bool = false,
};

/// The status of a built handle answer: `ok`; another the build read in
/// the operation's handle, a refusal (`status_refusal`); or one it did
/// not (`status_other`), refused whole.
pub const StatusShape = enum { ok, refusal, unknown };

/// What is wrong with a built render's list (`HandleLimit`'s cases of
/// items). Each but `script_valid` is a violation.
pub const ItemsFault = enum {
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

    pub fn script(fault: ItemsFault) bool {
        return fault == .script_byte or fault == .script_json or fault == .script_valid;
    }
};

/// The most items a built list holds: one past the limit.
pub const items_built_max = protocol.items_max + 1;

/// The room a list with a fault is kept beside its page: a script item
/// and its header, or the bytes a fault appends.
pub const items_fault_room = 256;

/// A built list as the server must count it: the count byte it carries
/// and the length of its html items joined; for the engine's forms, the
/// bytes its answer takes in its buffer and whether it fits (its buffer,
/// and for a live page's document a stream's event), when it reads.
pub const List = struct {
    count: u8,
    /// The markup of its html items and its placements together.
    page_len: u32,
    /// Whether it places or removes: the engine's document fails it
    /// (`items_unplaceable`).
    placed: bool = false,
    engine_size: usize = 0,
    engine_fits: bool = true,
};

/// The session part of a built handle answer: none, a sign-in (as a
/// user not zero), a sign-out, a revoke of a user of the pool, or a
/// revoke with a sign-in as it; or one the server refuses, a byte that
/// is none of them or one that names user zero.
pub const SessionShape = enum {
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
pub const users_pool = [_]u128{ 0x11, 0x22, 0x33, 0x44 };

const writes_built_max = protocol.writes_max + 1;
const dispatches_built_max = constants.dispatches_per_handle_max + 1;

/// A row a taken answer must leave in the database: its email and code,
/// where they are in the answer.
pub const Row = struct { email_at: u32, email_len: u32, code_at: u32, code_len: u32 };

/// Where the sections of a built handle answer are.
pub const HandleRecord = struct {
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
    session: App.SessionChange = .none,
    /// Each write's SQL length, and each dispatch's name length.
    write_at: [writes_built_max]u32 = undefined,
    dispatch_at: [dispatches_built_max]u32 = undefined,
};

/// Where the sections of a built route result are.
pub const RouteRecord = struct {
    verdict: Verdict,
    len: u32,
    operation: u16,
    body_len: u32,
    query_count: u8,
    /// A query of it, for one row, finds two (`RouteLimit.rows_two`).
    rows_two: bool = false,
    /// It names a write, and no route of the request does
    /// (`route_answer_make`).
    write_unrouted: bool = false,
    /// Each declaration's mode byte, and each key's length byte.
    query_at: [queries_built_max]u32 = undefined,
    key_count_at: u32,
    key_at: [queries_built_max]u32 = undefined,
};

pub const queries_built_max = protocol.queries_max + 1;

pub const route_body_at = 2 + 16 + 2;

pub const RouteShape = struct {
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
    /// The query that is for one row and finds two.
    rows_two_index: ?u8 = null,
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
    /// A write from another site (`Sec-Fetch-Site`, or an `Origin` not
    /// its `Host`'s): refused before anyone is resolved, before the
    /// build is read and before any CALL; the failure page, `.failed`,
    /// or the engine's notice; no cookie; the connection closed.
    cross_site,
    /// Not HTTP the server reads (a malformed `Kissly-Request`, an
    /// engine's header twice): the connection closed with no response.
    invalid,
    /// The operation with a Zig handler: no CALL; its page in the
    /// request's form, or, with no room for its worker's dispatch, the
    /// failure page.
    native,
};

/// A response in a stream's form: its headers, then its first chunk,
/// the first event (`event`), the retry a refused stream request is
/// told (`retry`, then for the engine the terminating chunk), or, to
/// the engine's stream request that is a call (an order not zero) whose
/// handler failed, the failure notice and the terminating chunk
/// (`notice`).
const StreamResponse = enum { none, event, retry, notice };

/// A stream request the driver makes on a stream client, to keep its
/// stream (`stream_plan_make`): its visitor and the page that asks
/// (its key with the visitor and the operation).
pub const StreamPlan = struct {
    client: usize,
    visitor: u128,
    page: u128,
    order: u32,
    /// Its answers drawn as any request's, never valid only: a call
    /// whose handler fails (`stream_plan_call`). Ours: the plans of
    /// `stream_plan_make` keep the default.
    answers_any: bool = false,
};

/// The request in flight, and what its response must be.
pub const Request = struct {
    active: bool = false,
    kind: RequestKind = undefined,
    /// The client it is sent on: the HTTP client, or a stream client
    /// for a planned stream request.
    client: usize = http_client,
    /// A stream request made to keep its stream: kept when it is given
    /// its first event (`stream_adopt`). Its answers are valid, but now
    /// and then.
    plan: ?StreamPlan = null,
    valid_only: bool = false,
    /// Its visitor holds its places, and no stream of its key: refused
    /// for no place, before any CALL (`stream_room_refused`).
    room_refused: bool = false,
    /// HTTP/1.0: answered once, never a stream.
    http_1_0: bool = false,
    /// The engine's stream request over HTTP/1.0: its one answer,
    /// whatever it is, begins with the `retry` that makes the engine a
    /// slow poll (`poll_retry_take`).
    polls: bool = false,
    /// It asks its connection closed after its answer
    /// (`close_asked_model`).
    close_asked: bool = false,
    /// The first chunk of its stream response, with the head: the bytes
    /// the stream client drops when it keeps the stream.
    stream_consumed: u32 = 0,
    /// The list of the first event, when it was sent: what a re-render
    /// of the same page repeats.
    stream_list_len: u32 = 0,
    /// A request of the operation with a Zig handler; it found no room
    /// for its dispatch when it started.
    native: bool = false,
    native_room_none: bool = false,
    /// A kept stream of its key ended while its first event was on its
    /// way (`replace_pending`); its place ended by the server while it
    /// rendered (`stream_place_check`).
    replaced_early: bool = false,
    stream_ended: bool = false,
    /// Its response says the connection closes: the server closes it
    /// once the response is sent (`request_end` waits for it).
    close_expected: bool = false,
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
    session: App.SessionChange = .none,
    /// The user the cookie's session names when the request starts:
    /// its user, or zero when the session is over (the model's).
    user_expected: u128 = 0,
    /// A revoke of the cookie's user committed while the request was
    /// in flight: its identity may have been resolved either side.
    user_ambiguous: bool = false,
    /// The newest cutoff committed when its answer was taken: a
    /// sign-in's cookie is stamped after it.
    stamp_floor_ms: i64 = 0,
    /// The server's clock when its answer was taken.
    answered_ms: i64 = 0,
    /// What `.either_handle` changed when it was taken.
    either_entry_len: u32 = 0,
    either_rows_delta: i64 = 0,
    either_changes_delta: i64 = 0,
};

const Stats = struct {
    /// Failure operations refused and held.
    held: u64 = 0,
    /// Deploys that released held dispatches (`deploy`).
    deploys: u64 = 0,
    requests: u64 = 0,
    results: u64 = 0,
    accepted: u64 = 0,
    refused: u64 = 0,
    failed: u64 = 0,
    unmapped: u64 = 0,
    either_accepted: u64 = 0,
    routes_accepted: u64 = 0,
    /// Route results that named a write no route of the request does.
    writes_unrouted: u64 = 0,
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
    /// Requests whose `Kissly-Request` stated order 0.
    order_zero: u64 = 0,
    /// Streams' first events checked, and stream requests told to ask
    /// again.
    stream_events: u64 = 0,
    stream_retries: u64 = 0,
    /// A stream's re-render CALLs answered; its pages sent (each event
    /// checked), answered the same as the last sent (none sent), and
    /// failed.
    stream_rerenders: u64 = 0,
    rerenders_sent: u64 = 0,
    rerenders_unchanged: u64 = 0,
    /// Re-renders answered with a page that is not the last one sent.
    rerenders_another: u64 = 0,
    rerenders_failed: u64 = 0,
    /// Kept streams: opened, refused for no place, ended by the server
    /// (and of those, replaced by a request of their key, by a session
    /// change or a revoke, after re-renders that failed, after their
    /// lifetime), and heartbeats read.
    streams_kept: u64 = 0,
    streams_room_refused: u64 = 0,
    streams_server_ended: u64 = 0,
    streams_replaced: u64 = 0,
    streams_ended_session: u64 = 0,
    streams_ended_failing: u64 = 0,
    streams_ended_lifetime: u64 = 0,
    /// Kept streams open, with no reason yet the server may end them,
    /// when the run's end lived them out (`live_out`); none when it
    /// did not.
    streams_lived_out: u64 = 0,
    /// Of those, the ones ended by their lifetime.
    streams_lived_out_lifetime: u64 = 0,
    /// Stream requests whose place the server ended while their first
    /// render ran (`stream_place_check`, `session_aside`): told to ask
    /// again; and the sign-outs of another tab that ended them.
    streams_ended_rendering: u64 = 0,
    sessions_aside: u64 = 0,
    /// Requests whose client left while their CALL was out
    /// (`request_abandon`), and of those, stream requests whose first
    /// render ran.
    requests_abandoned: u64 = 0,
    streams_abandoned_rendering: u64 = 0,
    heartbeats: u64 = 0,
    /// The engine's stream requests that are calls, told their failure
    /// with the notice and the terminating chunk.
    stream_notices: u64 = 0,
    /// Requests of HTTP/1.0, writes refused as cross-site, requests the
    /// server could not read, and requests of the operation with a Zig
    /// handler answered with its page.
    http_1_0: u64 = 0,
    polls: u64 = 0,
    /// Documents sent with `Connection: close` because their request
    /// asked it, and those kept.
    documents_closed: u64 = 0,
    documents_kept: u64 = 0,
    cross_site: u64 = 0,
    invalid: u64 = 0,
    native: u64 = 0,
    /// Requests parked holding a large buffer; parked or not, those
    /// refused for no large buffer.
    parked: u64 = 0,
    large_exhausted: u64 = 0,
    /// Batches of requests written at once, and their responses read.
    pipelines: u64 = 0,
    pipelined: u64 = 0,
    /// Those responses by the client its request's headers made it,
    /// and the batches an answer that closes its connection cut short.
    pipelined_page: u64 = 0,
    pipelined_engine: u64 = 0,
    pipelines_cut: u64 = 0,
    unreadables: u64 = 0,
    /// RESULTs sent on the control socket (`result_write_socket`).
    socket_answers: u64 = 0,
    violations: u64 = 0,
    kills: u64 = 0,
    /// A request process gone, not reaped, wrote a RESULT into a slot
    /// held for it; and one was reaped before the server read its close.
    gone_writes: u64 = 0,
    reaped_first: u64 = 0,
    /// Responses whose cookie signs in or out, and those whose cookie
    /// is a new visitor's.
    sessions: u64 = 0,
    new_visitors: u64 = 0,
    /// Revokes committed, and cookies whose session was over (expired,
    /// revoked, ahead of the clock) rewritten to name nobody.
    revokes: u64 = 0,
    sessions_ended: u64 = 0,
};

/// The bytes a kept stream's list is held in: the list of its first
/// event (one item's page within a stream's event, and the headers of
/// every item), or of a re-render's.
pub const stream_list_max = 72 * 1024;

comptime {
    assert(stream_list_max >= 1 + protocol.items_max * protocol.item_header_size +
        engine_stream_event_max);
}

/// A stream the driver keeps open on a stream client after its first
/// event: re-rendered when what its page read is written, its events
/// read and checked, ended by its client or by the server.
pub const StreamClient = struct {
    state: enum { idle, open } = .idle,
    visitor: u128 = 0,
    /// The user its CALLs named: a revoke of it ends the stream.
    user: u128 = 0,
    page: u128 = 0,
    /// The list of the page sent last: the server sends a re-render's
    /// page only when its list is another (`Streams.render_end`).
    last: []u8 = &.{},
    last_len: u32 = 0,
    /// A re-render's page taken and not yet read: its list.
    pending: []u8 = &.{},
    pending_len: ?u32 = null,
    /// The server may end it now, or must have (`end_must_tick` on):
    /// why, for the counters.
    end_may: bool = false,
    end_must: bool = false,
    end_must_tick: u32 = 0,
    end_reason: EndReason = .none,
    /// Its re-renders that failed in a row: at least, and at most (a
    /// render the sidecar's end cut counts, unseen here).
    failures_min: u32 = 0,
    failures_max: u32 = 0,
    /// Every re-render of it fails, until the server ends it.
    doomed: bool = false,
    /// The tick it was kept, and the last its client read bytes.
    kept_tick: u32 = 0,
    active_tick: u32 = 0,
};

pub const EndReason = enum { none, replaced, session, failing, lifetime };

/// A request parked on a small client that does not read
/// (`park_start`): its large response, or its failure page, waits to be
/// sent.
const Park = struct {
    active: bool = false,
    /// Its response holds a large buffer.
    large: bool = false,
};

/// The requests written together on the HTTP client (`pipeline_run`),
/// each answered in turn: the page each must be given.
pub const pipeline_max = 4;
const PipelineEntry = struct {
    /// What its headers decide (`request_modelled`), as a request sent
    /// alone is modelled; then what its CALL carried, and the answer
    /// its CALL was given (`expect` is `.page`).
    request: Request,
    /// The list its CALL was answered with: one html item.
    list: [pipeline_list_max]u8 = undefined,
    list_len: u8 = 0,
};

pub const pipeline_list_max = 1 + protocol.item_header_size + 64;

pub const Pipeline = struct {
    active: bool = false,
    entries: [pipeline_max]PipelineEntry = undefined,
    count: u8 = 0,
    /// The responses read, in the order the requests were written.
    read: u8 = 0,
};

pub const Env = struct {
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
    holders: [Server.pipeline_slots_max]shm_process.Holder,
    /// The process's own copies of its CALLs, one per slot: what a CALL
    /// read in `call_read` is answered from later (`call.args`).
    call_bufs: [Server.pipeline_slots_max][protocol.frame_max]u8,
    /// The simulated worker process's id: a new one each time it starts.
    worker_process: u64,
    /// What it keeps of each worker slot (rule H): new with each process.
    worker_holders: [constants.in_flight_workers_max]shm_process.Holder,
    /// The handlers' fingerprint the sidecar process states in READY: a
    /// new one stands for a deploy, which releases the dispatches held
    /// (`deploy`).
    handlers_fingerprint: u128,

    answer: []u8,
    saved: []u8,
    entry: []u8,
    /// The response the model expects: the size of a response.
    expected_buf: []u8,
    /// The page an `either` answer taken gives: its html items joined.
    page_buf: []u8,
    request: Request,
    streams: [stream_clients_count]StreamClient,
    /// The streams' lists (`StreamClient.last`, `.pending`), and a
    /// re-render's answer.
    stream_lists: []u8,
    stream_answer: []u8,
    parks: [parks_max]Park,
    pipeline: Pipeline,
    /// The model of `tiger_web_revoked` for the pool's users (zero for
    /// none), from the log entries the revokes made, and the newest
    /// cutoff of any user.
    revoked_ms: [users_pool.len]i64,
    cutoff_newest_ms: i64,
    email_next: u32,
    post_next: u32,
    stats: Stats,
    /// The run's end keeps a stream to live it out (`live_out`): no
    /// other tab signs its visitor out.
    living_out: bool,

    dir_buf: [paths.path_max]u8,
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
    const ticks_requests = env.server.tick_count;
    if (events_max >= 10_000 or env.prng.chance(live_out_ratio)) live_out(env);
    streams_close_all(env);
    parks_release_all(env);
    drain(env);

    stats_log(env, ticks_requests);
    coverage_check(env, events_max);
}

/// How often a run's end keeps its streams until the server ends them,
/// at their lifetime's end at the latest (`streams_live_out`), so that
/// the end by lifetime is reached; otherwise the driver ends them
/// itself. A lifetime is 48,000 to 72,000 ticks (ten minutes, spread by
/// a fifth), longer than a run's requests take (34,000 ticks on average
/// at 2,000 events, 87,000 at 5,000), and those ticks cost: a run that
/// lives a stream out took 3.8 s on average at 2,000 events against 2.3
/// s (MEASURED, seeds 1 to 200). So one run in 8 pays it, and every run
/// of 10,000 events and more.
const live_out_ratio = PRNG.ratio(1, 8);

/// The run's end lives a stream out (`streams_live_out`): one kept with
/// no user and no reason yet for the server to end it. Then only its
/// lifetime ends it: no request changes its session, and a revoke ends
/// only a user's streams. Its client ends every other stream first,
/// and planned stream requests are made until one such is kept,
/// `live_out_keep_tries` at most. None fails its re-renders on purpose
/// from now on.
fn live_out(env: *Env) void {
    assert(!env.request.active);
    assert(!env.living_out);
    env.living_out = true;
    for (0..live_out_keep_tries) |_| {
        if (streams_lifetime_only(env)) break;
        // A first render past its time limit paused the operation
        // (`live_pause_*`): every stream request of it is refused until
        // the pause ends.
        const operation = @intFromEnum(live_route_operation);
        ticks_run(env, env.server.live.streams.pause_ticks(operation));
        const plan = stream_plan_make(env);
        sidecar_ensure(env);
        request_start(env, plan);
        request_finish(env);
    }
    _ = streams_lifetime_only(env);
    var lived_out: u64 = 0;
    for (&env.streams) |*stream| {
        if (stream.state != .open) continue;
        assert(stream.user == 0);
        lived_out += 1;
        stream.doomed = false;
    }
    const lifetime_before = env.stats.streams_ended_lifetime;
    const failing_before = env.stats.streams_ended_failing;
    streams_live_out(env);
    // Each ended by its lifetime, or after re-renders that failed in a
    // row: renders cut by a sidecar that went (a cron's answer that
    // broke the protocol), not seen here (MEASURED: 1 run of 29 that
    // lived a stream out ended it so, at 2,000 events, before
    // `streams_lifetime_only` kept only streams of no user; none of 53
    // since, at 2,000 and 5,000).
    const lifetime = env.stats.streams_ended_lifetime - lifetime_before;
    const failing = env.stats.streams_ended_failing - failing_before;
    assert(lifetime + failing == lived_out);
    env.stats.streams_lived_out = lived_out;
    env.stats.streams_lived_out_lifetime = lifetime;
}

/// Every kept stream but those of no user that the server has no reason
/// yet to end is ended by its client. True when one is left.
fn streams_lifetime_only(env: *Env) bool {
    var kept = false;
    for (&env.streams, 0..) |*stream, index| {
        if (stream.state != .open) continue;
        if (stream.user == 0 and !stream.end_may and !stream.end_must) {
            kept = true;
        } else {
            stream_end_client(env, index);
        }
    }
    return kept;
}

/// `ticks` ticks, everything answered as a step does, but with no
/// request.
fn ticks_run(env: *Env, ticks: u32) void {
    assert(!env.request.active);
    for (0..ticks) |_| {
        tick(env);
        sidecar_ensure(env);
        worker_ensure(env);
        calls_answer(env);
        worker_answer_maybe(env);
        streams_poll(env);
    }
}

/// A planned request's stream is kept with no user about 3 times in 8
/// (its cookie names no user 1 time in 2, its answers are valid 3 times
/// in 4): 16 tries keep none about once in 2,000 runs that live out.
const live_out_keep_tries = 16;

fn stats_log(env: *const Env, ticks_requests: u32) void {
    log.info("sidecar answer fuzz: requests={d} results={d} accepted={d} refused={d} " ++
        "failed={d} unmapped={d} either_accepted={d} routes_accepted={d} " ++
        "submitted={d} submitted_accepted={d} crons={d} crons_accepted={d} " ++
        "pages_large={d} engine_events={d} engine_documents={d} out_of_date={d} " ++
        "unreadables={d} violations={d} kills={d} gone_writes={d} reaped_first={d} " ++
        "sessions={d} " ++
        "new_visitors={d} revokes={d} sessions_ended={d} runs_none={d} runs_named={d} " ++
        "runs_threw={d} runs_stopped={d} worker_kills={d} held={d} deploys={d}", .{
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
        env.stats.unreadables,
        env.stats.violations,
        env.stats.kills,
        env.stats.gone_writes,
        env.stats.reaped_first,
        env.stats.sessions,
        env.stats.new_visitors,
        env.stats.revokes,
        env.stats.sessions_ended,
        env.stats.runs_none,
        env.stats.runs_named,
        env.stats.runs_threw,
        env.stats.runs_stopped,
        env.stats.worker_kills,
        env.stats.held,
        env.stats.deploys,
    });
    log.info("sidecar answer fuzz: clients: order_zero={d} stream_events={d} " ++
        "stream_retries={d} stream_rerenders={d} socket_answers={d} " ++
        "writes_unrouted={d}", .{
        env.stats.order_zero,
        env.stats.stream_events,
        env.stats.stream_retries,
        env.stats.stream_rerenders,
        env.stats.socket_answers,
        env.stats.writes_unrouted,
    });
    log.info("sidecar answer fuzz: kept: rerenders_sent={d} rerenders_unchanged={d} " ++
        "rerenders_failed={d} streams_kept={d} streams_room_refused={d} " ++
        "streams_server_ended={d} streams_replaced={d} streams_ended_session={d} " ++
        "streams_ended_failing={d} streams_ended_lifetime={d} heartbeats={d} " ++
        "stream_notices={d} http_1_0={d} cross_site={d} invalid={d} native={d} " ++
        "parked={d} large_exhausted={d} pipelines={d} pipelined={d} " ++
        "documents_closed={d} documents_kept={d} polls={d} pipelined_page={d} " ++
        "pipelined_engine={d} pipelines_cut={d}", .{
        env.stats.rerenders_sent,
        env.stats.rerenders_unchanged,
        env.stats.rerenders_failed,
        env.stats.streams_kept,
        env.stats.streams_room_refused,
        env.stats.streams_server_ended,
        env.stats.streams_replaced,
        env.stats.streams_ended_session,
        env.stats.streams_ended_failing,
        env.stats.streams_ended_lifetime,
        env.stats.heartbeats,
        env.stats.stream_notices,
        env.stats.http_1_0,
        env.stats.cross_site,
        env.stats.invalid,
        env.stats.native,
        env.stats.parked,
        env.stats.large_exhausted,
        env.stats.pipelines,
        env.stats.pipelined,
        env.stats.documents_closed,
        env.stats.documents_kept,
        env.stats.polls,
        env.stats.pipelined_page,
        env.stats.pipelined_engine,
        env.stats.pipelines_cut,
    });
    log.info("sidecar answer fuzz: left: ticks={d} ticks_requests={d} " ++
        "rerenders_another={d} streams_lived_out={d} streams_lived_out_lifetime={d} " ++
        "streams_ended_rendering={d} " ++
        "sessions_aside={d} requests_abandoned={d} streams_abandoned_rendering={d}", .{
        env.server.tick_count,
        ticks_requests,
        env.stats.rerenders_another,
        env.stats.streams_lived_out,
        env.stats.streams_lived_out_lifetime,
        env.stats.streams_ended_rendering,
        env.stats.sessions_aside,
        env.stats.requests_abandoned,
        env.stats.streams_abandoned_rendering,
    });
}

/// The run reached each of the server's paths it is for. The first
/// asserts hold in any run. The rest were measured over seeds 1 to 200
/// at 2,000 events (the default, which CFO runs) and at 5,000 (smoke),
/// 2026-12-25: each count's least over those seeds, at each size, is
/// beside it. A run shorter than the size an assert was measured at is
/// not held to it.
fn coverage_check(env: *const Env, events_max: usize) void {
    assert(env.stats.results >= events_max);
    // By construction: a run's first re-render repeats the page sent
    // last, and the next ones are another until one is sent
    // (`rerender_handle_answer`).
    if (env.stats.rerenders_another > 0) assert(env.stats.rerenders_unchanged > 0);
    // Each sign-out of another tab ended the place of the request whose
    // first render ran (`session_aside`); a revoke may end others.
    assert(env.stats.streams_ended_rendering >= env.stats.sessions_aside);
    // `live_out` holds each stream it lived out to an end by its
    // lifetime or by failing; by its lifetime in 26 of the 27 runs of
    // 200 that lived one out at 2,000 events, and in all 31 at 5,000.
    assert(env.stats.streams_lived_out_lifetime <= env.stats.streams_lived_out);
    if (events_max >= 500) {
        // The run reached both halves of the property.
        assert(env.stats.accepted > 0);
        assert(env.stats.refused > 0);
    }
    if (events_max >= coverage_events_min) {
        coverage_streams_check(env);
        coverage_requests_check(env);
    }
}

/// The events from which a run is held to the paths it reaches: the
/// default. No seed was measured below it.
const coverage_events_min = 2_000;

fn coverage_streams_check(env: *const Env) void {
    // A seed with 8 pages that were another sent one (124 seeds of 200
    // at 2,000 events, 155 at 5,000); in some seeds no write touches a
    // table a kept stream read, and few re-renders are drawn.
    if (env.stats.rerenders_another >= 8) assert(env.stats.rerenders_sent > 0);
    assert(env.stats.streams_room_refused > 0); // Least 3 at 2,000, 12 at 5,000.
    assert(env.stats.streams_replaced > 0); // 12, 50.
    assert(env.stats.streams_server_ended > 0); // 21, 83.
    assert(env.stats.stream_events > 0); // 46, 135.
    // `stream_plan_call` makes the engine's calls whose handler fails.
    assert(env.stats.stream_notices > 0); // 7, 19.
    // A request's client left while its CALL was out
    // (`request_abandon`), and a stream's place ended while its first
    // render ran (`session_aside`).
    assert(env.stats.requests_abandoned > 0); // 4, 17.
    assert(env.stats.sessions_aside > 0); // 3, 17.
    // Not asserted: a stream request whose client left while its first
    // render ran (`streams_abandoned_rendering`), in 186 seeds of 200 at
    // 2,000 events and 199 at 5,000.
}

fn coverage_requests_check(env: *const Env) void {
    assert(env.stats.engine_events > 0); // Least 7 at 2,000, 19 at 5,000.
    assert(env.stats.out_of_date > 0); // 15, 40.
    assert(env.stats.http_1_0 > 0); // 39, 110.
    assert(env.stats.cross_site > 0); // 4, 19.
    assert(env.stats.native > 0); // 6, 14.
    assert(env.stats.invalid > 0); // 19, 55.
    assert(env.stats.parked > 0); // 10, 34.
    assert(env.stats.pipelined > 0); // 96, 257.
    assert(env.stats.pipelines_cut > 0); // 38, 117.
    assert(env.stats.pipelined_engine > 0); // 7, 17.
    // Where a seed's weights send documents (130 seeds of 200 sent 64 or
    // more at 2,000 events, 156 at 5,000; some send only the engine's
    // requests): both ways, and written together.
    if (env.stats.documents_closed + env.stats.documents_kept >= 64) {
        assert(env.stats.documents_closed > 0);
        assert(env.stats.documents_kept > 0);
        assert(env.stats.pipelined_page > 0);
    }
}

const FuzzArgs = fuzz.FuzzArgs;

fn comptime_check_budgets() void {
    // The budgets worked out here are the server's.
    assert(http_response.page_max(.connection) == page_max(.connection));
    assert(http_response.page_max(.large) == page_max(.large));
    assert(sdk_page_max() == http_response.answer_page_max);
    assert(engine_event_headers == sse.headers_max);
    assert(engine_document_headers == http_response.header_reserve);
    assert(engine_stream_event_max == http_response.stream_event_max);
    assert(page_budget(.stream_event, .connection, true) == http_response.stream_page_max);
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
    const budget = page_budget(.stream_event, .connection, true);
    for ([_]u32{ budget, budget + 1 }) |len| {
        const items = [_]ModelItem{.{ .kind = .html, .bytes = letters[0..len] }};
        const kissly_items = [_]kissly.Item{.{ .kind = .html, .bytes = letters[0..len] }};
        const sizes = engine_sizes(.stream_event, true, &items);
        assert(sizes.event == kissly.event_size(&kissly_items));
        const fits = http_response.stream_event_fits(&kissly_items);
        assert(fits == (sizes.event <= engine_stream_event_max));
        assert(fits == (len == budget));
    }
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
    env.living_out = false;
    env.process = 0x5100;
    env.handlers_fingerprint = 0;
    env.holders = @splat(.{});
    env.worker_process = 0x7100;
    env.worker_holders = @splat(.{});

    env.answer = try allocator.alloc(u8, answer_max);
    errdefer allocator.free(env.answer);
    env.saved = try allocator.alloc(u8, answer_max);
    errdefer allocator.free(env.saved);
    env.entry = try allocator.alloc(u8, @sizeOf(wal_mod.EntryHeader) + wal_mod.body_max);
    errdefer allocator.free(env.entry);
    env.expected_buf = try allocator.alloc(u8, 131_072);
    errdefer allocator.free(env.expected_buf);
    env.page_buf = try allocator.alloc(u8, answer_max);
    errdefer allocator.free(env.page_buf);
    env.stream_lists = try allocator.alloc(u8, 2 * stream_clients_count * stream_list_max);
    errdefer allocator.free(env.stream_lists);
    env.stream_answer = try allocator.alloc(u8, stream_list_max + 64);
    errdefer allocator.free(env.stream_answer);
    for (&env.streams, 0..) |*stream, index| {
        const lists = env.stream_lists[2 * index * stream_list_max ..][0 .. 2 * stream_list_max];
        stream.* = .{ .last = lists[0..stream_list_max], .pending = lists[stream_list_max..] };
    }
    env.parks = @splat(.{});
    env.pipeline = .{};

    const dir = paths.temporary_seeded(&env.dir_buf, "sidecar_answer_fuzz", seed, "");
    env.dir_len = dir.len;
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    const wal_path = try std.fmt.bufPrintZ(&env.wal_path_buf, "{s}/app.db.wal", .{dir});

    env.storage = try Storage.init(":memory:");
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
    // The fuzzer is the server's owner: it tells the server of each
    // process it starts (`supervised_tell`), and the server pairs no
    // other, and asks each kill by its id.
    Server.Processes.supervised_enable(&env.server);
    client_connect(env);
}

/// The places of the fuzzer's two processes among those it tells the
/// server of, as a supervisor's.
const place_requests: u8 = 0;
const place_worker: u8 = 1;

/// Tell the server that the process `process` of `role` was started in
/// `place`, the one before it there reaped, its group the one the
/// kernel gives for `client`'s connection (`SimIO.client_peer_group`).
fn supervised_tell(
    env: *Env,
    place: u8,
    process: u64,
    role: protocol.ProcessRole,
    client: usize,
) void {
    if (env.server.supervised.places[place] != null) {
        Server.Processes.supervised_reaped(&env.server, place);
    }
    Server.Processes.supervised_started(&env.server, place, .{
        .id = process,
        .role = role,
        .group = env.io.client_peer_group(client),
    });
}

fn env_deinit(env: *Env) void {
    for (0..stream_clients_count) |index| {
        const client = stream_client_first + index;
        if (env.io.clients[client].connected) env.io.disconnect_client(client);
    }
    for (0..parks_max) |index| {
        const client = park_client_first + index;
        if (env.io.clients[client].connected) env.io.disconnect_client(client);
    }
    if (env.io.clients[aside_client].connected) env.io.disconnect_client(aside_client);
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
    env.allocator.free(env.stream_answer);
    env.allocator.free(env.stream_lists);
    env.allocator.free(env.page_buf);
    env.allocator.free(env.expected_buf);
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

pub fn tick(env: *Env) void {
    env.server.tick();
    _ = kills_take(env);
    env.io.run_for_ns(constants.tick_ms * std.time.ns_per_ms);
    _ = kills_take(env);
}

/// Take the kills the server asked for, as main.zig does after each
/// call into the server, by the id of each process:
/// of the request process, for an answer that broke the protocol; or
/// of the worker process, for a stopped run it did not say it was free
/// of within the grace, or after a run that did not end cleanly (it
/// threw, or was stopped), which replaces it (`worker_ensure` starts
/// another); or of a worker process whose connection closed with no
/// word of the server's, which the fuzzer closed itself, at its end:
/// gone already (`Server.Processes.sidecar_process_closed`).
/// True when the request process's was one.
pub fn kills_take(env: *Env) bool {
    var killed = false;
    for (0..2 + 1) |_| {
        const process = env.server.sidecar_kill_take() orelse return killed;
        const worker = &env.io.clients[worker_client];
        if (process == env.worker_process) {
            if (worker.connected) {
                env.io.disconnect_client(worker_client);
                env.stats.worker_kills += 1;
            }
            continue;
        }
        assert(process == env.process);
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

pub fn client_connect(env: *Env) void {
    client_connect_index(env, http_client);
}

pub fn client_connect_index(env: *Env, client: usize) void {
    env.io.connect_client(client, http_listen_fd);
    for (0..request_ticks_max) |_| {
        tick(env);
        if (env.io.clients[client].accepted) return;
    }
    @panic("sidecar answer fuzz: the client's connection was not accepted");
}

/// The client goes, and once the server has let go of its connection
/// (and the stream's place with it), the driver goes on. Answering what
/// comes meanwhile, as a step does.
pub fn client_close_wait(env: *Env, client: usize) void {
    if (env.io.clients[client].connected) env.io.disconnect_client(client);
    for (0..request_ticks_max) |_| {
        if (client_connection(env, client) == null) return;
        tick(env);
        sidecar_ensure(env);
        worker_ensure(env);
        calls_answer(env);
    }
    @panic("sidecar answer fuzz: a client's connection did not close");
}

/// A sidecar process connects and says READY. A new process each time:
/// it has seen no CALL.
fn sidecar_connect(env: *Env) void {
    assert(!env.server.sidecar_any_ready());
    env.process += 0x1_0000;
    env.holders = @splat(.{});
    // The process before went: a re-render in flight on it was cut,
    // which counts as a failure of its stream, unseen here.
    for (&env.streams) |*stream| {
        if (stream.state == .open) stream.failures_max += 1;
    }
    env.io.connect_client(sidecar_client, sidecar_listen_fd);
    for (0..request_ticks_max) |_| {
        tick(env);
        if (env.io.clients[sidecar_client].accepted) break;
    } else @panic("sidecar answer fuzz: the sidecar's connection was not accepted");
    supervised_tell(env, place_requests, env.process, .requests, sidecar_client);

    var ready: [protocol.ready_frame_size]u8 = undefined;
    protocol.build_ready_frame(
        &ready,
        registry_checksum,
        env.process,
        env.handlers_fingerprint,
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
/// and another starts. Gone is not dead: before it ends it may write
/// into the slots held for it, and nothing of that is read; and its
/// supervisor may reap it before the server reads its close, or after
/// (at the next start, `supervised_tell`). Either way a slot held for it
/// is free from its reap on.
pub fn sidecar_ensure(env: *Env) void {
    if (env.server.sidecar_any_ready()) return;
    if (env.prng.boolean()) gone_writes(env);
    const reaped_first = env.prng.boolean() and
        env.server.supervised.places[place_requests] != null;
    if (reaped_first) {
        Server.Processes.supervised_reaped(&env.server, place_requests);
        env.stats.reaped_first += 1;
        // The reap is the proof: nothing is held for it, and what it
        // still has out is free at its release.
        for (env.server.shm_bus.owners, 0..) |owner, index| {
            if (owner != env.process) continue;
            assert(env.server.shm_bus.call_outstanding[index]);
            assert(env.server.shm_bus.owner_states[index] == .ended);
        }
    }
    if (env.io.clients[sidecar_client].connected) env.io.disconnect_client(sidecar_client);
    for (0..request_ticks_max) |_| {
        if (connection_closed(env, sidecar_client)) break;
        tick(env);
    } else @panic("sidecar answer fuzz: the sidecar's connection did not close");
    if (reaped_first) {
        for (env.server.shm_bus.owners) |owner| assert(owner != env.process);
    }
    sidecar_connect(env);
}

/// The request process that is gone, and not reaped, writes a RESULT
/// into each slot held for it (or whose CALL is out to it still), as a
/// process that runs on would: whole, its checksum right, so that only
/// the server's word that the process is gone keeps it from being read.
/// It is not read: the slot stays as it was, its answer not looked at.
fn gone_writes(env: *Env) void {
    const bus = &env.server.shm_bus;
    const region = bus.region.?;
    for (bus.owners, bus.owner_states, 0..) |owner, state, index| {
        if (owner != env.process or state != .gone) continue;
        // A slot held after a broken answer is free in shared memory:
        // there is no assignment of the process's to finish.
        const assignment = bus.assignments[index];
        if (assignment == 0) continue;
        const slot = &region.slots[index];
        // It finishes its assignment, as a process that runs on would.
        if (@atomicLoad(u64, &slot.header.done, .seq_cst) == assignment) continue;
        const answer = "\x01gone-process";
        stdx.copy_disjoint(.exact, u8, slot.response[0..answer.len], answer);
        shm_process.call_answer(slot, assignment, env.process, answer.len);
        tick(env);
        assert(bus.owners[index] == env.process);
        assert(bus.owner_states[index] == .gone);
        assert(bus.assignments[index] == assignment);
        env.stats.gone_writes += 1;
    }
}

/// The worker process connects and says READY, as a worker: the server
/// gives it runs and never a request. A new process each time.
fn worker_connect(env: *Env) void {
    assert(!env.io.clients[worker_client].connected);
    env.worker_process += 0x1_0000;
    env.worker_holders = @splat(.{});
    env.io.connect_client(worker_client, sidecar_listen_fd);
    for (0..request_ticks_max) |_| {
        tick(env);
        if (env.io.clients[worker_client].accepted) break;
    } else @panic("sidecar answer fuzz: the worker's connection was not accepted");
    supervised_tell(env, place_worker, env.worker_process, .worker, worker_client);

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
pub fn worker_ensure(env: *Env) void {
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
    if (!env.request.active) {
        scenario_run(env);
        sidecar_ensure(env);
        if (!env.request.active) request_start(env, null);
    }
    tick(env);
    sidecar_ensure(env);
    worker_ensure(env);
    calls_answer(env);
    worker_answer_maybe(env);
    request_poll(env);
    streams_poll(env);
}

/// Between requests, now and then, at a rate no seed's weights change:
/// a stream request whose stream is kept, a kept stream its client
/// ends, a request parked or let go, or requests written together.
fn scenario_run(env: *Env) void {
    const prng = &env.prng;
    if (!prng.chance(PRNG.ratio(1, 4))) return;
    switch (prng.int_inclusive(u8, 13)) {
        0...6 => |choice| {
            const plan = switch (choice) {
                0 => stream_plan_call(env),
                1 => return stream_fill_run(env),
                2 => stream_plan_replace(env) orelse stream_plan_make(env),
                else => stream_plan_make(env),
            };
            sidecar_ensure(env);
            request_start(env, plan);
        },
        7 => stream_client_end(env),
        8 => park_start(env),
        9 => park_release(env),
        10...13 => pipeline_run(env),
        else => unreachable,
    }
}

/// A stream request of the engine that is a call (an order not zero),
/// its answers drawn as any request's: a failure is told with the
/// engine's notice (rule 3). The plans of `stream_plan_make` are calls
/// 1 in 8 and answered validly 3 in 4, so that the notice was missed
/// by 3 seeds of 200 at 2,000 events (MEASURED).
fn stream_plan_call(env: *Env) StreamPlan {
    var plan = stream_plan_make(env);
    plan.order = env.prng.range_inclusive(u32, 1, std.math.maxInt(u32));
    plan.answers_any = true;
    return plan;
}

/// The stream request with the key of a kept stream (its visitor and
/// page), if one is open: given its first
/// event, it replaces that stream (rule 2). `stream_plan_make` asks
/// for a held key 1 time in 4 at most, and the fills and sign-outs
/// end streams: replacement was missed by 4 seeds of 200 at 2,000
/// events (MEASURED).
fn stream_plan_replace(env: *Env) ?StreamPlan {
    const first = env.prng.index(&env.streams);
    for (0..stream_clients_count) |offset| {
        const stream = &env.streams[(first + offset) % stream_clients_count];
        if (stream.state != .open) continue;
        const visitor = stream.visitor;
        const page = stream.page;
        // Freeing a client ends another visitor's stream, or none.
        return .{
            .client = stream_client_free(env, visitor),
            .visitor = visitor,
            .page = page,
            .order = 0,
        };
    }
    return null;
}

/// Stream requests of one visitor, each run to its end, until
/// one is refused for no place: its places filled, then one more
/// (`stream_plan_fill`). At most `stream_fill_requests_max`, which a
/// request not kept (its answer not valid, its cookie across a session
/// change) may use up.
fn stream_fill_run(env: *Env) void {
    assert(!env.request.active);
    for (0..stream_fill_requests_max) |_| {
        const plan = stream_plan_fill(env);
        sidecar_ensure(env);
        request_start(env, plan);
        const refused = env.request.room_refused;
        request_finish(env);
        if (refused) return;
    }
}

/// A visitor's places and the one more, twice over.
const stream_fill_requests_max = 2 * (constants.live_streams_per_visitor_max + 1);

/// A stream request of the visitor that holds most kept streams the
/// server has no reason to end, by a page that holds none: it fills
/// that visitor's places, and once they are full is refused for no
/// place (`stream_room_refused`). `stream_plan_make` asks mostly for
/// the fullest visitor's too, but as often with the key of a stream it
/// holds, which replaces it and does not fill: the refusal
/// was missed by 5 seeds of 200 at 2,000 events (MEASURED).
fn stream_plan_fill(env: *Env) StreamPlan {
    var certain: [visitors_pool.len]u32 = @splat(0);
    for (&env.streams) |*stream| {
        if (stream.state != .open or stream.end_may or stream.end_must) continue;
        const index = std.mem.indexOfScalar(u128, &visitors_pool, stream.visitor).?;
        certain[index] += 1;
    }
    const visitor = visitors_pool[std.mem.indexOfMax(u32, &certain)];
    assert(certain[std.mem.indexOfMax(u32, &certain)] <= constants.live_streams_per_visitor_max);
    // Freeing a client ends another visitor's stream when one is open,
    // never one of this visitor's while it holds fewer than all.
    const client = stream_client_free(env, visitor);
    const page = for (pages_pool) |page| {
        const held = for (&env.streams) |*stream| {
            if (stream.state != .open or stream.visitor != visitor) continue;
            if (stream.page == page) break true;
        } else false;
        if (!held) break page;
    } else unreachable;
    return .{ .client = client, .visitor = visitor, .page = page, .order = 0 };
}

pub fn calls_answer(env: *Env) void {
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
pub fn request_poll(env: *Env) void {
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
    if (env.request.expect == .invalid) {
        // Closed, and nothing sent: no response, no CALL.
        const client = &env.io.clients[env.request.client];
        if (!client.server_closed) return;
        assert(client.recv_len == 0);
        assert(env.request.context == null);
        env.stats.invalid += 1;
        return request_end(env);
    }
    const response = response_complete(env) orelse return;
    response_check(env, response);
    request_end(env);
}

/// What a request's headers and version decide, whatever its route and
/// however it is sent, alone or written with others (`pipeline_run`):
/// which client it is, the order of dispatch it states, whether it asks
/// its connection closed, and the answers given before any CALL (the
/// Zig handler's, which has none; a call of another build, or of none,
/// told so whatever else it says).
pub fn request_modelled(headers: Headers, http_1_0: bool, native: bool) Request {
    var request: Request = .{
        .form = client_model(headers),
        .dispatch = dispatch_model(headers),
        .http_1_0 = http_1_0,
        .native = native,
        .close_asked = close_asked_model(headers, http_1_0),
        .polls = http_1_0 and headers.kissly != null and headers.stream,
    };
    if (native) request.expect = .native;
    if (headers.kissly != null and headers.build != .right) request.expect = .out_of_date;
    return request;
}

/// Start a request: drawn, or the stream request `plan` names. Besides
/// its kind and its headers, at rates no seed's weights change: HTTP/1.0,
/// the operation with a Zig handler, a write's headers of another site
/// (or of its own), and a malformed `Kissly-Request`.
fn request_start(env: *Env, plan: ?StreamPlan) void {
    const prng = &env.prng;
    const kind = if (plan != null)
        RequestKind.live_read
    else
        prng.enum_weighted(RequestKind, env.weights.request);
    const headers = if (plan) |planned| headers_planned(planned) else headers_draw(env);
    const form = client_model(headers);
    const valid_only = if (plan) |planned|
        !planned.answers_any and prng.chance(PRNG.ratio(3, 4))
    else
        false;
    const http_1_0 = plan == null and prng.chance(PRNG.ratio(1, 24));
    const native = plan == null and prng.chance(PRNG.ratio(1, 24));
    env.request = request_modelled(headers, http_1_0, native);
    const request = &env.request;
    request.active = true;
    request.kind = kind;
    request.client = if (plan) |planned| planned.client else http_client;
    request.plan = plan;
    request.valid_only = valid_only;
    const malformed = plan == null and prng.chance(PRNG.ratio(1, 40));
    const write = request.native or kind == .one_trip_mutation or kind == .two_trip;
    const site = site_draw(prng, write);
    // In the order the server reads them: the request (`.invalid`), the
    // write's site, the build, the route.
    if (request.native) request.native_room_none = dispatch_room(env) == 0;
    if (write and site == .cross) request.expect = .cross_site;
    if (malformed) request.expect = .invalid;
    request.stream = !request.native and !request.http_1_0 and !malformed and
        stream_model(kind, headers, form);
    if (plan) |planned| {
        assert(request.stream);
        request.room_refused = stream_room_refused(env, planned);
    }
    if (headers.kissly) |stated| {
        if (stated.order == 0) env.stats.order_zero += 1;
    }
    env.stats.requests += 1;
    if (plan) |planned| cookie_planned(env, planned.visitor) else cookie_choose(env);

    var headers_buf: [256]u8 = undefined;
    var extra_buf: [256]u8 = undefined;
    const parts = [_][]const u8{
        headers_write(headers, &headers_buf),
        headers_extra_write(prng, site, malformed, headers, &extra_buf),
    };
    var path_buf: [64]u8 = undefined;
    var body_buf: [128]u8 = undefined;
    if (request.native) {
        const path = std.fmt.bufPrint(&path_buf, "/orders/{x:0>32}/cancel", .{
            prng.int(u128) | 1,
        }) catch unreachable;
        return request_write(env, "POST", path, "", &parts);
    }
    switch (kind) {
        .one_trip_mutation => {
            env.post_next += 1;
            const body = std.fmt.bufPrint(
                &body_buf,
                "{{\"id\":\"{x:0>32}\",\"name\":\"Widget\",\"price_cents\":100}}",
                .{@as(u128, env.post_next)},
            ) catch unreachable;
            request_write(env, "POST", "/products", body, &parts);
        },
        // `list_collections`: the server runs its query, one trip.
        .one_trip_read => request_write(env, "GET", "/collections", null, &parts),
        .two_trip => request_write(env, "POST", "/orders", "{}", &parts),
        .live_read => {
            const path = std.fmt.bufPrint(&path_buf, live_route_path ++ "{x:0>32}", .{
                prng.int(u128) | 1,
            }) catch unreachable;
            request_write(env, "GET", path, null, &parts);
        },
    }
}

/// The request's bytes, as a browser writes them, on its client: the
/// request line (HTTP/1.0 or 1.1), the cookie, the headers, a body's
/// length and the body.
fn request_write(
    env: *Env,
    method: []const u8,
    path: []const u8,
    body: ?[]const u8,
    parts: []const []const u8,
) void {
    const request = &env.request;
    const client = &env.io.clients[request.client];
    if (!client.connected or client.server_closed) {
        // A stream client's connection the server let go of, or its
        // own: a new one.
        assert(request.client != http_client);
        client_close_wait(env, request.client);
        client_connect_index(env, request.client);
    }
    assert(client.recv_len == 0);
    var buf: [request_bytes_max]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    var cookie_buf: [512]u8 = undefined;
    const cookie_len = sim_io.write_cookie_header(env.io.cookie, &cookie_buf);
    const cookie = cookie_buf[0..cookie_len];
    request_bytes_write(stream.writer(), method, path, request.http_1_0, cookie, parts, body);
    env.io.inject_bytes(request.client, stream.getWritten());
}

/// The most bytes one request of this fuzzer is.
pub const request_bytes_max = 2048;

/// One request's bytes, the one place they are written, for a request
/// sent alone and for each of those written together: the request line,
/// the cookie's header (or none), the headers, a body's length and the
/// body.
pub fn request_bytes_write(
    writer: anytype,
    method: []const u8,
    path: []const u8,
    http_1_0: bool,
    cookie: []const u8,
    parts: []const []const u8,
    body: ?[]const u8,
) void {
    const version = if (http_1_0) "HTTP/1.0" else "HTTP/1.1";
    writer.print("{s} {s} {s}\r\n", .{ method, path, version }) catch unreachable;
    writer.writeAll(cookie) catch unreachable;
    for (parts) |part| writer.writeAll(part) catch unreachable;
    if (body) |bytes| writer.print("Content-Length: {d}\r\n", .{bytes.len}) catch unreachable;
    writer.writeAll("\r\n") catch unreachable;
    if (body) |bytes| writer.writeAll(bytes) catch unreachable;
}

/// What a request says of the site it comes from: nothing, its own
/// (`Sec-Fetch-Site` of `same-origin` or `none`, or an `Origin` that is
/// its `Host`'s), or another (`cross-site`, `same-site`, `null`, an
/// `Origin` of another host). Another is drawn only for a write; a GET
/// is let through whatever it says, so it is sent any.
const Site = enum { none, own, cross };

fn site_draw(prng: *PRNG, write: bool) Site {
    if (write and prng.chance(PRNG.ratio(1, 12))) return .cross;
    return switch (prng.int_inclusive(u8, 7)) {
        0, 1 => .own,
        2 => .cross,
        else => .none,
    };
}

const site_host = "shop.example";

fn headers_extra_write(
    prng: *PRNG,
    site: Site,
    malformed: bool,
    headers: Headers,
    buf: *[256]u8,
) []const u8 {
    var stream = std.io.fixedBufferStream(buf);
    const writer = stream.writer();
    switch (site) {
        .none => {},
        .own => writer.writeAll(switch (prng.int_inclusive(u8, 2)) {
            0 => "Sec-Fetch-Site: same-origin\r\n",
            1 => "Sec-Fetch-Site: none\r\n",
            2 => "Origin: https://" ++ site_host ++ "\r\nHost: " ++ site_host ++ "\r\n",
            else => unreachable,
        }) catch unreachable,
        .cross => writer.writeAll(switch (prng.int_inclusive(u8, 3)) {
            0 => "Sec-Fetch-Site: cross-site\r\n",
            1 => "Sec-Fetch-Site: same-site\r\n",
            2 => "Origin: null\r\n",
            3 => "Origin: https://evil.example\r\nHost: " ++ site_host ++ "\r\n",
            else => unreachable,
        }) catch unreachable,
    }
    if (malformed) {
        // A second `Kissly-Request` when there is one; otherwise one the
        // server does not read (`http.zig`'s refused values).
        const values = [_][]const u8{
            "0123456789abcdef0123456789abcdef",
            "0123456789abcdef0123456789abcdef 00",
            "0123456789abcdef0123456789abcdef 01",
            "0123456789abcdef0123456789abcdef 4294967296",
            "0123456789abcdef0123456789abcdef +1",
            "00000000000000000000000000000000 1",
            "0123456789ABCDEF0123456789abcdef 1",
            "0123456789abcdef0123456789abcde 1",
        };
        const value = if (headers.kissly != null and prng.boolean())
            "0123456789abcdef0123456789abcdef 1"
        else
            values[prng.index(&values)];
        writer.print("Kissly-Request: {s}\r\n", .{value}) catch unreachable;
    }
    return stream.getWritten();
}

/// The path of `live_read` (an id follows): the server routes it to a
/// live operation whose page uses the engine, a sidecar's, with no
/// prefetch of the server's, so its first CALL is a route_prefetch.
const live_route_path = "/collections/";

pub const live_route_operation: App.Operation = operation: {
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

/// Each header drawn on its own: the engine's request, with a random
/// page and an order that may be 0; the build, right, wrong or
/// absent; `Kissly-Stream`.
pub fn headers_draw(env: *Env) Headers {
    const prng = &env.prng;
    const weights = &env.weights;
    // At a rate no seed's weights change: the engine's call, half of
    // them of another build, or a seed with no `Kissly-Request` (or no
    // wrong build) never reaches the engine's answers.
    const engine = prng.chance(PRNG.ratio(1, 16));
    const build = if (engine)
        (if (prng.chance(PRNG.ratio(1, 4))) BuildMode.wrong else BuildMode.right)
    else
        prng.enum_weighted(BuildMode, weights.build);
    return .{
        .kissly = if (engine or prng.chance(weights.kissly)) .{
            .page = prng.int(u128) | 1,
            .order = switch (prng.int_inclusive(u8, 3)) {
                0 => 0,
                1 => std.math.maxInt(u32),
                2, 3 => prng.range_inclusive(u32, 1, std.math.maxInt(u32)),
                else => unreachable,
            },
        } else null,
        .build = build,
        .stream = prng.chance(weights.stream),
        // At a rate no seed's weights change, as HTTP/1.0 is.
        .connection = switch (prng.int_inclusive(u8, 11)) {
            0, 1 => .close,
            2 => .keep_alive,
            else => .unstated,
        },
    };
}

/// The headers as a client sends them. A wrong build is another value,
/// or the server's in capitals (no build of that shape).
pub fn headers_write(headers: Headers, buf: *[256]u8) []const u8 {
    var stream = std.io.fixedBufferStream(buf);
    const writer = stream.writer();
    switch (headers.connection) {
        .unstated => {},
        .close => writer.writeAll("Connection: close\r\n") catch unreachable,
        .keep_alive => writer.writeAll("Connection: keep-alive\r\n") catch unreachable,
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
/// the engine with `Kissly-Stream: 1` and its build.
fn stream_model(kind: RequestKind, headers: Headers, form: RequestForm) bool {
    if (kind != .live_read) return false;
    return switch (form) {
        .page => false,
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
    // Now and then a visitor of the kept streams': its session change
    // ends them.
    const visitor = if (prng.chance(PRNG.ratio(1, 8)))
        visitors_pool[prng.index(&visitors_pool)]
    else
        prng.int(u128) | 1;
    const identity: auth.CookieIdentity = .{
        .visitor = visitor,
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
pub fn issued_choose(env: *Env, user: u128) i64 {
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
pub fn session_valid(env: *const Env, cookie: auth.CookieIdentity) bool {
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
/// is at least the server's clock and every cutoff before it, and
/// the table holds it. The model takes it. Then, whatever the entry,
/// the table holds the model for every user of the pool.
fn revoke_observe(env: *Env, entry: ?[]const u8) void {
    if (entry) |bytes| {
        const header = entry_header(bytes);
        assert(header.revoke <= 1);
        if (header.revoke == 1) {
            assert(header.entry_flags != .run_ended);
            const cutoff = header.revocation(bytes).?;
            // The clock's, which has not moved since the commit
            // (`result_check`), and not the operation's time.
            assert(cutoff.before_ms >= env.server.state_machine.now_ms);
            assert(cutoff.before_ms >= env.cutoff_newest_ms);
            assert(env.storage.revoked_read(cutoff.user).? == cutoff.before_ms);
            env.cutoff_newest_ms = cutoff.before_ms;
            if (pool_index(cutoff.user)) |index| env.revoked_ms[index] = cutoff.before_ms;
            // Every stream whose cookie named the user ends
            // (`ServerStreams.user_end`).
            for (&env.streams) |*stream| {
                if (stream.state == .open and stream.user == cutoff.user) {
                    stream_end_expect(env, stream, .session, true);
                }
            }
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
    const request = &env.request;
    const client = &env.io.clients[request.client];
    if (request.stream_ended) env.stats.streams_ended_rendering += 1;
    if (request.close_expected) {
        server_close_wait(env, request.client);
    } else if (request.stream_response == .none and request.expect != .invalid) {
        // Kept: the server is reading its next request.
        assert(!client.server_closed);
        assert(client_connection(env, request.client).?.state == .receiving);
    }
    if (request.plan) |plan| {
        // A stream ended for its key while this request's first event was
        // on its way: it was given it.
        if (request.replaced_early) assert(request.stream_response == .event);
        if (request.stream_response == .event) {
            stream_adopt(env);
        } else {
            // A refusal the server holds or is ending, or any other
            // answer: the client goes.
            client.recv_len = 0;
            client_close_wait(env, plan.client);
        }
    } else {
        assert(request.client == http_client);
        client.recv_len = 0;
        // A stream, or a refusal the server holds: the client goes.
        if (request.stream_response != .none) stream_client_close(env);
    }
    // Every large buffer is back but the parked requests': the response
    // is sent, and no other response is being sent.
    assert(env.server.response_pool.free_count() ==
        constants.response_large_buffers_max - parks_large(env));
    if (env.io.clients[http_client].server_closed) client_connect(env);
}

/// The server closes `client_index`'s connection, its response sent,
/// within a request's time.
fn server_close_wait(env: *Env, client_index: usize) void {
    const client = &env.io.clients[client_index];
    for (0..request_ticks_max) |_| {
        if (client.server_closed) return;
        tick(env);
        sidecar_ensure(env);
        worker_ensure(env);
        calls_answer(env);
        worker_answer_maybe(env);
        streams_poll(env);
    } else std.debug.panic("sidecar answer fuzz: a response that closes its connection, " ++
        "left open (expect={s} http_1_0={} state={s})", .{
        @tagName(env.request.expect),
        env.request.http_1_0,
        if (client_connection(env, client_index)) |c| @tagName(c.state) else "none",
    });
}

/// How often the request in flight is left by its client at a CALL of
/// it (`request_abandon`): every seed of 1 to 200 left 4 requests at
/// least at the default 2,000 events, 13 at the median (MEASURED). At
/// 1 in 64 they were twice as many, and the requests not answered thin
/// out what the rest of the run reaches.
const abandon_ratio = PRNG.ratio(1, 128);

/// The request's client leaves while its CALL is out: after the server
/// sent it, before its RESULT, which is never written. The server
/// withdraws the CALL and lets go of the slot (`connection_closed`,
/// `pipeline_reset`), the mutation turn and the stream's place with it,
/// and applies nothing. Only ticks meanwhile: no other CALL is
/// answered, so nothing else changes the database while it is watched.
fn request_abandon(env: *Env, call: Call) void {
    const request = &env.request;
    assert(request.active);
    assert(request.context != null);
    const before = snapshot(env);
    client_leave(env, request.client);
    const after = snapshot_after(env, before);
    nothing_changed(before, after, entry_appended(env, before, after));
    // The slot is let go: idle, or another operation's now.
    const slot = &env.server.pipeline_slots[call.slot];
    if (slot.stage != .idle) assert(slot.sidecar.request_id != call.request_id);
    assert(env.server.mutation_turn != call.slot);
    // Every large buffer is back but the parked requests'.
    assert(env.server.response_pool.free_count() ==
        constants.response_large_buffers_max - parks_large(env));
    env.stats.requests_abandoned += 1;
    if (request.stream_held) env.stats.streams_abandoned_rendering += 1;
    request.active = false;
    env.io.clients[request.client].recv_len = 0;
    // A stream client connects again when it is next given a request.
    if (request.client == http_client) client_connect(env);
}

/// `client` leaves, and the server lets go of its connection, within a
/// request's ticks. Only ticks: nothing is answered meanwhile.
fn client_leave(env: *Env, client: usize) void {
    assert(env.io.clients[client].connected);
    env.io.disconnect_client(client);
    for (0..request_ticks_max) |_| {
        if (client_connection(env, client) == null) return;
        tick(env);
    }
    @panic("sidecar answer fuzz: a client that left kept its connection");
}

/// How often a planned stream request's last CALL waits for another tab
/// of its browser to sign out (`session_aside`), when its visitor holds
/// at most one kept stream: every seed of 1 to 200 reached it twice at
/// least at the default 2,000 events (MEASURED; 1 in 4 left some seeds
/// at once or none).
const session_aside_ratio = PRNG.ratio(1, 2);

/// The CALL is a planned stream request's last, which holds its place:
/// its handle_render, answered valid (no reroute follows).
fn session_aside_wanted(env: *Env, call: Call) bool {
    const request = &env.request;
    if (call.kind != .handle_render) return false;
    if (env.living_out) return false;
    if (request.plan == null or !request.valid_only) return false;
    if (!request.stream_held or request.stream_ended) return false;
    // The sign-out ends every kept stream of the visitor too: only
    // when it holds at most one, so that the kept streams, and the
    // re-renders they draw, are not thinned out (MEASURED: with no such
    // bound, 1 in 8 cut the seeds' kept streams by about a quarter).
    var kept: u32 = 0;
    for (&env.streams) |*stream| {
        kept += @intFromBool(stream.state == .open and stream.visitor == request.plan.?.visitor);
    }
    if (kept > 1) return false;
    return env.prng.chance(session_aside_ratio);
}

/// Another tab of the planned stream request's browser signs out while
/// the request's first render runs, its CALL held. The sign-out commits,
/// and the server ends the visitor's streams, this one's place with
/// them (`ServerStreams.end`: `.ended`); the request is told to ask
/// again, whatever its answer (`first_render_end`). Only the tab's CALL
/// is answered meanwhile: an answer to another could close the sidecar,
/// and the held CALL with it. False when the sidecar went meanwhile,
/// for a CALL elsewhere that passed its time limit, the held CALL with
/// it: the tab leaves.
fn session_aside(env: *Env) bool {
    const request = &env.request;
    const visitor = request.context.?.visitor;
    assert(visitor == request.plan.?.visitor);
    assert(!env.io.clients[aside_client].connected);
    client_connect_index(env, aside_client);
    aside_request_send(env, visitor);
    const call = aside_call_wait(env) orelse {
        // Every slot held by CALLs not answered, or the sidecar gone.
        client_leave(env, aside_client);
        return env.server.sidecar_any_ready();
    };
    aside_answer(env, call);
    // The commit ended the visitor's kept streams, and this one.
    streams_visitor_end(env, visitor, true);
    const place = env.server.live.place_of(env.server.connections, request_connection(env).?);
    assert(place == .ended);
    request.stream_ended = true;
    env.stats.sessions_aside += 1;
    aside_response_wait(env);
    client_leave(env, aside_client);
    return true;
}

/// The tab's request: a form's POST to `logout` (one trip, a read; a
/// GET signs nobody out: `get_writes`), its cookie signed for `visitor` with no user.
fn aside_request_send(env: *Env, visitor: u128) void {
    const identity: auth.CookieIdentity = .{
        .visitor = visitor,
        .user = 0,
        .issued_ms = env.server.state_machine.now_ms,
    };
    var cookie_value: [auth.cookie_value_max]u8 = undefined;
    var cookie_buf: [512]u8 = undefined;
    const cookie_len = sim_io.write_cookie_header(
        .{ .raw = auth.sign_cookie(&cookie_value, identity, test_key) },
        &cookie_buf,
    );
    var buf: [request_bytes_max]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    const cookie = cookie_buf[0..cookie_len];
    request_bytes_write(stream.writer(), "POST", "/logout", false, cookie, &.{}, "{}");
    env.io.inject_bytes(aside_client, stream.getWritten());
}

/// The tab's CALL, once the server sent it: a slot may have to come
/// free first. Null when none does within a request's ticks, or the
/// sidecar went.
fn aside_call_wait(env: *Env) ?Call {
    const fd = env.io.clients[aside_client].fd;
    for (0..request_ticks_max) |_| {
        tick(env);
        if (!env.server.sidecar_any_ready()) return null;
        for (env.server.pipeline_slots, 0..) |*slot, index| {
            if (slot.stage == .idle or slot.kind != .request) continue;
            const connection = slot.connection orelse continue;
            if (connection.fd != fd) continue;
            if (call_read(env, @intCast(index))) |call| return call;
        }
    }
    return null;
}

/// The tab's answer: a page, and a sign-out; taken.
fn aside_answer(env: *Env, call: Call) void {
    assert(call.kind == .handle_render);
    const seen = HandleRenderSeen.parse(call.args);
    assert(answer_form_of(.page, @enumFromInt(seen.operation), false) == .page);
    env.stats.results += 1;
    var encoder: Encoder = .{ .buf = env.answer };
    encoder.int(u16, 2);
    encoder.bytes("ok");
    encoder.int(u8, @intFromEnum(protocol.SessionByte.sign_out));
    // No keep byte set, no write, no dispatch; one html item.
    encoder.int(u8, 0);
    encoder.int(u8, 0);
    encoder.int(u8, 0);
    encoder.int(u8, 1);
    encoder.int(u8, @intFromEnum(protocol.ItemKind.html));
    encoder.int(u32, 16);
    encoder.letters(&env.prng, 16);
    result_write(env, call, @intFromEnum(protocol.ResultFlag.success), env.answer[0..encoder.len]);
    env.server.poll();
    assert(!kills_take(env));
}

/// The tab's page, with the cookie its sign-out sets.
fn aside_response_wait(env: *Env) void {
    for (0..request_ticks_max) |_| {
        tick(env);
        streams_poll(env);
        const response = env.io.read_response(aside_client) orelse continue;
        assert(response.status_code == 200);
        assert(response.failure() == null);
        assert(response.set_cookie != null);
        return;
    }
    @panic("sidecar answer fuzz: the tab's page was not sent");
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
        streams_poll(env);
    }
    unreachable;
}

/// Every run answered and every operation submitted for one run to its
/// end: then nothing is pending, no slot is held, no buffer is out.
fn drain(env: *Env) void {
    assert(!env.request.active);
    assert(parks_large(env) == 0);
    for (&env.streams) |*stream| assert(stream.state == .idle);
    env.worker_answer = PRNG.ratio(1, 1);
    const ticks_max = 8 * constants.worker_timeout_max_ticks;
    for (0..ticks_max) |_| {
        if (drained(env)) break;
        // A failure operation refused is held until other code pairs:
        // deployed, it is sent again, and may be refused again.
        if (only_held(env)) deploy(env);
        tick(env);
        sidecar_ensure(env);
        worker_ensure(env);
        calls_answer(env);
        worker_answer_maybe(env);
    } else @panic("sidecar answer fuzz: the workers did not drain");
    assert(env.server.mutation_turn == null);
    assert(env.server.response_pool.free_count() == constants.response_large_buffers_max);
}

/// What is left is held: nothing runs, nothing is in a slot.
fn only_held(env: *Env) bool {
    const index = &env.server.pending_index;
    if (index.len == 0) return false;
    for (index.entries[0..index.len]) |*dispatch| {
        if (!dispatch.held) return false;
    }
    for (&env.server.worker_dispatch.entries) |*entry| {
        if (entry.state != .free) return false;
    }
    return pipeline_idle(env);
}

/// The sidecar process is replaced by one with other code: the
/// dispatches held are released (`Workers.held_release`).
fn deploy(env: *Env) void {
    assert(!env.request.active);
    const held = env.server.pending_index.held_count();
    assert(held > 0);
    env.handlers_fingerprint +%= 1;
    if (env.io.clients[sidecar_client].connected) env.io.disconnect_client(sidecar_client);
    for (0..request_ticks_max) |_| {
        if (connection_closed(env, sidecar_client)) break;
        tick(env);
    } else @panic("sidecar answer fuzz: the sidecar's connection did not close");
    sidecar_connect(env);
    assert(env.server.pending_index.held_count() == 0);
    env.stats.deploys += 1;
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
    const client_index = env.request.client;
    const client = &env.io.clients[client_index];
    const bytes = client.recv_buf[0..client.recv_len];
    const stream_head = sse.stream_status_and_headers;
    if (std.mem.startsWith(u8, bytes, stream_head)) return stream_response_read(env);
    // Not yet told apart from a stream's.
    if (bytes.len < stream_head.len and std.mem.startsWith(u8, stream_head, bytes)) return null;
    if (client.server_closed) return env.io.read_close_response(client_index);
    const response = env.io.read_response(client_index) orelse return null;
    for (env.server.connections) |*connection| {
        if (connection.fd == client.fd) {
            return if (connection.state == .receiving) response else null;
        }
    }
    return null;
}

/// The `__Host-tiger_id` value a response's headers set, or null; at
/// most one.
pub fn set_cookie_of(head: []const u8) ?[]const u8 {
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

pub const Call = struct {
    slot: u8,
    assignment: u64,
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
    for (0..Server.pipeline_slots_max) |index| {
        if (call_read(env, @intCast(index))) |call| return call;
    }
    return null;
}

/// The CALL in slot `index` the process has not seen yet, if there is
/// one: seen from now on.
fn call_read(env: *Env, index: u8) ?Call {
    const region = env.server.shm_bus.region orelse return null;
    // One given up before it ran is finished with nothing as it is
    // taken (rule H).
    const taken = shm_process.call_take(
        &region.slots[index],
        &env.holders[index],
        env.process,
        &env.call_bufs[index],
    );
    const call = switch (taken) {
        .call => |call| call,
        .none, .other => return null,
        .finished => |why| {
            assert(why == .cancelled);
            return null;
        },
    };
    const kind = std.meta.stringToEnum(CallKind, call.name) orelse
        @panic("sidecar answer fuzz: a CALL for a function no sidecar has");
    const context = protocol.operation_context_read(call.args).?;
    // The time of the operation the slot holds, whichever CALL of it
    // this is.
    assert(context.now_ms == env.server.pipeline_slots[index].now_ms);
    return .{
        .slot = index,
        .assignment = call.assignment,
        .request_id = call.request_id,
        .kind = kind,
        .context = context,
        .args = call.args[protocol.operation_context_size..],
    };
}

/// Write a RESULT into the CALL's slot: `[tag][request_id][flag][data]`,
/// or, for `frame`, exactly these bytes.
pub fn result_write(env: *Env, call: Call, flag: u8, data: []const u8) void {
    const slot = &env.server.shm_bus.region.?.slots[call.slot];
    slot.response[0] = @intFromEnum(protocol.CallTag.result);
    std.mem.writeInt(u64, slot.response[1..9], call.request_id, .big);
    slot.response[9] = flag;
    stdx.copy_disjoint(.exact, u8, slot.response[protocol.result_prefix_size..][0..data.len], data);
    const len: u32 = @intCast(protocol.result_prefix_size + data.len);
    shm_process.call_answer(slot, call.assignment, env.process, len);
}

/// A RESULT as `result_write` makes it, sent as a frame on the request
/// process's control socket, its CALL left unanswered in its slot: a
/// violation whatever it holds (`Server.sidecar_on_frame`). Its data is
/// cut to what one frame of the socket holds; at the server's next read
/// of the socket the connection is ended and the process's kill asked,
/// and the request it answered ends with nothing applied.
fn result_write_socket(env: *Env, call: Call, flag: u8, data: []const u8) void {
    var frame: [protocol.result_prefix_size + socket_data_max]u8 = undefined;
    const data_len = @min(data.len, socket_data_max);
    frame[0] = @intFromEnum(protocol.CallTag.result);
    std.mem.writeInt(u64, frame[1..9], call.request_id, .big);
    frame[9] = flag;
    const payload = frame[0 .. protocol.result_prefix_size + data_len];
    stdx.copy_disjoint(.exact, u8, payload[protocol.result_prefix_size..], data[0..data_len]);
    var wire: [8 + frame.len]u8 = undefined;
    env.io.inject_bytes(sidecar_client, sim_io.build_wire_frame(&wire, payload));
}

/// The most of a RESULT's data `result_write_socket` sends: any frame
/// there is a violation, so its length is not what is tested.
const socket_data_max = 1024;

/// A frame the server reads and cannot use, finished with `done = g`:
/// refused at once, a violation.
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
    shm_process.call_answer(slot, call.assignment, env.process, len);
}

/// The worker process answers one of its runs, now and then: a run
/// out to it with what the run came to (protocol 16: it named nothing,
/// it named one operation its worker may name, or it threw); a run the
/// server stopped finished with nothing (`done = g`, rule H). The
/// server takes it at once (`poll`), so that no RESULT here waits to be
/// taken in a poll that checks another: a run that named nothing is
/// resolved by an entry of its own, and the others submit an operation,
/// whose CALLs come to the request process.
pub fn worker_answer_maybe(env: *Env) void {
    if (!env.prng.chance(env.worker_answer)) return;
    if (!worker_ready(env)) return;
    const dispatch = &env.server.worker_dispatch;
    const region = dispatch.region orelse return;
    const static = struct {
        var buf: [protocol.frame_max]u8 = undefined;
    };
    for (&dispatch.entries, 0..) |*entry, index| {
        if (entry.owner != env.worker_process) continue;
        if (entry.state != .in_flight and entry.state != .stopping) continue;
        const slot = &region.slots[index];
        // It takes the run and finishes it in one go (rule H): a run it
        // took is never left standing here.
        const taken = shm_process.call_take(
            slot,
            &env.worker_holders[index],
            env.worker_process,
            &static.buf,
        );
        switch (entry.state) {
            .in_flight => {
                const call = taken.call;
                assert(call.assignment == entry.assignment);
                worker_answer_run(env, @intCast(index), call);
            },
            .stopping => {
                // Taken after the stop: finished with nothing at the take.
                assert(taken.finished == .cancelled);
                const stopped = entry.dispatch_id();
                env.server.poll();
                // Settled, and replaced: its kill is asked at once.
                _ = kills_take(env);
                entry_released(entry, stopped);
                env.stats.runs_stopped += 1;
            },
            .free, .completed, .gone => unreachable,
        }
        return;
    }
}

fn worker_answer_run(env: *Env, index: u8, call: shm_process.Call) void {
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
    const tag = @intFromEnum(protocol.CallTag.result);
    shm_process.worker_finish(
        slot,
        call.assignment,
        env.worker_process,
        tag,
        call.request_id,
        payload[0..payload_len],
    );

    const before = snapshot(env);
    env.server.poll();
    _ = kills_take(env);
    const after = snapshot_after(env, before);
    const appended = entry_appended(env, before, after);
    entry_released(entry, id);
    assert(after.rows == before.rows);
    // Nothing but entries 3 and 5: a RESULT of a run commits nothing,
    // and its end, if it named or failed, is recorded.
    assert(appended == null);
    if (result != .none) assert(after.run_ended >= 1);
    assert(after.pending == before.pending);
    // Ended: resolved, or waiting behind an older dispatch that waits
    // for a slot (`Workers.submitted_start`, oldest first).
    if (env.server.pending_index.find(id)) |pending| {
        assert(pending.state == .ended);
        switch (result) {
            .none => assert(pending.end == .none),
            .named => assert(pending.end == .named),
            .threw => assert(pending.end == .failed and pending.end.failed.ended == .threw),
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
        .stopping, .completed, .gone => unreachable,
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
    const slot = &env.server.pipeline_slots[call.slot];
    if (slot.kind == .stream) return stream_rerender_answer(env, call);
    if (slot.kind == .request) {
        // A parked request's, or one of the requests written together:
        // not the request in flight.
        const fd = slot.connection.?.fd;
        if (park_of_fd(env, fd)) |index| return park_answer(env, call, index);
        if (env.pipeline.active and fd == env.io.clients[http_client].fd) {
            return pipeline_answer(env, call);
        }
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
    assert(env.server.pipeline_slots[call.slot].connection.?.fd ==
        env.io.clients[env.request.client].fd);
    // A call of another build is told so before any CALL, a write from
    // another site, a request not read, and the operation with a Zig
    // handler has none.
    assert(env.request.expect != .out_of_date);
    assert(env.request.expect != .cross_site);
    assert(env.request.expect != .invalid);
    assert(env.request.expect != .native);
    assert(!env.request.room_refused);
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
    // Now and then its client leaves instead of waiting for the answer;
    // or another tab of a planned stream request's browser signs out
    // while its first render runs.
    if (env.prng.chance(abandon_ratio)) return request_abandon(env, call);
    if (session_aside_wanted(env, call)) {
        // The sidecar went while the CALL was held (a CALL elsewhere
        // passed its time limit): the CALL went with it, unanswered.
        if (!session_aside(env)) return sidecar_gone_expect(env);
    }
    switch (call.kind) {
        .handle_render => handle_render_answer(env, call),
        .route_prefetch => route_prefetch_answer(env, call),
        .submitted_prefetch => unreachable,
    }
}

const Connection = @typeInfo(@FieldType(Server, "connections")).pointer.child;

/// The server's connection of the HTTP client, while it has one.
pub fn request_connection(env: *Env) ?*Connection {
    return client_connection(env, env.request.client);
}

/// The server's connection of `client`, while it has one.
pub fn client_connection(env: *Env, client: usize) ?*Connection {
    const fd = env.io.clients[client].fd;
    if (fd == 0) return null;
    for (env.server.connections) |*connection| {
        if (connection.state != .free and connection.fd == fd) return connection;
    }
    return null;
}

/// The handle_render CALL's operation, route section and body:
///   [operation u16][id 16][route_len u16][route][params_len u16]
///   [params][body_len u16][body][row_set_count u8][rows]
pub const HandleRenderSeen = struct {
    operation: u16,
    routed: bool,
    body: []const u8,
    row_set_count: u8,

    pub fn parse(args: []const u8) HandleRenderSeen {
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

    const flag = if (env.request.valid_only)
        FlagMode.success
    else
        env.prng.enum_weighted(FlagMode, env.weights.flag);
    var answered: Answered = .{ .verdict = .refuse, .operation = seen.operation };
    var data: []const u8 = &.{};
    switch (flag) {
        .success => {
            const context = request_context(env, operation);
            const record = if (env.request.valid_only)
                handle_valid_only(env, context)
            else
                handle_make(env, context);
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
            const record = route_answer_make(env);
            answered.verdict = record.verdict;
            answered.route = record;
            data = env.answer[0..record.len];
        } else {
            data = noise_make(env);
        },
    }
    result_check(env, call, flag, data, answered);
}

/// A route result for the request in flight. One that names a write for
/// a request no route of which names one (a GET: no write's route has
/// that method) is a violation, however well it reads: the turn and the
/// time a write takes are taken before the first CALL
/// (`ServerMutationsType.request_may_write`).
fn route_answer_make(env: *Env) RouteRecord {
    var record = route_make(env);
    switch (env.request.kind) {
        .one_trip_mutation, .two_trip => return record,
        .one_trip_read, .live_read => {},
    }
    if (record.len < @sizeOf(u16)) return record;
    const value = std.mem.readInt(u16, env.answer[0..2], .big);
    const operation = std.meta.intToEnum(App.Operation, value) catch return record;
    if (operation == .root or operation.is_worker()) return record;
    if (!operation.is_mutation()) return record;
    switch (record.verdict) {
        .accept => {
            record.verdict = .refuse;
            record.write_unrouted = true;
        },
        // It reads, and its query for one row, which finds two, is not
        // run.
        .refuse_kept => if (record.rows_two) {
            record.verdict = .refuse;
            record.write_unrouted = true;
        },
        // Read or not, it is not taken.
        .either => record.verdict = .refuse_any,
        .refuse => {},
        .refuse_any, .nothing_applied, .fail, .unmapped => unreachable,
    }
    return record;
}

fn route_prefetch_answer(env: *Env, call: Call) void {
    const flag = if (env.request.valid_only)
        FlagMode.success
    else
        env.prng.enum_weighted(FlagMode, env.weights.flag);
    var answered: Answered = .{ .verdict = .refuse, .operation = 0 };
    var data: []const u8 = &.{};
    switch (flag) {
        .success => {
            const record = if (env.request.valid_only)
                route_valid_only(env)
            else
                route_answer_make(env);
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
        submitted_not_committed(env, completes, failure, before, after, entry);
    } else {
        assert(entry == null);
        assert(after.pending == before.pending);
    }
}

/// An operation a run submitted did not commit: nothing of it is in
/// the log, and its dispatch stays (`Workers.submitted_let_go`). Lost,
/// it is sent again; refused, the one the run named gives way to its
/// failure operation (a new end, an entry 5, set aside by
/// `snapshot_after`), and a failure operation is held.
fn submitted_not_committed(
    env: *Env,
    completes: @import("framework/pending_dispatch.zig").DispatchId,
    failure: bool,
    before: Snapshot,
    after: Snapshot,
    entry: ?[]const u8,
) void {
    assert(after.rows == before.rows);
    assert(entry == null);
    assert(after.pending == before.pending);
    const pending = env.server.pending_index.find(completes).?;
    assert(pending.state == .ended);
    if (!failure and pending.end == .failed) {
        assert(pending.end.failed.ended == .operation_failed);
        assert(after.run_ended >= 1);
    }
    if (pending.held) env.stats.held += 1;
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
            .operation = operation,
            .mutation = true,
            .form = null,
            .pool_free = env.server.response_pool.free_count(),
            .submitted = true,
            .dispatch_room = constants.submitted_dispatches_max,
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
            .operation = operation,
            .mutation = operation.is_mutation(),
            .form = null,
            .pool_free = env.server.response_pool.free_count(),
            .submitted = false,
            .dispatch_room = dispatch_room(env),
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
        .operation = operation,
        .mutation = operation.is_mutation(),
        // As `request_start` sends them. The Zig handler's has no CALL.
        .get = switch (env.request.kind) {
            .one_trip_read, .live_read => true,
            .one_trip_mutation, .two_trip => false,
        },
        .form = env.request.answer_form,
        .live = env.request.live,
        .pool_free = env.server.response_pool.free_count(),
        .submitted = false,
        .dispatch_room = dispatch_room(env),
    };
}

/// The dispatches the pending index takes from a request's or a cron's
/// handle: held dispatches have places of their own, up to
/// `constants.held_max` (`pending_has_room` in `server_workers.zig`).
pub fn dispatch_room(env: *Env) u8 {
    const index = &env.server.pending_index;
    const held = index.held_count();
    const counted = index.len - @min(held, constants.held_max);
    if (counted >= constants.in_flight_workers_max) return 0;
    return constants.in_flight_workers_max - counted;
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
    /// After a poll: the entries of the operation with a Zig handler it
    /// appended. That request waits for the mutation turn, or behind
    /// another request of its connection, and runs in the poll that
    /// frees it, whatever RESULT that took. Its dispatches are taken
    /// out of `pending`.
    native: u8 = 0,
    /// The rows the Zig handle's statements changed so far, counted by
    /// the handle (`native_changes`), committed or not: a dispatch
    /// refused for room rolls its row back, and `total_changes()` keeps
    /// it.
    native_changes: u64 = 0,
    /// After a poll: those of `native` that dispatched.
    native_marked: u8 = 0,
    /// After a poll: the entries 5 it appended (how runs ended; they
    /// resolve nothing).
    run_ended: u8 = 0,
};

/// What the poll changed, as `total_changes()` counts, beside what the
/// Zig handler's requests changed in it (their statements' rows and
/// their commits' marker): exact, whatever ran.
fn changes_delta(before: Snapshot, after: Snapshot) i64 {
    assert(after.native_changes >= before.native_changes);
    const native: i64 = @intCast(after.native_changes - before.native_changes);
    // A transaction that dispatches moves the log's marker: one row
    // more, for each of the Zig handler's that committed.
    return after.changes - before.changes - native - after.native_marked;
}

const Count = struct { n: i64 };

pub fn snapshot(env: *Env) Snapshot {
    const changes = env.storage.query(Count, "SELECT total_changes() AS n;", .{}).?.n;
    const rows = env.storage.query(Count, "SELECT count(*) AS n FROM login_codes;", .{}).?.n;
    const stat = std.posix.fstat(env.wal_read_fd) catch unreachable;
    return .{
        .changes = changes,
        .rows = rows,
        .wal_size = @intCast(stat.size),
        .pending = env.server.pending_index.len,
        .native_changes = @import("project").native_changes,
    };
}

/// The state after a poll, from `before` on: the entries 3 it appended
/// set aside (each resolved a dispatch whose run named none), the
/// entries 5 (each how a run ended, or its named operation's failure),
/// and the one other entry it may have appended (what one RESULT
/// appends) read into `env.entry`.
pub fn snapshot_after(env: *Env, before: Snapshot) Snapshot {
    var after = snapshot(env);
    assert(after.wal_size >= before.wal_size);
    var offset = before.wal_size;
    const header_size = @sizeOf(wal_mod.EntryHeader);
    var header_bytes: [header_size]u8 = undefined;
    // Bounded: an entry 3 or two entries 5 for each pending dispatch at
    // most, one other, and one for each request written together.
    for (0..2 * env.server.pending_index.entries.len + 2 + pipeline_max) |_| {
        if (offset == after.wal_size) break;
        assert(offset + header_size <= after.wal_size);
        const read = std.posix.pread(env.wal_read_fd, &header_bytes, offset) catch unreachable;
        assert(read == header_size);
        const header = entry_header(&header_bytes);
        assert(header.entry_len >= header_size);
        assert(offset + header.entry_len <= after.wal_size);
        if (entry_native(env, header, offset)) {
            assert(after.pending >= header.dispatch_count);
            after.pending -= header.dispatch_count;
            after.native += 1;
            if (header.dispatch_count > 0) after.native_marked += 1;
        } else if (header.entry_flags == .run_named_none) {
            assert(header.write_count == 0);
            assert(header.dispatch_count == 0);
            // Resolved: no longer pending.
            assert(env.server.pending_index.find(header.completes()) == null);
            after.named_none += 1;
        } else if (header.entry_flags == .run_ended) {
            assert(header.write_count == 0);
            assert(header.dispatch_count == 0);
            // Resolves nothing: still pending.
            assert(env.server.pending_index.find(header.completes()) != null);
            after.run_ended += 1;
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

/// The entry at `offset` is one the Zig handler wrote: of its operation,
/// with its row (`native_insert_sql`), which no answer of this fuzzer
/// writes. A route result may name its operation, and the sidecar's
/// answer to it is logged under it too.
fn entry_native(env: *Env, header: wal_mod.EntryHeader, offset: u64) bool {
    const project = @import("project");
    if (header.operation != @intFromEnum(project.native_operation)) return false;
    if (header.entry_flags != .normal) return false;
    var bytes: [1024]u8 = undefined;
    const len = @min(header.entry_len, bytes.len);
    const read = std.posix.pread(env.wal_read_fd, bytes[0..len], offset) catch unreachable;
    assert(read == len);
    return std.mem.indexOf(u8, bytes[0..len], project.native_insert_sql) != null;
}

/// The entry the poll appended, other than entries 3: none, or one,
/// whole (`snapshot_after`).
pub fn entry_appended(env: *Env, before: Snapshot, after: Snapshot) ?[]const u8 {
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
        // Finished (`done = g`) and not a RESULT: refused at once, as a
        // violation (rule H: there is nothing to wait for).
        result_write_unreadable(env, call);
        env.server.poll();
        const killed = kills_take(env);
        env.stats.unreadables += 1;
        request_expect(env, .refused);
        close_check(env, .refuse, killed);
        return;
    }
    const flag_value: protocol.ResultFlag = switch (flag) {
        .success => .success,
        .failure => .failure,
        .route_declined => .route_declined,
        .rerouted => .rerouted,
        .unreadable => unreachable,
    };
    // The request's, not a submitted operation's or a cron's: those
    // keep to answers in their slots, as a process gone would take the
    // request in flight down with it.
    const request = answered.completes == null and !answered.cron;
    if (request and !env.request.valid_only and env.prng.chance(env.weights.socket)) {
        result_write_socket(env, call, @intFromEnum(flag_value), data);
        env.stats.socket_answers += 1;
        request_expect(env, .nothing_applied);
        return;
    }
    const before = snapshot(env);
    // The server's clock, which only its tick moves: a poll reads it
    // and does not change it.
    const server_now_ms = env.server.state_machine.now_ms;
    result_write(env, call, @intFromEnum(flag_value), data);
    env.server.poll();
    assert(env.server.state_machine.now_ms == server_now_ms);
    const killed = kills_take(env);
    // The operation with a Zig handler waits for the mutation turn
    // behind this commit, and is run in the same poll: it finds the
    // room this one left.
    if (env.request.active and env.request.native and dispatch_room(env) == 0) {
        env.request.native_room_none = true;
    }

    // Taken: the slot's CALL is over, or the slot has the next one.
    const slot = &env.server.shm_bus.region.?.slots[call.slot];
    assert(!env.server.shm_bus.call_outstanding[call.slot] or
        @atomicLoad(u64, &slot.header.assignment, .seq_cst) != call.assignment);

    const after = snapshot_after(env, before);
    const entry = entry_appended(env, before, after);
    // An entry is stamped in seconds, the log's unit. The operation's
    // entry with the operation's time, which its CALL carried. (Entries
    // 3 and 5, which the server writes on its own account, with its own
    // time, are set aside: `snapshot_after`.)
    if (entry) |bytes| {
        const header = entry_header(bytes);
        assert(header.entry_flags != .run_ended);
        assert(header.timestamp == @divFloor(call.context.now_ms, std.time.ms_per_s));
    }
    revoke_observe(env, entry);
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
    sidecar_gone_expect(env);
}

/// The sidecar's connection closed while the request in flight was
/// undecided: it ends with nothing applied, or, not yet given to the
/// process that went, is served by the next.
fn sidecar_gone_expect(env: *Env) void {
    assert(env.request.active);
    assert(!env.server.sidecar_any_ready());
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
        if (connection.fd == env.io.clients[env.request.client].fd) {
            return connection.state == .ready;
        }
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
    assert(changes_delta(before, after) == 0);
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
        .refuse, .refuse_kept => {
            // Read whole before its query failed, or before its write
            // was refused: a stream's request routed to an operation
            // that is not live has let go.
            const whole = record.rows_two or record.write_unrouted;
            if (whole and !App.is_live(@enumFromInt(record.operation))) {
                env.request.stream_held = false;
            }
            if (record.write_unrouted) env.stats.writes_unrouted += 1;
            request_expect(env, .refused);
        },
        .refuse_any => {
            // Read whole, or refused before: a write is not live.
            if (env.request.stream_held) env.request.stream_ambiguous = true;
            request_expect(env, .refused);
        },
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
        .nothing_applied, .fail, .unmapped => unreachable,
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
            env.request.answered_ms = env.server.state_machine.now_ms;
            // A session change committed: its visitor's streams end
            // (`ServerStreams.visitor_end`).
            if (record.session.changes_browser()) {
                streams_visitor_end(env, env.request.context.?.visitor, true);
            }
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
            // Taken, it may have changed the session.
            streams_visitor_end(env, env.request.context.?.visitor, false);
            stdx.copy_disjoint(.exact, u8, env.saved[0..data.len], data);
            env.request.saved_len = @intCast(data.len);
            env.request.stamp_floor_ms = env.cutoff_newest_ms;
            env.request.answered_ms = env.server.state_machine.now_ms;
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
            env.request.either_changes_delta = changes_delta(before, after);
            assert(after.pending >= before.pending);
            request_expect(env, .either_handle);
        },
    }
}

pub fn nothing_changed(before: Snapshot, after: Snapshot, entry: ?[]const u8) void {
    assert(entry == null);
    assert(changes_delta(before, after) == 0);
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
    const committed = entry != null;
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
        => submitted_not_committed(env, completes, answered.failure, before, after, entry),
        .either => if (committed) {
            const header = entry_header(entry.?);
            assert(header.entry_flags ==
                if (answered.failure) wal_mod.EntryFlags.completion_failure else .completion);
            assert(header.completes_op == completes.op);
            assert(header.completes_index == completes.index);
            entry_account(answered, data, entry.?);
            env.stats.submitted_accepted += 1;
        } else {
            submitted_not_committed(env, completes, answered.failure, before, after, entry);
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

/// The answer to a request that polls (`http.Request.polls`) begins
/// with one `retry` event, a refusal's wait, before the answer every
/// other check reads: taken off here. No other request's answer, a
/// stream's refusal aside, begins with one.
fn poll_retry_take(env: *Env, response: SimIO.HttpResponse) SimIO.HttpResponse {
    const field = "retry: ";
    if (!env.request.polls) {
        if (env.request.stream_response == .none) {
            assert(!std.mem.startsWith(u8, response.body, field));
        }
        return response;
    }
    assert(env.request.stream_response == .none);
    assert(std.mem.startsWith(u8, response.body, field));
    const end = std.mem.indexOf(u8, response.body, "\n\n").?;
    const digits = response.body[field.len..end];
    assert(digits.len > 0);
    assert(digits[0] != '0');
    const retry_ms = std.fmt.parseInt(u32, digits, 10) catch unreachable;
    const spread_percent = constants.live_spread_percent;
    assert(retry_ms >= constants.live_retry_min_ms * (100 - spread_percent) / 100);
    assert(retry_ms <= constants.live_retry_max_ms * (100 + spread_percent) / 100);
    env.stats.polls += 1;
    var rest = response;
    rest.body = response.body[end + "\n\n".len ..];
    return rest;
}

fn response_check(env: *Env, response_sent: SimIO.HttpResponse) void {
    const request = &env.request;
    const response = poll_retry_take(env, response_sent);
    if (request.room_refused) {
        // Its visitor's places are full: told to ask again, before any
        // CALL.
        assert(request.stream_response == .retry);
        assert(request.context == null);
        env.stats.streams_room_refused += 1;
    }
    if (request.http_1_0) {
        // Answered once, never as a stream.
        assert(request.stream_response == .none);
        env.stats.http_1_0 += 1;
    }
    if (request.stream_response != .none) return stream_response_check(env, response);
    connection_check(env, response);
    // A stream's request that holds its place, or that was refused or
    // failed before any CALL, is told to ask again, or given its first
    // event; any other response only when no route takes it.
    if (request.stream and !request.stream_ambiguous) {
        if (request.context == null or request.stream_held) assert(request.expect == .unmapped);
    }
    // The session change the response shows: a taken answer's, when its
    // page is sent.
    const session: App.SessionChange = switch (request.expect) {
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
        .cross_site => {
            assert(request.context == null);
            request.close_expected = true;
            failure_check(env, response, .failed);
            env.stats.cross_site += 1;
        },
        // Answered in `request_poll`: no response.
        .invalid => unreachable,
        .native => native_check(env, response),
    }
}

/// What the response says of its connection is what was asked and what
/// the server does. A document sent with its length (a page, the
/// engine's document; never a failure's page) is kept, unless its
/// request asked the connection closed; every other answer closes it.
/// It says one of the two, never both, and `request_end` holds the
/// server to it: closed once the response is sent, or left open.
pub fn connection_check(env: *Env, response: SimIO.HttpResponse) void {
    const request = &env.request;
    const head = response_head(env);
    const says_close = std.mem.indexOf(u8, head, "\r\nConnection: close\r\n") != null;
    const says_keep = std.mem.indexOf(u8, head, "\r\nConnection: keep-alive\r\n") != null;
    assert(says_close != says_keep);
    const document = response.failure() == null and
        std.mem.indexOf(u8, head, "\r\nContent-Type: text/html") != null;
    if (says_keep != (document and !request.close_asked)) {
        std.debug.panic("sidecar answer fuzz: a response that says keep={} of its connection " ++
            "(document={} close_asked={} http_1_0={} expect={s})", .{
            says_keep,
            document,
            request.close_asked,
            request.http_1_0,
            @tagName(request.expect),
        });
    }
    request.close_expected = says_close;
    if (document) {
        if (says_close) env.stats.documents_closed += 1 else env.stats.documents_kept += 1;
    }
}

/// The operation with a Zig handler, which makes no CALL: its page, as
/// its one html item in the request's form (a call's is the engine's
/// event); or, when its dispatch found no room, the failure page.
pub fn native_check(env: *Env, response: SimIO.HttpResponse) void {
    const request = &env.request;
    assert(request.context == null);
    assert(response.status_code == 200);
    if (response.failure()) |outcome| {
        assert(request.native_room_none);
        failure_check(env, response, outcome);
        env.stats.refused += 1;
        return;
    }
    const operation = @import("project").native_operation;
    request.answer_form = answer_form_of(request.form, operation, false);
    request.live = false;
    var list: [1 + protocol.item_header_size + native_page.len]u8 = undefined;
    list[0] = 1;
    list[1] = @intFromEnum(protocol.ItemKind.html);
    std.mem.writeInt(u32, list[2..6], native_page.len, .big);
    stdx.copy_disjoint(.exact, u8, list[6..], native_page);
    answer_check(env, response, &list);
    env.stats.native += 1;
}

/// The response's cookie: none for a request answered as unmapped;
/// otherwise sent exactly when the session changes or the visitor is
/// new, signed with the key, naming the visitor every CALL named (the
/// request's cookie's, or a new one) and the user after the change.
pub fn cookie_check(env: *Env, response: SimIO.HttpResponse, session: App.SessionChange) void {
    const request = &env.request;
    // Refused before anyone was resolved: no cookie.
    if (request.expect == .cross_site) {
        assert(response.set_cookie == null);
        return;
    }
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
            // it, and not before the clock when its answer was taken.
            assert(identity.issued_ms > request.stamp_floor_ms);
            assert(identity.issued_ms >= request.answered_ms);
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
fn answer_session(answer: []const u8) App.SessionChange {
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
/// the request is: a whole document, or the engine's notice for a call
/// (`failure_page.write_engine`), whatever page its operation is.
pub fn failure_check(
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
    if (env.request.form == .engine) {
        notice_check(response, failure_page.Notice.of(outcome));
    } else {
        assert(failure_page.notice_of(response.body) == null);
    }
}

/// The engine's notice: one `kissly` event, its element the engine's.
pub fn notice_check(response: SimIO.HttpResponse, notice: failure_page.Notice) void {
    assert(std.mem.startsWith(u8, response.body, "event: kissly\ndata: at "));
    assert(std.mem.endsWith(u8, response.body, "</div>\n\n"));
    assert(failure_page.notice_of(response.body) == notice);
}

/// The response to a taken answer, its list `list`, in the form the
/// request's answer takes: the page its html items join into, as is; or
/// the engine's event or document,
/// every item apart, under the build and the list's sum, every byte as
/// this file's model writes it. A document of the engine is sent with
/// its policy header, and no other answer is.
pub fn answer_check(env: *Env, response: SimIO.HttpResponse, list: []const u8) void {
    const head = response_head(env);
    const policy = std.mem.indexOf(u8, head, engine_policy_header) != null;
    assert(policy == (env.request.answer_form == .engine_document));
    switch (env.request.answer_form) {
        .page => {
            assert(std.mem.indexOf(u8, head, "Content-Security-Policy") == null);
            const page_len = items_page(list, env.page_buf).?;
            assert(std.mem.eql(u8, response.body, env.page_buf[0..page_len]));
        },
        .stream_event => {
            var items_buf: [protocol.items_max]ModelItem = undefined;
            const items = items_parse(list, &items_buf).?;
            var out: ModelOut = .{ .buf = env.expected_buf };
            engine_event_model(&out, checksum(list), items);
            assert(std.mem.eql(u8, response.body, env.expected_buf[0..out.len]));
            env.stats.stream_events += 1;
            stream_first_keep(env, list);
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
    const client = &env.io.clients[env.request.client];
    const bytes = client.recv_buf[0..client.recv_len];
    const end = std.mem.indexOf(u8, bytes, "\r\n\r\n").?;
    return bytes[0 .. end + 2];
}

/// An answer the server could take or not: refused, nothing changed;
/// taken, the answer's last bytes are a list the request's form reads
/// (`answer_check`: html items alone joined into the page, or the
/// engine's items apart); what comes before the list is the
/// header, the writes and dispatches the log entry holds
/// (`entry_account`, checked when it was taken), and the dispatch
/// count; none of it cut.
pub fn either_handle_check(env: *Env, response: SimIO.HttpResponse) void {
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
    // what is left, and it gives the response: its size in an engine's
    // event depends on its line breaks, so it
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
pub fn items_page(list: []const u8, page: []u8) ?u32 {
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
pub const ModelItem = struct { kind: protocol.ItemKind, bytes: []const u8 };

/// The policy a document of the engine is sent with.
const engine_policy_header = "Content-Security-Policy: script-src 'self'; " ++
    "object-src 'none'; base-uri 'none'\r\n";

/// The items of a list the engine's forms keep, as the server must read
/// it (`items_read`, `item_check`): the count, then each item's kind,
/// length and bytes, nothing after the last; each item UTF-8, html with
/// no control byte but TAB, LF and CR, a js or signals item with no
/// control byte and no `<`, and JSON of its shape; a placement's or a
/// removal's selector 1 to `selector_max` bytes with no control byte, a
/// placement's ended by a line feed, its markup as html's. Null when
/// the server must refuse it.
pub fn items_parse(list: []const u8, out: *[protocol.items_max]ModelItem) ?[]const ModelItem {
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
        const markup_start = if (kind.targets()) selector_model(kind, bytes) orelse
            return null else 0;
        for (bytes[markup_start..]) |byte| {
            const control = byte < 0x20 or byte == 0x7f;
            const allowed = switch (kind) {
                .html, .append, .prepend, .before, .after => !control or
                    byte == '\t' or byte == '\n' or byte == '\r',
                .js, .signals => !control and byte != '<',
                .remove => unreachable,
            };
            if (!allowed) return null;
        }
        if (kind == .js or kind == .signals) {
            if (json_validate.validate(bytes, script_shape(kind)) != null) return null;
        }
        item.* = .{ .kind = kind, .bytes = bytes };
        pos += len;
    }
    if (pos != list.len) return null;
    return out[0..count];
}

/// Where a placement's markup begins (past its selector and line feed)
/// or a removal's end, as the server must read its selector: up to the
/// first control byte, a placement's a line feed, a removal's none, of
/// 1 to `selector_max` bytes. Null when the server must refuse it.
fn selector_model(kind: protocol.ItemKind, bytes: []const u8) ?usize {
    assert(kind.targets());
    const end = for (bytes, 0..) |byte, at| {
        if (byte < 0x20 or byte == 0x7f) break at;
    } else bytes.len;
    if (end == 0 or end > protocol.selector_max) return null;
    if (kind.places()) {
        if (end == bytes.len or bytes[end] != '\n') return null;
        return end + 1;
    }
    if (end != bytes.len) return null;
    return end;
}

/// Where the model writes, or, with no buffer, only counts.
pub const ModelOut = struct {
    buf: ?[]u8,
    len: usize = 0,

    pub fn raw(out: *ModelOut, bytes: []const u8) void {
        if (out.buf) |buf| stdx.copy_disjoint(.exact, u8, buf[out.len..][0..bytes.len], bytes);
        out.len += bytes.len;
    }

    /// 32 lowercase hex digits.
    pub fn hex(out: *ModelOut, value: u128) void {
        var digits: [32]u8 = undefined;
        assert((std.fmt.bufPrint(&digits, "{x:0>32}", .{value}) catch unreachable).len == 32);
        out.raw(&digits);
    }

    pub fn stamp(out: *ModelOut, sum: u128) void {
        out.hex(App.engine_build);
        out.raw(" ");
        out.hex(sum);
    }
};

/// A call's answer: one event named `kissly`; its stamp line, `at` and
/// the build and the sum; each item in the list's order, markup one
/// data line a line of it (cut at CR LF, CR or LF; `html` begins an
/// item, `+` continues it, the line after one space, none for an empty
/// line), a placement one data line of its kind and selector and then
/// its markup's lines, each `+`, a removal one data line of its kind and
/// selector, a js or signals item one data line of its kind and bytes;
/// then the blank line.
pub fn engine_event_model(out: *ModelOut, sum: u128, items: []const ModelItem) void {
    out.raw("event: kissly\ndata: at ");
    out.stamp(sum);
    out.raw("\n");
    for (items) |item| {
        switch (item.kind) {
            .html => markup_lines_model(out, item.bytes, "data: html"),
            .append, .prepend, .before, .after, .remove => {
                const end = selector_model(item.kind, item.bytes).?;
                const selector_len = if (item.kind.places()) end - 1 else end;
                out.raw("data: ");
                out.raw(@tagName(item.kind));
                out.raw(" ");
                out.raw(item.bytes[0..selector_len]);
                out.raw("\n");
                if (item.kind.places()) markup_lines_model(out, item.bytes[end..], "data: +");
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

/// Markup a data line a line of it, cut at CR LF, CR or LF: the first
/// `first`, the rest `+`, the line after one space, none for an empty
/// line.
fn markup_lines_model(out: *ModelOut, markup: []const u8, first: []const u8) void {
    var start: usize = 0;
    // Bounded: a line for each line break, and the last.
    for (0..markup.len + 1) |line_index| {
        const end = std.mem.indexOfAnyPos(u8, markup, start, "\r\n");
        const line = markup[start .. end orelse markup.len];
        out.raw(if (line_index == 0) first else "data: +");
        if (line.len > 0) {
            out.raw(" ");
            out.raw(line);
        }
        out.raw("\n");
        const at = end orelse break;
        const crlf = markup[at] == '\r' and at + 1 < markup.len and markup[at + 1] == '\n';
        start = at + @as(usize, if (crlf) 2 else 1);
    } else unreachable;
}

/// A navigation's document: the html items as they are, inside the
/// document that loads the engine unless their markup begins (after
/// spaces, tabs and line breaks, in any case) with `<!doctype` or
/// `<html`; then the inert answer script, its stamp, ` live` for a live
/// page, and each js or signals item a line of its kind and bytes. A list
/// that places or removes is never a document's (`items_unplaceable`):
/// measured here, as `engine_measure` measures every list, its
/// placements and removals are left out.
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
        if (item.kind.targets()) continue;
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
pub fn engine_sizes(form: AnswerForm, live: bool, items: []const ModelItem) struct {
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
        .stream_event => return .{ .size = event.len, .event = event.len },
        .page => unreachable,
    }
}
