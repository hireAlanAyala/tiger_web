//! Streams fuzzer: live-update streams through the real server, many
//! tabs of many visitors at once, checked against what a browser may be
//! sent (`docs/internal/decision-live-updates.md`).
//!
//! The setup. A whole server (`ServerType` over `SimIO`, SQLite in a
//! file, a write-ahead log), in `tiger-fuzz-sidecar`, compiled with the
//! sidecar simulation's project. One row (`products`, account 0) is what
//! every stream's page reads (`get_product_inventory`, live in this
//! project); every write adds one to its version, so the version names
//! the database's state. Writes come from requests (`transfer_inventory`,
//! whose answer may also sign its visitor in as a new user or out, revoke
//! a user another visitor has, or revoke one and sign in as it) and
//! from another SQLite connection, as the `sqlite3` tool would write
//! (`PRAGMA data_version`).
//!
//! The watchers, up to 120, are browser tabs of up to 24 visitors (many
//! tabs share a visitor), each asking for a stream with its visitor's
//! cookie: the browser's (updated when a session change's answer arrives)
//! or, sometimes, the one before the visitor's last change (a tab that
//! asked before the new cookie arrived). Each ask names its tab and a
//! number of its own in the query string, so the simulated sidecar knows
//! whose render each CALL is, and its page names the visitor and user its
//! CALL carried, the version it read, and the ask. A seed is crowded
//! (more tabs than the server's places) or not (more tabs than one
//! visitor's places). Tabs go away (open, while asking, or while the
//! server ends their connection), send a byte on an open stream or on
//! one being ended, send one right after their request, stop reading for
//! a while, and ask again.
//!
//! The oracle, from what a tab is sent, the model's version and session
//! changes (read from the log), and which tabs could or must hold a
//! place (from the tabs' own states, sampled around every tick):
//!
//! - every event is the page of the tab's own ask, visitor and user, of
//!   a version no older than the ask and newer than its last event (an
//!   unchanged page is not sent), and older than any session change of
//!   its visitor committed after its stream was seen open;
//! - a session change ends every open stream of its visitor in the tick
//!   it commits; a revoke ends every open stream whose page names its
//!   user, of any visitor, in the tick it commits;
//! - a page names the user its cookie names, or nobody when a revoke
//!   committed before the ask covers the cookie (its stamp at or before
//!   the cutoff), either one when the revoke committed while asking; a
//!   page naming nobody for a revoked cookie is no older than the revoke;
//! - a request whose cookie a revoke covers is answered with a cookie
//!   that names nobody; one no revoke covers, with none (unless its own
//!   answer signs in or out); a sign-in is stamped after every cutoff;
//! - a stream opened while four other tabs of its visitor, or 64 tabs,
//!   held a stream throughout, is a failure; so is a refusal for no
//!   place while fewer than four of its visitor's, and fewer than 64 in
//!   all, could have held one;
//! - for 5 s after a session change, an ask of that visitor whose cookie
//!   names another user than the one just set is refused, before any
//!   CALL, with a retry of about 1 s; one past the window, or with that
//!   user, is not;
//! - a refusal is the headers, one retry chunk and the terminating
//!   chunk, and a stream the server ends is whole events and the
//!   terminating chunk: cut short only for a tab that stopped reading,
//!   200 ms after the server began to end it, or that sent a byte; a tab
//!   that leaves while it is ended frees its connection;
//! - a first page not given (a retry after a CALL) has a cause: the
//!   sidecar answered failure, went away, or the visitor's session
//!   changed;
//! - a byte after the request, or on an open stream, ends it within a
//!   few ticks;
//! - when nothing more commits but a last write from the other
//!   connection, every stream still open is sent the page of that write.
//!
//! The harness is kept apart from `mutation_turn_fuzz.zig`, whose model
//! is the commit order of many writers: here the writes are blind
//! increments, and the subject is the streams' bookkeeping
//! (`server_streams.zig`, `live.zig`) as a browser sees it.

const std = @import("std");
const test_paths = @import("framework/testing/paths.zig");
const assert = std.debug.assert;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;
const fuzz = @import("fuzz_lib.zig");
const protocol = @import("framework/protocol.zig");
const constants = @import("framework/constants.zig");
const shm_process = @import("framework/shm_process.zig");
const sse = @import("framework/sse.zig");
const time_mod = @import("framework/time.zig");
const wal_mod = @import("framework/wal.zig");
const App = @import("app.zig");
const project = @import("project");
const sim_io = @import("sim_io.zig");
const auth = @import("framework/auth.zig");
const SimIO = sim_io.SimIO;
const Trace = @import("trace.zig");

const Storage = App.Storage;
const Server = @import("framework/server.zig").ServerType(App, SimIO, Storage);
const Connection = @typeInfo(@FieldType(Server, "connections")).pointer.child;
const StateMachine = App.StateMachineWithType(Storage);
const EntryHeader = wal_mod.EntryHeader;

const log = std.log.scoped(.fuzz);

/// Comptime: the checksum walks the operations' names.
const registry_checksum = protocol.registry_checksum(App.Operation);

const sidecar_client: usize = 0;
/// The clients that send writes: every SimIO client of large buffers
/// but the sidecar's, client `i` on connection `i + 1`.
const clients_max: u8 = SimIO.clients_large - 1;
const http_listen_fd: SimIO.fd_t = 1;
const sidecar_listen_fd: SimIO.fd_t = 2;

/// The tabs: SimIO's clients of small buffers, from the first.
const watchers_max: u8 = 120;
const watcher_client_first: usize = SimIO.client_small_first;
const visitors_max: u8 = 24;
/// The session changes kept per visitor, for a first page's check.
const changes_kept: u8 = 16;
/// The changes of all visitors kept, by tick, for the window's list.
const change_ticks_kept: u32 = 256;

const per_visitor_max = constants.live_streams_per_visitor_max;
const streams_max = constants.live_streams_max;
const window_ticks = constants.live_session_window_ticks;
const hold_ticks = constants.live_ending_hold_ticks;

/// What one request may take, in ticks, before the server is stuck.
const request_ticks_max: u32 = 2 * constants.sidecar_response_timeout_ticks + 200;
/// What an ask may take: it may wait for one of two slots behind the
/// first renders of many others.
const ask_ticks_max: u32 = 4 * request_ticks_max;
/// The ticks the server takes to act on what a client did (it left, or
/// sent a byte): its receive completes at the next tick, and a send in
/// flight fails at the one after.
const prompt_ticks: u32 = 4;
/// A request's place in the ring is taken again only after this many
/// more: more than can start while it is in flight (one per client per
/// tick, for as long as a request may take).
const requests_max: u32 = 1 << 16;

comptime {
    assert(watcher_client_first + watchers_max <= SimIO.max_clients);
    // Every tab and client has a connection: accepts never wait.
    assert(clients_max + watchers_max <= constants.connections_max);
    // A crowded seed has more tabs than places, each visitor more tabs
    // than its own places.
    assert(watchers_max > streams_max);
    assert(visitors_max * per_visitor_max > streams_max);
    assert(watchers_max >= visitors_max * (per_visitor_max + 1));
    assert(streams_max / per_visitor_max * 5 / 4 * (per_visitor_max + 1) <= watchers_max);
    assert(window_ticks > 4 * prompt_ticks);
    assert(hold_ticks > 2);
    assert(requests_max > 4 * request_ticks_max * clients_max);
    assert(App.is_live(project.live_operation_account));
    assert(project.live_operation_account == .get_product_inventory);
    assert(!App.is_live(.transfer_inventory));
}

/// The most data a RESULT carries.
const answer_max: u32 = Server.handle_answer_max;
const page_max = 256;

/// The high 64 bits, as the other fuzzers of this project take ids.
fn account_id(index: u8) u128 {
    assert(index < 2);
    return @as(u128, index + 1) << 64;
}

fn visitor_id(index: u8) u128 {
    assert(index < visitors_max);
    return 0x5700 + @as(u128, index);
}

/// Every write: one more on the row's version, and the request's tag.
const write_sql = "UPDATE products SET version = version + 1, description = ?2 WHERE id = ?1";
const outside_sql = "UPDATE products SET version = version + 1 WHERE id = ?1;";

/// A stream's page: who its CALL named, the version it read, and the
/// ask (tab and number) its path named.
fn stream_page(
    buffer: *[page_max]u8,
    visitor: u128,
    user: u128,
    version: i64,
    watcher: u8,
    nonce: u32,
) []const u8 {
    assert(visitor != 0);
    assert(version >= 1);
    return std.fmt.bufPrint(buffer, "<div>{x}|{x}|{d}|{d}.{d}</div>", .{
        visitor, user, version, watcher, nonce,
    }) catch unreachable;
}

fn request_page(buffer: *[page_max]u8, tag: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "<div>ok {x:0>16}</div>", .{tag}) catch unreachable;
}

const Encoder = struct {
    buffer: []u8,
    len: u32 = 0,

    fn int(encoder: *Encoder, comptime T: type, value: T) void {
        std.mem.writeInt(T, encoder.buffer[encoder.len..][0..@sizeOf(T)], value, .big);
        encoder.len += @sizeOf(T);
    }

    fn bytes(encoder: *Encoder, value: []const u8) void {
        stdx.copy_disjoint(.exact, u8, encoder.buffer[encoder.len..][0..value.len], value);
        encoder.len += @intCast(value.len);
    }

    fn value_text(encoder: *Encoder, text: []const u8) void {
        encoder.int(u8, @intFromEnum(protocol.TypeTag.text));
        encoder.int(u16, @intCast(text.len));
        encoder.bytes(text);
    }

    /// 32 lowercase hex digits, as the server gives a sidecar an id.
    fn value_hex(encoder: *Encoder, value: u128) void {
        var hex: [32]u8 = undefined;
        stdx.write_uuid_to_buf(&hex, value);
        encoder.value_text(&hex);
    }

    fn written(encoder: *const Encoder) []const u8 {
        return encoder.buffer[0..encoder.len];
    }
};

// =====================================================================
// The model: the row's version, the visitors' sessions.
// =====================================================================

const Session = union(enum) {
    none,
    sign_in: u128,
    sign_out,
    revoke: u128,
    revoke_sign_in: u128,
};

/// A revoke committed: its user, its cutoff (from its log entry) and
/// the version its commit made. Cookies stamped at or before the cutoff
/// name nobody from then on.
const Revoke = struct { user: u128, before_ms: i64, version: i64 };
const revokes_max: u32 = 512;

/// What a cookie names once resolved, as the model can tell: a user (or
/// nobody), or either the cookie's user or nobody, when a revoke that
/// covers it committed around its request.
const Resolved = union(enum) { user: u128, either };

/// A session change committed: the version its commit made, the user it
/// set, and the tick it committed in.
const Change = struct { version: i64, user: u128, tick: u64 };

const Visitor = struct {
    /// The user the browser's cookie names: the last one a response set,
    /// and the time that cookie is stamped with.
    browser_user: u128,
    browser_issued_ms: i64,
    /// The user the server set last, and the one before.
    user: u128,
    user_before: u128,
    changes: u64,
    /// The last `changes_kept`: change `c` (from zero) at `c % changes_kept`.
    ring: [changes_kept]Change,

    fn latest(visitor: *const Visitor) ?Change {
        if (visitor.changes == 0) return null;
        return visitor.ring[(visitor.changes - 1) % changes_kept];
    }
};

// =====================================================================
// Requests, clients and tabs.
// =====================================================================

const Request = struct {
    tag: u64,
    visitor: u8,
    /// The session change its answer carried, once the sidecar answered.
    session: Session = .none,
    /// The cookie it sent, and the revokes committed when it was sent.
    cookie_user: u128 = 0,
    cookie_issued_ms: i64 = 0,
    sent_revokes: u32 = 0,
    /// The newest cutoff when its commit was read: a sign-in's cookie is
    /// stamped after it.
    stamp_floor_ms: i64 = 0,
    /// The version its commit made, once the log has it.
    commit: ?i64 = null,
    answered: bool = false,

    const body_head = "{\"tag\":\"";
    const body_tail = "\"}";
    const body_len = body_head.len + 32 + body_tail.len;

    fn body(request: *const Request, buffer: *[body_len]u8) []const u8 {
        stdx.copy_disjoint(.exact, u8, buffer[0..body_head.len], body_head);
        stdx.write_uuid_to_buf(buffer[body_head.len..][0..32], request.tag);
        stdx.copy_disjoint(.exact, u8, buffer[body_head.len + 32 ..], body_tail);
        return buffer;
    }
};

const Client = struct {
    state: enum { connecting, idle, waiting },
    visitor: u8,
    tag: u64,
    sent_tick: u64,
};

/// A browser tab that keeps a stream of the row's page open.
const Watcher = struct {
    visitor: u8,
    state: State,
    /// While `.idle`: when it connects to ask again.
    wake_tick: u64,
    /// The connection of its ask, for the server's side of it.
    fd: SimIO.fd_t,

    // The ask.
    nonce: u32,
    /// The user its cookie names, and the cookie's stamp.
    user: u128,
    issued_ms: i64,
    /// The revokes committed when it asked.
    ask_revokes: u32,
    /// The user its first page named: what the server resolved the
    /// cookie to, and what every later page names.
    user_called: u128,
    /// A byte was sent right after its request.
    pipelined: bool,
    ask_tick: u64,
    ask_version: i64,
    /// Its visitor's session changes and the sidecar's processes when it
    /// asked: a change of either while it is answered makes the answer
    /// ambiguous.
    ask_changes: u64,
    ask_epoch: u64,
    /// The CALLs of the ask seen, those not answered yet, and the tick
    /// of the last taken, answered or dropped: while a render runs, or
    /// its end is still to be read by the server, it may hold a place.
    calls: u32,
    calls_pending: u8,
    call_tick: u64,
    /// The sidecar answered a CALL of the ask with failure.
    failure_answered: bool,
    /// Around every tick while asking: the most tabs that could hold a
    /// place, its visitor's other tabs and all others, and the fewest
    /// that held one throughout the tick.
    others_maybe_max: u32,
    all_maybe_max: u32,
    others_held_min: u32,
    all_held_min: u32,
    /// Holds a stream, sampled before the tick: `held`.
    held_before: bool,

    // Open.
    /// The version of its last event.
    version: i64,
    events: u64,
    open_tick: u64,
    /// The version of the first session change of its visitor that
    /// must have ended the stream: no event of it is as new.
    change_limit: i64,

    // Refused.
    retry_tick: u64,

    /// The terminating chunk was read: the server ended it, whole.
    ended_whole: bool,
    /// The tab stopped reading at some time of this connection, and
    /// reads again at this tick, if it does not now.
    stalled: bool,
    stalled_until: ?u64,

    /// The tick after which the answer's first chunk was whole, and the
    /// one after which the server's end of the connection was seen:
    /// looked at after every tick (`answers_observe`), for a step may run
    /// many (`sidecar_replace`).
    answer_tick: ?u64,
    closed_tick: ?u64,

    // What the tab did.
    left_tick: ?u64,
    byte_tick: ?u64,

    const State = enum {
        /// Not connected: waits for `wake_tick`.
        idle,
        connecting,
        /// Asked; its answer not read whole yet.
        asking,
        /// Its stream's first page read: events follow.
        open,
        /// Told to retry: the terminating chunk is read, or to come.
        refused,
        /// Ended, or left: the server's side of it not over yet.
        draining,
    };
};

// =====================================================================
// What a seed chooses.
// =====================================================================

const Swarm = struct {
    /// More tabs than the server's places, or than one visitor's.
    crowded: bool,
    clients_count: u8,
    watchers_count: u8,
    visitors_count: u8,
    /// The most ticks a CALL waits for its answer.
    delay_ticks_max: u32,
    /// The most ticks a tab waits before it asks again.
    wait_ticks_max: u32,
    /// How often an idle client sends a write, each step.
    send: PRNG.Ratio,
    /// Of a write's answer: a session change.
    session: PRNG.Ratio,
    /// Of a write's answer: the handler threw.
    handle_fails: PRNG.Ratio,
    /// Of a stream render's answer: the handler threw.
    stream_fails: PRNG.Ratio,
    /// Each step: the sidecar process ends, another starts.
    sidecar_restart: PRNG.Ratio,
    /// Each step: a write from another connection.
    outside_write: PRNG.Ratio,
    /// Of an ask after a session change: the cookie of before it.
    stale: PRNG.Ratio,
    /// Of an ask: a byte right after its request.
    pipelined: PRNG.Ratio,
    /// Of an ask, and each step of an open stream: the tab stops
    /// reading, for up to twice what the server waits to end it.
    stall: PRNG.Ratio,
    /// Each step: a tab goes away; one whose connection the server is
    /// ending goes away, or sends a byte; one sends a byte on its stream.
    leave: PRNG.Ratio,
    ending_leave: PRNG.Ratio,
    byte: PRNG.Ratio,

    fn init(prng: *PRNG) Swarm {
        const crowded = prng.boolean();
        // Crowded: every tab, and visitors enough that their places
        // pass the server's by a quarter, five tabs or more each.
        const visitors_count = if (crowded)
            prng.range_inclusive(u8, streams_max / per_visitor_max * 5 / 4, visitors_max)
        else
            prng.range_inclusive(u8, 1, 4);
        const watchers_min: u8 = visitors_count * (per_visitor_max + 2);
        const watchers_count = if (crowded)
            watchers_max
        else
            prng.range_inclusive(u8, watchers_min, watchers_min + 8);
        return .{
            .crowded = crowded,
            .clients_count = prng.range_inclusive(u8, 2, clients_max),
            .watchers_count = watchers_count,
            .visitors_count = visitors_count,
            .delay_ticks_max = ([_]u32{ 0, 1, 4, 20 })[prng.int_inclusive(u8, 3)],
            .wait_ticks_max = ([_]u32{ 0, 20, 100, 400 })[prng.int_inclusive(u8, 3)],
            .send = ratio_choose(prng, .{ 2, 4, 10 }),
            .session = ratio_choose(prng, .{ 3, 6, 12 }),
            .handle_fails = ratio_choose(prng, .{ 10, 20, 1_000_000 }),
            .stream_fails = ratio_choose(prng, .{ 10, 50, 1_000_000 }),
            .sidecar_restart = ratio_choose(prng, .{ 300, 2_000, 1_000_000 }),
            .outside_write = ratio_choose(prng, .{ 10, 30, 100 }),
            .stale = ratio_choose(prng, .{ 2, 3, 4 }),
            .pipelined = ratio_choose(prng, .{ 10, 20, 50 }),
            .leave = ratio_choose(prng, .{ 20, 50, 200 }),
            .stall = ratio_choose(prng, .{ 5, 10, 20 }),
            .ending_leave = ratio_choose(prng, .{ 20, 40, 80 }),
            .byte = ratio_choose(prng, .{ 20, 50, 200 }),
        };
    }
};

/// One in one of these.
fn ratio_choose(prng: *PRNG, denominators: [3]u64) PRNG.Ratio {
    return PRNG.ratio(1, denominators[prng.int_inclusive(u8, 2)]);
}

const Stats = struct {
    requests: u64 = 0,
    /// Requests answered and streams opened: the events of a run. Not
    /// refusals, which a crowded seed has many of each tick.
    done: u64 = 0,
    commits: u64 = 0,
    sign_ins: u64 = 0,
    revokes: u64 = 0,
    /// Open streams ended by a revoke of their page's user, and pages
    /// and responses that named nobody for a revoked cookie.
    ended_revoke: u64 = 0,
    resolved_revoked: u64 = 0,
    sign_outs: u64 = 0,
    outside_writes: u64 = 0,
    handle_failures: u64 = 0,
    stream_failures: u64 = 0,
    sidecar_restarts: u64 = 0,
    kills: u64 = 0,
    asks: u64 = 0,
    stale_asks: u64 = 0,
    pipelined_asks: u64 = 0,
    /// Answers to asks, by what they were.
    streams_opened: u64 = 0,
    refused_visitor: u64 = 0,
    refused_all: u64 = 0,
    refused_session: u64 = 0,
    /// Told to retry for no place or for a first page not given, which
    /// could not be told apart.
    retried_unknown: u64 = 0,
    first_pages_not_given: u64 = 0,
    /// Ended before any answer, or within one: a byte after the request.
    answers_cut: u64 = 0,
    stream_events: u64 = 0,
    heartbeats: u64 = 0,
    /// Open streams ended by their visitor's session change.
    ended_session: u64 = 0,
    ended_byte: u64 = 0,
    ended_pipelined: u64 = 0,
    /// Ended by the server for another reason (its lifetime, failures).
    ended_other: u64 = 0,
    /// Refusals and streams the server ended, read to the terminating
    /// chunk, and those cut before it at the end of their hold.
    ended_whole: u64 = 0,
    holds_cut: u64 = 0,
    /// Tabs that left, or sent a byte, while the server ended their
    /// connection.
    ending_leaves: u64 = 0,
    ending_bytes: u64 = 0,
    stalls: u64 = 0,
    stream_leaves: u64 = 0,
    ask_leaves: u64 = 0,
    /// Watchers open at the end, each shown the last write.
    final_checked: u64 = 0,
};

/// A CALL the sidecar has seen and not answered yet: one per slot. The
/// tab whose render it is, if a stream's.
const PendingCall = struct { assignment: u64, due_tick: u64, watcher: ?u8 };

const Env = struct {
    allocator: std.mem.Allocator,
    prng: PRNG,
    swarm: Swarm,

    io: SimIO,
    time_sim: time_mod.TimeSim,
    storage: Storage,
    /// Another connection to the database, as the `sqlite3` tool.
    outside: Storage,
    sm: StateMachine,
    tracer: Trace.Tracer,
    wal: App.Wal,
    server: Server,
    wal_fd: std.posix.fd_t,
    wal_offset: u64,
    wal_entry: []u8,

    /// The row's version: the model.
    version: i64,
    visitors: [visitors_max]Visitor,
    /// The ticks of the last `change_ticks_kept` changes of all visitors.
    change_ticks: [change_ticks_kept]u64,
    changes: u64,
    user_next: u128,
    revokes: [revokes_max]Revoke,
    revokes_count: u32,

    requests: []Request,
    tag_next: u64,
    clients: [clients_max]Client,
    watchers: [watchers_max]Watcher,
    nonce_next: u32,
    /// Idle tabs ask again when their time comes; with `asks_last`,
    /// once more and no more.
    wake: bool,
    asks_last: bool,

    /// The simulated sidecar process: its id, the last CALL it saw in
    /// each slot, the one it has yet to answer there, and how many
    /// processes have gone (`Watcher.ask_epoch`).
    process: u64,
    holders: [Server.pipeline_slots_max]shm_process.Holder,
    pending: [Server.pipeline_slots_max]?PendingCall,
    /// The process's own copy of the CALL it reads: never shared memory.
    call_buf: [protocol.frame_max]u8,
    epoch: u64,

    /// Ticks since the start: the fuzzer's clock.
    ticks: u64,
    answer: []u8,
    stats: Stats,

    dir_buf: [test_paths.path_max]u8,
    dir_len: usize,
    db_path_buf: [160]u8,
    wal_path_buf: [160]u8,
};

const FuzzArgs = fuzz.FuzzArgs;

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    const events_max = args.events_max orelse 2_000;

    const env = try allocator.create(Env);
    defer allocator.destroy(env);

    try env_init(env, allocator, args.seed);
    defer env_deinit(env);

    sidecar_connect(env);
    while (env.stats.done < events_max) step(env, true);
    finish(env);

    stats_log(env);
    reach_check(env, events_max);
}

fn stats_log(env: *const Env) void {
    const stats = &env.stats;
    const swarm = &env.swarm;
    log.info("streams fuzz: crowded={} watchers={d} visitors={d} clients={d} requests={d} " ++
        "done={d} commits={d} sign_ins={d} sign_outs={d} outside_writes={d} " ++
        "handle_failures={d} stream_failures={d} sidecar_restarts={d} kills={d}", .{
        swarm.crowded,          swarm.watchers_count, swarm.visitors_count,  swarm.clients_count,
        stats.requests,         stats.done,           stats.commits,         stats.sign_ins,
        stats.sign_outs,        stats.outside_writes, stats.handle_failures, stats.stream_failures,
        stats.sidecar_restarts, stats.kills,
    });
    log.info("streams fuzz: asks={d} stale={d} pipelined={d} opened={d} refused_visitor={d} " ++
        "refused_all={d} refused_session={d} retried_unknown={d} first_pages_not_given={d} " ++
        "answers_cut={d} events={d} heartbeats={d}", .{
        stats.asks,            stats.stale_asks,      stats.pipelined_asks,
        stats.streams_opened,  stats.refused_visitor, stats.refused_all,
        stats.refused_session, stats.retried_unknown, stats.first_pages_not_given,
        stats.answers_cut,     stats.stream_events,   stats.heartbeats,
    });
    log.info("streams fuzz: ended_session={d} ended_byte={d} ended_pipelined={d} " ++
        "ended_other={d} ended_whole={d} holds_cut={d} ending_leaves={d} ending_bytes={d} " ++
        "stalls={d} stream_leaves={d} ask_leaves={d} final_checked={d}", .{
        stats.ended_session, stats.ended_byte,   stats.ended_pipelined,
        stats.ended_other,   stats.ended_whole,  stats.holds_cut,
        stats.ending_leaves, stats.ending_bytes, stats.stalls,
        stats.stream_leaves, stats.ask_leaves,   stats.final_checked,
    });
    log.info("streams fuzz: revokes={d} ended_revoke={d} resolved_revoked={d}", .{
        stats.revokes,
        stats.ended_revoke,
        stats.resolved_revoked,
    });
}

/// Each path the fuzzer is for was taken, once a run is long enough
/// for it: a generator that stops reaching one tests nothing there.
fn reach_check(env: *const Env, events_max: u64) void {
    const stats = &env.stats;
    assert(stats.done >= events_max);
    assert(stats.commits >= stats.sign_ins + stats.sign_outs + stats.outside_writes);
    assert(stats.final_checked > 0);
    assert(stats.outside_writes > 0);
    if (events_max < 2_000) return;
    const paths = [_]struct { []const u8, u64 }{
        .{ "streams opened", stats.streams_opened },
        .{ "stream events", stats.stream_events },
        .{ "refusals for the visitor's places", stats.refused_visitor },
        .{ "refusals for a session change", stats.refused_session },
        .{ "stale cookies", stats.stale_asks },
        .{ "streams ended by a session change", stats.ended_session },
        .{ "ends read to the terminating chunk", stats.ended_whole },
        .{ "holds cut", stats.holds_cut },
        .{ "tabs that left while being ended", stats.ending_leaves },
        .{ "bytes while being ended", stats.ending_bytes },
        .{ "streams ended by a byte", stats.ended_byte },
        .{ "bytes after a request", stats.pipelined_asks },
        .{ "sign-ins", stats.sign_ins },
        .{ "sign-outs", stats.sign_outs },
        .{ "revokes", stats.revokes },
    };
    for (paths) |path| {
        if (path[1] == 0) std.debug.panic("streams fuzz: no {s} in {d} events", .{
            path[0],
            stats.done,
        });
    }
    if (env.swarm.crowded and stats.refused_all == 0) std.debug.panic(
        "streams fuzz: crowded, and no refusal for the server's places in {d} events",
        .{stats.done},
    );
}

fn env_init(env: *Env, allocator: std.mem.Allocator, seed: u64) !void {
    env.allocator = allocator;
    env.prng = PRNG.from_seed(seed);
    env.swarm = Swarm.init(&env.prng);
    env.version = 1;
    env.changes = 0;
    env.change_ticks = @splat(0);
    env.user_next = 0x100;
    env.revokes_count = 0;
    env.tag_next = 1;
    env.nonce_next = 1;
    env.wake = true;
    env.asks_last = false;
    env.process = 0x7100;
    env.holders = @splat(.{});
    env.pending = @splat(null);
    env.epoch = 0;
    env.ticks = 0;
    env.stats = .{};
    for (&env.visitors) |*visitor| visitor.* = .{
        .browser_user = 0,
        .browser_issued_ms = sim_io.cookie_issued_ms,
        .user = 0,
        .user_before = 0,
        .changes = 0,
        .ring = undefined,
    };
    for (&env.clients, 0..) |*client, index| client.* = .{
        .state = .connecting,
        .visitor = @intCast(index % env.swarm.visitors_count),
        .tag = 0,
        .sent_tick = 0,
    };
    for (&env.watchers, 0..) |*watcher, index| watcher_init(env, watcher, @intCast(index));

    env.answer = try allocator.alloc(u8, answer_max);
    errdefer allocator.free(env.answer);
    env.requests = try allocator.alloc(Request, requests_max);
    errdefer allocator.free(env.requests);
    for (env.requests) |*request| request.tag = 0;
    env.wal_entry = try allocator.alloc(u8, @sizeOf(EntryHeader) + wal_mod.body_max);
    errdefer allocator.free(env.wal_entry);

    try server_init(env, seed);
}

fn watcher_init(env: *Env, watcher: *Watcher, index: u8) void {
    watcher.* = .{
        .visitor = @intCast(index % env.swarm.visitors_count),
        .state = .idle,
        .wake_tick = env.prng.int_inclusive(u64, 20),
        .fd = 0,
        .nonce = 0,
        .user = 0,
        .issued_ms = sim_io.cookie_issued_ms,
        .ask_revokes = 0,
        .user_called = 0,
        .pipelined = false,
        .ask_tick = 0,
        .ask_version = 0,
        .ask_changes = 0,
        .ask_epoch = 0,
        .calls = 0,
        .calls_pending = 0,
        .call_tick = 0,
        .failure_answered = false,
        .others_maybe_max = 0,
        .all_maybe_max = 0,
        .others_held_min = 0,
        .all_held_min = 0,
        .held_before = false,
        .version = 0,
        .events = 0,
        .open_tick = 0,
        .change_limit = std.math.maxInt(i64),
        .retry_tick = 0,
        .ended_whole = false,
        .stalled = false,
        .stalled_until = null,
        .answer_tick = null,
        .closed_tick = null,
        .left_tick = null,
        .byte_tick = null,
    };
}

fn server_init(env: *Env, seed: u64) !void {
    const dir = test_paths.temporary_seeded(&env.dir_buf, "streams_fuzz", seed, "");
    env.dir_len = dir.len;
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    const db_path = try std.fmt.bufPrintZ(&env.db_path_buf, "{s}/app.db", .{dir});
    const wal_path = try std.fmt.bufPrintZ(&env.wal_path_buf, "{s}/app.db.wal", .{dir});

    env.storage = try Storage.init(db_path);
    for (0..2) |index| {
        var id_hex: [32]u8 = undefined;
        stdx.write_uuid_to_buf(&id_hex, account_id(@intCast(index)));
        assert(env.storage.execute(
            "INSERT INTO products (id, name, inventory) VALUES (?1, 'account', 100);",
            .{@as([]const u8, &id_hex)},
        ));
    }
    assert(version_read(env) == env.version);
    env.outside = try Storage.init(db_path);

    env.io.init_in_place(env.prng.int(u64));
    env.io.send_now_fault_probability = PRNG.ratio(env.prng.int_inclusive(u64, 3), 4);
    env.time_sim = time_mod.init_time(.{});
    env.sm = StateMachine.init(&env.storage, 0, sim_io.test_key);
    env.tracer = try Trace.Tracer.init(env.allocator, env.time_sim.time(), .{});

    var pending_index = App.Wal.PendingIndex{};
    env.wal = try App.Wal.open(wal_path, &pending_index, &env.storage, env.prng.int(u128) | 1);
    env.wal_fd = try std.posix.open(wal_path, .{ .ACCMODE = .RDONLY }, 0);
    // Past the log's root: every entry from here on is a commit.
    env.wal_offset = @intCast((try std.posix.fstat(env.wal_fd)).size);
    env.server = try Server.init(
        env.allocator,
        &env.io,
        &env.sm,
        &env.tracer,
        http_listen_fd,
        env.time_sim.time(),
        &env.wal,
        pending_index,
    );
    env.server.wire_connections();
    try env.server.wire_sidecar_test(env.allocator);
    env.server.sidecar_bus.listen_fd = sidecar_listen_fd;
    // The fuzzer is the server's owner: it tells the server of each
    // sidecar process it starts (in `sidecar_connect`), and the server
    // pairs no other, and asks its kill by its id.
    Server.Processes.supervised_enable(&env.server);
    for (0..env.swarm.clients_count) |index| {
        env.io.connect_client(index + 1, http_listen_fd);
    }
}

fn env_deinit(env: *Env) void {
    if (env.io.clients[sidecar_client].connected) env.io.disconnect_client(sidecar_client);
    for (0..request_ticks_max) |_| {
        if (bus_connections_closed(env)) break;
        tick(env);
    } else @panic("streams fuzz: the sidecar's connection did not close");
    env.server.deinit(env.allocator);
    env.tracer.deinit(env.allocator);
    std.posix.close(env.wal_fd);
    env.wal.deinit();
    env.outside.deinit();
    env.storage.deinit();
    std.fs.cwd().deleteTree(env.dir_buf[0..env.dir_len]) catch {};
    env.allocator.free(env.wal_entry);
    env.allocator.free(env.requests);
    env.allocator.free(env.answer);
}

// =====================================================================
// The driver.
// =====================================================================

/// One tick of the server, then everything the fuzzer does in it: the
/// log's new commits into the model, the database against it, what the
/// clients and tabs were sent, faults, the sidecar's answers, and the
/// next writes and asks. Commits are taken before what was sent: a
/// session change ends its visitor's streams in the tick it commits.
fn step(env: *Env, send: bool) void {
    tick(env);
    sidecar_ensure(env);
    commits_take(env);
    database_check(env);
    clients_poll(env);
    watchers_poll(env);
    if (send) faults_maybe(env);
    calls_take(env);
    calls_answer(env);
    if (send) clients_send(env);
}

/// A tick, with the places sampled around it (`places_sample`,
/// `held_sample`): every tick the server runs, the fuzzer's own in
/// `sidecar_replace` too, is in the asks' bounds.
fn tick(env: *Env) void {
    places_sample(env);
    env.server.tick();
    kills_take(env);
    env.io.run_for_ns(constants.tick_ms * std.time.ns_per_ms);
    kills_take(env);
    env.ticks += 1;
    held_sample(env);
    answers_observe(env);
}

/// After a tick: which asks' first chunk is whole now, and which tabs'
/// connections the server has ended.
fn answers_observe(env: *Env) void {
    for (env.watchers[0..env.swarm.watchers_count], 0..) |*watcher, index| {
        switch (watcher.state) {
            .asking, .open, .refused => {},
            .idle, .connecting, .draining => continue,
        }
        const io_client = &env.io.clients[watcher_client_first + index];
        if (watcher.closed_tick == null and io_client.server_closed) {
            watcher.closed_tick = env.ticks;
        }
        if (watcher.state != .asking or watcher.answer_tick != null) continue;
        const data = io_client.recv_buf[0..io_client.recv_len];
        const header_end = std.mem.indexOf(u8, data, "\r\n\r\n") orelse continue;
        if (chunk_next(data[header_end + 4 ..]) != null) watcher.answer_tick = env.ticks;
    }
}

/// Take the kills the server asked for, as main.zig does.
fn kills_take(env: *Env) void {
    const process = env.server.sidecar_kill_take() orelse return;
    assert(process == env.process);
    assert(env.server.sidecar_kill_take() == null);
    env.stats.kills += 1;
    env.epoch += 1;
}

fn finish(env: *Env) void {
    env.swarm.handle_fails = PRNG.Ratio.zero();
    env.swarm.stream_fails = PRNG.Ratio.zero();
    env.swarm.stall = PRNG.Ratio.zero();
    for (0..4 * request_ticks_max) |_| {
        if (clients_settled(env)) break;
        step(env, false);
    } else @panic("streams fuzz: the requests in flight did not finish");
    env.wake = false;
    watchers_settle(env);
    // Past every session change's window: a cookie of any user opens.
    for (0..window_ticks + 2) |_| step(env, false);
    // Every idle tab asks once more, with its browser's cookie.
    env.swarm.stale = PRNG.Ratio.zero();
    env.swarm.pipelined = PRNG.Ratio.zero();
    env.asks_last = true;
    env.wake = true;
    for (env.watchers[0..env.swarm.watchers_count]) |*watcher| {
        if (watcher.state == .idle) watcher.wake_tick = env.ticks;
    }
    watchers_settle(env);
    watchers_final_check(env);
}

fn watchers_settle(env: *Env) void {
    for (0..2 * ask_ticks_max) |_| {
        if (watchers_settled(env)) break;
        step(env, false);
    } else @panic("streams fuzz: the asks in flight did not finish");
}

fn clients_settled(env: *const Env) bool {
    for (env.clients[0..env.swarm.clients_count]) |*client| {
        if (client.state == .waiting) return false;
    }
    return true;
}

/// Every tab idle, and not about to ask, or open, with nothing of the
/// server's left to read.
fn watchers_settled(env: *Env) bool {
    for (env.watchers[0..env.swarm.watchers_count], 0..) |*watcher, index| {
        switch (watcher.state) {
            .idle => if (env.wake and watcher.wake_tick <= env.ticks) return false,
            .open => if (watcher_io(env, @intCast(index)).recv_len > 0) return false,
            .connecting, .asking, .refused, .draining => return false,
        }
    }
    return true;
}

/// Nothing more commits but one write from the other connection: every
/// stream still open is sent its page. A server that ignored
/// `data_version` would leave them at the version before.
fn watchers_final_check(env: *Env) void {
    outside_write(env);
    const version = env.version;
    const ticks_max = constants.live_backoff_max_ticks + 2 * request_ticks_max +
        constants.live_render_gap_ticks +
        @as(u32, streams_max) * 4 * (env.swarm.delay_ticks_max + 4);
    for (0..ticks_max) |_| {
        if (watchers_current(env, version)) break;
        step(env, false);
    } else {
        for (env.watchers[0..env.swarm.watchers_count], 0..) |*watcher, index| {
            if (watcher.state != .open or watcher.version == version) continue;
            std.debug.panic("streams fuzz: watcher {d} (visitor {d}) last shown version {d} " ++
                "of its stream; the database is at {d} after a write from another connection", .{
                index, watcher.visitor, watcher.version, version,
            });
        }
        @panic("streams fuzz: the streams did not settle");
    }
    assert(env.version == version);
    // No render passed the time limit (every CALL is answered): no
    // refusal was for a pause, whose retry is in a refusal's range.
    assert(env.server.live.streams.pause_ticks(
        @intFromEnum(project.live_operation_account),
    ) == 0);
    for (env.watchers[0..env.swarm.watchers_count]) |*watcher| {
        if (watcher.state == .open) env.stats.final_checked += 1;
    }
}

fn watchers_current(env: *Env, version: i64) bool {
    for (env.watchers[0..env.swarm.watchers_count], 0..) |*watcher, index| {
        switch (watcher.state) {
            .idle => {},
            .open => {
                if (watcher.version != version) return false;
                if (watcher_io(env, @intCast(index)).recv_len > 0) return false;
            },
            .connecting, .asking, .refused, .draining => return false,
        }
    }
    return true;
}

fn faults_maybe(env: *Env) void {
    if (env.prng.chance(env.swarm.sidecar_restart)) {
        env.stats.sidecar_restarts += 1;
        sidecar_replace(env);
    }
    if (env.prng.chance(env.swarm.outside_write)) outside_write(env);
    if (env.prng.chance(env.swarm.leave)) {
        if (watcher_pick(env, &.{ .open, .asking })) |index| watcher_leave(env, index);
    }
    if (env.prng.chance(env.swarm.stall)) {
        if (watcher_pick(env, &.{.open})) |index| watcher_stall(env, index);
    }
    if (env.prng.chance(env.swarm.ending_leave)) {
        if (watcher_ending_pick(env)) |index| {
            env.stats.ending_leaves += 1;
            watcher_leave(env, index);
        }
    }
    if (env.prng.chance(env.swarm.ending_leave)) {
        if (watcher_ending_pick(env)) |index| {
            env.stats.ending_bytes += 1;
            watcher_byte(env, index);
        }
    }
    if (env.prng.chance(env.swarm.byte)) {
        if (watcher_pick(env, &.{.open})) |index| watcher_byte(env, index);
    }
}

/// A tab whose connection the server is ending, its last bytes not all
/// sent, that has not left or sent a byte; null when none is.
fn watcher_ending_pick(env: *Env) ?u8 {
    for (env.watchers[0..env.swarm.watchers_count], 0..) |*watcher, index| {
        switch (watcher.state) {
            .asking, .open, .refused => {},
            .idle, .connecting, .draining => continue,
        }
        if (watcher.byte_tick != null or watcher.pipelined) continue;
        assert(watcher.left_tick == null);
        const connection = connection_of(env, watcher.fd) orelse continue;
        if (connection.state == .ending) return @intCast(index);
    }
    return null;
}

/// The tab stops reading, for up to twice what the server waits for it
/// once it ends its connection (`hold_ticks`).
fn watcher_stall(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    if (watcher.stalled_until != null) return;
    watcher.stalled = true;
    watcher.stalled_until = env.ticks + env.prng.range_inclusive(u32, 1, 2 * hold_ticks);
    env.io.stall_client(watcher_client_first + index, true);
    env.stats.stalls += 1;
}

/// The tab reads again, once its time is over.
fn watcher_stall_poll(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    const until = watcher.stalled_until orelse return;
    if (env.ticks < until) return;
    watcher.stalled_until = null;
    if (watcher.state == .draining or watcher.state == .idle) return;
    env.io.stall_client(watcher_client_first + index, false);
}

/// A tab in one of `states` that has not left or sent a byte, from a
/// random place on; null when none is.
fn watcher_pick(env: *Env, states: []const Watcher.State) ?u8 {
    const count = env.swarm.watchers_count;
    const start = env.prng.int_inclusive(u8, count - 1);
    for (0..count) |offset| {
        const index: u8 = @intCast((start + offset) % count);
        const watcher = &env.watchers[index];
        if (watcher.left_tick != null or watcher.byte_tick != null) continue;
        if (watcher.pipelined) continue;
        for (states) |state| {
            if (watcher.state == state) return index;
        }
    }
    return null;
}

// =====================================================================
// Places: which tabs could, and which must, hold a stream's place.
// =====================================================================

/// The tab may hold a place now: it asks or holds a stream, a render of
/// its ask may be running, or its connection, ended, is not free yet. A
/// refused tab holds none but for a render still running
/// (`ServerStreams.ending_hold`).
fn place_maybe(env: *const Env, watcher: *const Watcher) bool {
    return switch (watcher.state) {
        .asking, .open => true,
        .idle, .connecting, .refused => call_active(env, watcher),
        .draining => call_active(env, watcher) or connection_live(env, watcher.fd),
    };
}

/// The tab holds a stream, and has throughout the tick if it does
/// before and after it: open, not ended by the server (`stream_ended`),
/// and not left or sent a byte, whose end the server is
/// yet to see.
fn held(env: *const Env, index: u8) bool {
    const watcher = &env.watchers[index];
    if (watcher.state != .open) return false;
    if (watcher.left_tick != null or watcher.byte_tick != null) return false;
    if (watcher.pipelined) return false;
    return !stream_ended(env, index);
}

/// The server has ended the open tab's stream: its place let go, and its
/// connection freed, or ending with what is left to send it.
fn stream_ended(env: *const Env, index: u8) bool {
    const io_client = &env.io.clients[watcher_client_first + index];
    if (!io_client.connected or io_client.server_closed) return true;
    const connection = connection_of(env, env.watchers[index].fd) orelse return true;
    return switch (connection.state) {
        .streaming => false,
        .ending, .closing => true,
        .free, .receiving, .ready, .sending, .sending_file, .refusing => unreachable,
    };
}

fn call_active(env: *const Env, watcher: *const Watcher) bool {
    return watcher.calls_pending > 0 or env.ticks <= watcher.call_tick + 2;
}

/// The server's connection of `fd`, while it has one.
fn connection_of(env: *const Env, fd: SimIO.fd_t) ?*const Connection {
    assert(fd > 0);
    for (env.server.connections) |*connection| {
        if (connection.state != .free and connection.fd == fd) return connection;
    }
    return null;
}

fn connection_live(env: *const Env, fd: SimIO.fd_t) bool {
    return connection_of(env, fd) != null;
}

/// Before a tick: the most places the tabs could hold in it (only an
/// ask takes one, and only the fuzzer asks), into each ask's bound; and
/// which hold a stream as it starts.
fn places_sample(env: *Env) void {
    var visitors: [visitors_max]u32 = @splat(0);
    var all: u32 = 0;
    const watchers = env.watchers[0..env.swarm.watchers_count];
    for (watchers, 0..) |*watcher, index| {
        watcher.held_before = held(env, @intCast(index));
        if (!place_maybe(env, watcher)) continue;
        visitors[watcher.visitor] += 1;
        all += 1;
    }
    for (watchers) |*watcher| {
        if (watcher.state != .asking) continue;
        watcher.others_maybe_max = @max(watcher.others_maybe_max, visitors[watcher.visitor] - 1);
        watcher.all_maybe_max = @max(watcher.all_maybe_max, all - 1);
    }
}

/// After a tick: the tabs that held a stream throughout it, into each
/// ask's bound.
fn held_sample(env: *Env) void {
    var visitors: [visitors_max]u32 = @splat(0);
    var all: u32 = 0;
    const watchers = env.watchers[0..env.swarm.watchers_count];
    for (watchers, 0..) |*watcher, index| {
        if (!watcher.held_before) continue;
        if (!held(env, @intCast(index))) continue;
        visitors[watcher.visitor] += 1;
        all += 1;
    }
    for (watchers) |*watcher| {
        if (watcher.state != .asking) continue;
        assert(!watcher.held_before);
        watcher.others_held_min = @min(watcher.others_held_min, visitors[watcher.visitor]);
        watcher.all_held_min = @min(watcher.all_held_min, all);
    }
}

// =====================================================================
// The model: commits from the log, and from the other connection.
// =====================================================================

fn commits_take(env: *Env) void {
    for (0..requests_max) |_| {
        const entry = wal_next(env) orelse return;
        commit_apply(env, entry);
    }
    @panic("streams fuzz: more commits in one step than requests");
}

/// The next entry the server appended, whole; null when there is none.
fn wal_next(env: *Env) ?[]const u8 {
    const stat = std.posix.fstat(env.wal_fd) catch unreachable;
    const size: u64 = @intCast(stat.size);
    assert(size >= env.wal_offset);
    if (size == env.wal_offset) return null;
    assert(size - env.wal_offset >= @sizeOf(EntryHeader));
    var header_bytes: [@sizeOf(EntryHeader)]u8 = undefined;
    const header_read = std.posix.pread(env.wal_fd, &header_bytes, env.wal_offset) catch
        unreachable;
    assert(header_read == header_bytes.len);
    const header = std.mem.bytesToValue(EntryHeader, &header_bytes);
    assert(header.entry_len >= @sizeOf(EntryHeader));
    assert(header.entry_len <= env.wal_entry.len);
    assert(env.wal_offset + header.entry_len <= size);
    const entry = env.wal_entry[0..header.entry_len];
    const read = std.posix.pread(env.wal_fd, entry, env.wal_offset) catch unreachable;
    assert(read == entry.len);
    env.wal_offset += entry.len;
    return entry;
}

/// A write committed: the version goes up by one, and a session change
/// it carried is its visitor's now.
fn commit_apply(env: *Env, entry: []const u8) void {
    const header = std.mem.bytesToValue(EntryHeader, entry[0..@sizeOf(EntryHeader)]);
    assert(header.entry_len == entry.len);
    assert(header.entry_flags == .normal);
    assert(header.dispatch_count == 0);
    assert(header.completes_op == 0);
    assert(header.operation == @intFromEnum(App.Operation.transfer_inventory));
    assert(header.write_count == 1);
    const tag = write_tag(header.body_sections(entry).?);
    const request = request_get(env, tag) orelse std.debug.panic(
        "streams fuzz: the log commits request {d}, which is not in flight",
        .{tag},
    );
    assert(request.commit == null);
    assert(!request.answered);
    env.version += 1;
    request.commit = env.version;
    env.stats.commits += 1;
    const revoked: ?u128 = switch (request.session) {
        .revoke, .revoke_sign_in => |user| user,
        else => null,
    };
    assert(header.revoke == @intFromBool(revoked != null));
    if (revoked) |user| revoke_apply(env, header.revocation(entry).?, user);
    request.stamp_floor_ms = revoke_newest_ms(env);
    switch (request.session) {
        .none, .revoke => {},
        .sign_in, .revoke_sign_in => |user| {
            env.stats.sign_ins += 1;
            visitor_change(env, request.visitor, user);
        },
        .sign_out => {
            env.stats.sign_outs += 1;
            visitor_change(env, request.visitor, 0);
        },
    }
}

/// A revoke committed, in this tick: every stream whose page names its
/// user is over (`stream_ended`) by now, and no event of it may
/// show this version or later.
fn revoke_apply(env: *Env, cutoff: @import("framework/revocations.zig").Cutoff, user: u128) void {
    assert(cutoff.user == user);
    assert(cutoff.before_ms >= revoke_newest_ms(env));
    assert(env.revokes_count < revokes_max);
    env.revokes[env.revokes_count] = .{
        .user = user,
        .before_ms = cutoff.before_ms,
        .version = env.version,
    };
    env.revokes_count += 1;
    env.stats.revokes += 1;
    for (env.watchers[0..env.swarm.watchers_count], 0..) |*watcher, index| {
        if (watcher.state != .open) continue;
        if (watcher.user_called != user) continue;
        watcher.change_limit = @min(watcher.change_limit, env.version);
        if (!stream_ended(env, @intCast(index))) std.debug.panic(
            "streams fuzz: user {x} was revoked at version {d}, and watcher {d}'s stream, " ++
                "whose page names it, open since tick {d}, was not ended",
            .{ user, env.version, index, watcher.open_tick },
        );
        if (watcher.left_tick == null and watcher.byte_tick == null) {
            env.stats.ended_revoke += 1;
        }
    }
}

fn revoke_newest_ms(env: *const Env) i64 {
    if (env.revokes_count == 0) return 0;
    return env.revokes[env.revokes_count - 1].before_ms;
}

/// The first revoke that covers a cookie of `user` stamped at
/// `issued_ms`: its index, or null when none does.
fn revoke_covering(env: *const Env, user: u128, issued_ms: i64) ?u32 {
    if (user == 0) return null;
    for (env.revokes[0..env.revokes_count], 0..) |revoke, index| {
        if (revoke.user == user and issued_ms <= revoke.before_ms) return @intCast(index);
    }
    return null;
}

/// What a cookie sent when `revokes_before` revokes had committed is
/// resolved to: nobody when one of those covers it, either when only a
/// later one does, its user otherwise.
fn cookie_resolved(env: *const Env, user: u128, issued_ms: i64, revokes_before: u32) Resolved {
    const index = revoke_covering(env, user, issued_ms) orelse return .{ .user = user };
    return if (index < revokes_before) .{ .user = 0 } else .either;
}

/// The tag the second parameter of the entry's one write names.
fn write_tag(writes: []const u8) u64 {
    const sql_len = std.mem.readInt(u16, writes[0..2], .big);
    assert(std.mem.eql(u8, writes[2..][0..sql_len], write_sql));
    var pos: usize = 2 + sql_len;
    assert(writes[pos] == 2);
    pos += 1;
    pos = protocol.read_value(writes, pos).?.pos;
    const read = protocol.read_value(writes, pos).?;
    assert(read.pos == writes.len);
    const tag = stdx.parse_uuid(read.value.text).?;
    assert(tag != 0);
    assert(tag <= std.math.maxInt(u64));
    return @intCast(tag);
}

/// A session change committed for `visitor_index`, in this tick: each
/// of its streams seen open is over (`stream_ended`) by now, and no
/// event of it may show this version or later.
fn visitor_change(env: *Env, visitor_index: u8, user: u128) void {
    const visitor = &env.visitors[visitor_index];
    visitor.user_before = visitor.user;
    visitor.user = user;
    visitor.ring[visitor.changes % changes_kept] = .{
        .version = env.version,
        .user = user,
        .tick = env.ticks,
    };
    visitor.changes += 1;
    env.change_ticks[env.changes % change_ticks_kept] = env.ticks;
    env.changes += 1;
    for (env.watchers[0..env.swarm.watchers_count], 0..) |*watcher, index| {
        if (watcher.visitor != visitor_index) continue;
        if (watcher.state != .open) continue;
        if (watcher.change_limit == std.math.maxInt(i64)) watcher.change_limit = env.version;
        if (!stream_ended(env, @intCast(index))) std.debug.panic(
            "streams fuzz: visitor {d}'s session changed at version {d}, and watcher {d}'s " ++
                "stream, open since tick {d}, was not ended",
            .{ visitor_index, env.version, index, watcher.open_tick },
        );
        if (watcher.left_tick == null and watcher.byte_tick == null) {
            env.stats.ended_session += 1;
        }
    }
}

/// The session changes the server's list may hold at `tick`: when near
/// its size, a change may have been dropped, and the window's rule is
/// not certain.
fn session_list_crowded(env: *const Env, tick_now: u64) bool {
    var count: u32 = 0;
    const kept: usize = @intCast(@min(env.changes, change_ticks_kept));
    for (env.change_ticks[0..kept]) |change_tick| {
        if (change_tick + window_ticks + 2 >= tick_now) count += 1;
    }
    return count + 8 >= constants.live_session_changes_max or
        (env.changes >= change_ticks_kept and count + 8 >= change_ticks_kept);
}

/// A write from another connection: the server sees it only by
/// `PRAGMA data_version`.
fn outside_write(env: *Env) void {
    var id_hex: [32]u8 = undefined;
    stdx.write_uuid_to_buf(&id_hex, account_id(0));
    if (!env.outside.execute(outside_sql, .{@as([]const u8, &id_hex)})) {
        @panic("streams fuzz: the other connection's write failed");
    }
    env.version += 1;
    env.stats.outside_writes += 1;
    env.stats.commits += 1;
    assert(version_read(env) == env.version);
}

fn version_read(env: *Env) i64 {
    const Row = struct { version: i64 };
    var id_hex: [32]u8 = undefined;
    stdx.write_uuid_to_buf(&id_hex, account_id(0));
    const rows = env.storage.query_all(
        Row,
        1,
        "SELECT version FROM products WHERE id = ?1 LIMIT 1;",
        .{@as([]const u8, &id_hex)},
    ).?;
    assert(rows.len == 1);
    return rows.slice()[0].version;
}

fn database_check(env: *Env) void {
    const version = version_read(env);
    if (version != env.version) std.debug.panic(
        "streams fuzz: the row's version is {d}, and the model's {d}",
        .{ version, env.version },
    );
}

// =====================================================================
// The clients: writes, some of them session changes.
// =====================================================================

fn request_get(env: *Env, tag: u64) ?*Request {
    assert(tag != 0);
    const request = &env.requests[tag % requests_max];
    if (request.tag != tag) return null;
    return request;
}

fn clients_send(env: *Env) void {
    for (env.clients[0..env.swarm.clients_count], 0..) |*client, index| {
        if (client.state != .idle) continue;
        if (!env.prng.chance(env.swarm.send)) continue;
        request_send(env, @intCast(index));
    }
}

fn request_send(env: *Env, client_index: u8) void {
    const client = &env.clients[client_index];
    assert(client.state == .idle);
    const connection = client_index + 1;
    const io_client = &env.io.clients[connection];
    // A keep-alive connection the server ended while idle.
    if (io_client.server_closed) {
        env.io.connect_client(connection, http_listen_fd);
        client.state = .connecting;
        return;
    }
    const tag = env.tag_next;
    env.tag_next += 1;
    const request = &env.requests[tag % requests_max];
    if (request.tag != 0) assert(request.answered);
    const visitor = &env.visitors[client.visitor];
    request.* = .{
        .tag = tag,
        .visitor = client.visitor,
        .cookie_user = visitor.browser_user,
        .cookie_issued_ms = visitor.browser_issued_ms,
        .sent_revokes = env.revokes_count,
    };

    // SimIO keeps what a connection sent in one buffer: the server read
    // the last request whole before it answered it.
    assert(io_client.accepted);
    assert(io_client.send_pos == io_client.send_len);
    io_client.send_len = 0;
    io_client.send_pos = 0;
    var path_buffer: [128]u8 = undefined;
    var body_buffer: [Request.body_len]u8 = undefined;
    var source_hex: [32]u8 = undefined;
    var target_hex: [32]u8 = undefined;
    stdx.write_uuid_to_buf(&source_hex, account_id(0));
    stdx.write_uuid_to_buf(&target_hex, account_id(1));
    const path = std.fmt.bufPrint(&path_buffer, "/products/{s}/transfer-inventory/{s}", .{
        &source_hex,
        &target_hex,
    }) catch unreachable;
    const cookie = env.io.cookie;
    env.io.cookie = .{ .signed = .{
        .visitor = visitor_id(client.visitor),
        .user = request.cookie_user,
        .issued_ms = request.cookie_issued_ms,
    } };
    env.io.inject_post(connection, path, request.body(&body_buffer));
    env.io.cookie = cookie;
    client.state = .waiting;
    client.tag = tag;
    client.sent_tick = env.ticks;
    env.stats.requests += 1;
}

fn clients_poll(env: *Env) void {
    for (env.clients[0..env.swarm.clients_count], 0..) |*client, index| {
        const connection = index + 1;
        switch (client.state) {
            .connecting => if (env.io.clients[connection].accepted) {
                client.state = .idle;
            },
            .idle => {},
            .waiting => {
                const response = response_complete(env, connection) orelse {
                    if (env.ticks - client.sent_tick > 4 * request_ticks_max) std.debug.panic(
                        "streams fuzz: request {d} took over {d} ticks",
                        .{ client.tag, 4 * request_ticks_max },
                    );
                    continue;
                };
                response_check(env, request_get(env, client.tag).?, response);
                env.stats.done += 1;
                const io_client = &env.io.clients[connection];
                io_client.recv_len = 0;
                if (io_client.server_closed) {
                    env.io.connect_client(connection, http_listen_fd);
                    client.state = .connecting;
                } else {
                    client.state = .idle;
                }
            },
        }
    }
}

/// The response, once the client has all of it and the server is done
/// with the connection: closed, or waiting for the next request.
fn response_complete(env: *Env, connection: usize) ?SimIO.HttpResponse {
    const client = &env.io.clients[connection];
    if (client.server_closed) return env.io.read_close_response(connection);
    const response = env.io.read_response(connection) orelse return null;
    for (env.server.connections) |*server_connection| {
        if (server_connection.fd == client.fd) {
            return if (server_connection.state == .receiving) response else null;
        }
    }
    return null;
}

/// A write that committed is shown its page, and its session change, if
/// it carried one, is set in the cookie; one that did not is told so,
/// with no cookie (its own verified).
fn response_check(env: *Env, request: *Request, response: SimIO.HttpResponse) void {
    assert(!request.answered);
    assert(response.status_code == 200);
    request.answered = true;
    const cookie = response.cookie() catch @panic("streams fuzz: a cookie that does not verify");
    if (response.failure()) |outcome| {
        if (outcome == .saved_not_shown) std.debug.panic(
            "streams fuzz: request {d} saved and not shown",
            .{request.tag},
        );
        if (request.commit) |version| std.debug.panic(
            "streams fuzz: request {d} was told nothing changed, and the log has it at {d}",
            .{ request.tag, version },
        );
        // No session change; a cookie only for one a revoke covers.
        return response_cookie_ended_check(env, request, cookie);
    }
    if (request.commit == null) std.debug.panic(
        "streams fuzz: request {d} was shown its page, and the log does not have it",
        .{request.tag},
    );
    var page_buffer: [page_max]u8 = undefined;
    assert(std.mem.eql(u8, response.body, request_page(&page_buffer, request.tag)));
    const user: u128 = switch (request.session) {
        .none, .revoke => return response_cookie_ended_check(env, request, cookie),
        .sign_in, .revoke_sign_in => |user| user,
        .sign_out => 0,
    };
    const identity = cookie orelse std.debug.panic(
        "streams fuzz: request {d} changed its session, and its answer set no cookie",
        .{request.tag},
    );
    assert(identity.visitor == visitor_id(request.visitor));
    assert(identity.user == user);
    // A sign-in is stamped after every cutoff committed before it.
    if (user != 0) assert(identity.issued_ms > request.stamp_floor_ms);
    env.visitors[request.visitor].browser_user = user;
    env.visitors[request.visitor].browser_issued_ms = identity.issued_ms;
}

/// The cookie of a response that changed no session of its browser:
/// one naming nobody when a revoke covers the cookie the request sent
/// (certainly when it committed before the request was sent), none
/// when no revoke does.
fn response_cookie_ended_check(env: *Env, request: *const Request, cookie: anytype) void {
    const resolved = cookie_resolved(
        env,
        request.cookie_user,
        request.cookie_issued_ms,
        request.sent_revokes,
    );
    const identity = cookie orelse {
        switch (resolved) {
            .user => |user| if (user == 0 and request.cookie_user != 0) std.debug.panic(
                "streams fuzz: request {d}'s cookie was revoked, and its answer set no cookie",
                .{request.tag},
            ),
            .either => {},
        }
        return;
    };
    assert(identity.visitor == visitor_id(request.visitor));
    assert(identity.user == 0);
    if (revoke_covering(env, request.cookie_user, request.cookie_issued_ms) == null) {
        std.debug.panic("streams fuzz: request {d}'s cookie, which no revoke covers, was " ++
            "rewritten", .{request.tag});
    }
    env.stats.resolved_revoked += 1;
    // The browser has it, unless a later answer set another already.
    const visitor = &env.visitors[request.visitor];
    if (visitor.browser_user == request.cookie_user and
        visitor.browser_issued_ms == request.cookie_issued_ms)
    {
        visitor.browser_user = 0;
        visitor.browser_issued_ms = identity.issued_ms;
    }
}

// =====================================================================
// The tabs.
// =====================================================================

fn watcher_io(env: *Env, index: u8) *SimIO.SimClient {
    return &env.io.clients[watcher_client_first + index];
}

fn watchers_poll(env: *Env) void {
    for (0..env.swarm.watchers_count) |index_usize| {
        const index: u8 = @intCast(index_usize);
        const watcher = &env.watchers[index];
        watcher_stall_poll(env, index);
        switch (watcher.state) {
            .idle => if (env.wake and env.ticks >= watcher.wake_tick) {
                env.io.connect_client(watcher_client_first + index, http_listen_fd);
                watcher.fd = watcher_io(env, index).fd;
                watcher.state = .connecting;
            },
            .connecting => if (watcher_io(env, index).accepted) watcher_ask(env, index),
            .asking => watcher_answer_read(env, index),
            .open => watcher_events_take(env, index),
            .refused => watcher_refused_poll(env, index),
            .draining => watcher_release_poll(env, index),
        }
    }
}

/// The tab's stream request, on the row's page, naming the tab and the ask, with
/// the visitor's cookie: the browser's, or the one of before its last
/// session change.
fn watcher_ask(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    assert(watcher.state == .connecting);
    assert(watcher.calls_pending == 0);
    const visitor = &env.visitors[watcher.visitor];
    const stale = visitor.changes > 0 and env.prng.chance(env.swarm.stale);
    const user = if (stale) visitor.user_before else visitor.browser_user;
    // A stale cookie is stamped at the start: older than any cutoff.
    const issued_ms = if (stale) sim_io.cookie_issued_ms else visitor.browser_issued_ms;
    const nonce = env.nonce_next;
    env.nonce_next += 1;

    var id_hex: [32]u8 = undefined;
    stdx.write_uuid_to_buf(&id_hex, account_id(0));
    var path_buffer: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "/products/{s}/inventory?w={d}&n={d}", .{
        &id_hex, index, nonce,
    }) catch unreachable;
    const cookie = env.io.cookie;
    env.io.cookie = .{ .signed = .{
        .visitor = visitor_id(watcher.visitor),
        .user = user,
        .issued_ms = issued_ms,
    } };
    env.io.inject_get_stream(watcher_client_first + index, path, App.engine_build);
    env.io.cookie = cookie;
    const pipelined = env.prng.chance(env.swarm.pipelined);
    if (pipelined) env.io.inject_bytes(watcher_client_first + index, "x");

    // Read before the literal: it is built where it is assigned.
    const visitor_index = watcher.visitor;
    const fd = watcher.fd;
    watcher.* = .{
        .visitor = visitor_index,
        .state = .asking,
        .wake_tick = 0,
        .fd = fd,
        .nonce = nonce,
        .user = user,
        .issued_ms = issued_ms,
        .ask_revokes = env.revokes_count,
        .user_called = 0,
        .pipelined = pipelined,
        .ask_tick = env.ticks,
        .ask_version = env.version,
        .ask_changes = visitor.changes,
        .ask_epoch = env.epoch,
        .calls = 0,
        .calls_pending = 0,
        .call_tick = 0,
        .failure_answered = false,
        .others_maybe_max = 0,
        .all_maybe_max = 0,
        .others_held_min = std.math.maxInt(u32),
        .all_held_min = std.math.maxInt(u32),
        .held_before = false,
        .version = 0,
        .events = 0,
        .open_tick = 0,
        .change_limit = std.math.maxInt(i64),
        .retry_tick = 0,
        .ended_whole = false,
        .stalled = false,
        .stalled_until = null,
        .answer_tick = null,
        .closed_tick = null,
        .left_tick = null,
        .byte_tick = null,
    };
    env.stats.asks += 1;
    if (!pipelined and env.prng.chance(env.swarm.stall)) watcher_stall(env, index);
    if (stale) env.stats.stale_asks += 1;
    if (pipelined) env.stats.pipelined_asks += 1;
}

const Chunk = struct { payload: []const u8, end: usize };

/// The first whole chunk of `data`, or null when it is not whole yet.
/// The terminating chunk's payload is empty, and nothing follows it.
fn chunk_next(data: []const u8) ?Chunk {
    const line_end = std.mem.indexOf(u8, data, "\r\n") orelse return null;
    const size = std.fmt.parseInt(u32, data[0..line_end], 16) catch unreachable;
    const end = line_end + 2 + size + 2;
    if (data.len < end) return null;
    assert(std.mem.eql(u8, data[end - 2 .. end], "\r\n"));
    if (size == 0) assert(data.len == end);
    return .{ .payload = data[line_end + 2 ..][0..size], .end = end };
}

/// Since the ask, its visitor's session changed, or a revoke of its
/// cookie's user committed: either ends a stream it may have opened.
fn ask_crossed(env: *const Env, watcher: *const Watcher) bool {
    if (env.visitors[watcher.visitor].changes != watcher.ask_changes) return true;
    return cookie_resolved(env, watcher.user, watcher.issued_ms, watcher.ask_revokes) == .either;
}

/// The headers an ask's answer adds: none, or the cookie of a cookie a
/// revoke covers, the same visitor and nobody signed in. Certainly one
/// when a revoke that committed before the ask covers it.
fn watcher_cookie_check(env: *Env, index: u8, headers: []const u8) void {
    const watcher = &env.watchers[index];
    const resolved = cookie_resolved(env, watcher.user, watcher.issued_ms, watcher.ask_revokes);
    if (headers.len == 0) {
        switch (resolved) {
            .user => |user| if (user == 0 and watcher.user != 0) watcher_panic(env, index, "was " ++
                "not given a cookie naming nobody, its cookie revoked"),
            .either => {},
        }
        return;
    }
    const prefix = "Set-Cookie: " ++ auth.cookie_name ++ "=";
    if (!std.mem.startsWith(u8, headers, prefix)) watcher_panic(env, index, "was answered " ++
        "with a header that is not a cookie");
    const value = headers[prefix.len..][0..auth.cookie_value_max];
    const cookie = auth.verify_cookie(value, sim_io.test_key) orelse
        watcher_panic(env, index, "was given a cookie that does not verify");
    if (cookie.visitor != visitor_id(watcher.visitor)) watcher_panic(env, index, "was given " ++
        "another visitor's cookie");
    if (cookie.user != 0) watcher_panic(env, index, "was given a cookie naming a user");
    if (revoke_covering(env, watcher.user, watcher.issued_ms) == null) {
        watcher_panic(env, index, "was given a cookie, and no revoke covers its own");
    }
}

/// The answer to an ask: the stream's headers, then its first page, or
/// one retry chunk and the terminating one. Never the failure page; a cookie only for one a
/// revoke covers, which names nobody (`watcher_cookie_check`). Ended
/// before it is whole only by a byte after the request
/// (the server ends such a stream at once), by a session change of the
/// visitor while its first page was being sent, or for a tab that
/// stopped reading.
fn watcher_answer_read(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    assert(watcher.state == .asking);
    const io_client = watcher_io(env, index);
    if (env.ticks - watcher.ask_tick > ask_ticks_max) std.debug.panic(
        "streams fuzz: watcher {d}'s ask {d} took over {d} ticks",
        .{ index, watcher.nonce, ask_ticks_max },
    );
    const data = io_client.recv_buf[0..io_client.recv_len];
    const header_end = (std.mem.indexOf(u8, data, "\r\n\r\n") orelse
        return watcher_answer_cut(env, index)) + 4;
    if (!std.mem.startsWith(u8, data, sse.stream_status_and_headers)) std.debug.panic(
        "streams fuzz: watcher {d} was answered '{s}', not a stream",
        .{ index, data[0..header_end] },
    );
    watcher_cookie_check(env, index, data[sse.stream_status_and_headers.len .. header_end - 2]);
    const chunk = chunk_next(data[header_end..]) orelse return watcher_answer_cut(env, index);
    assert(chunk.payload.len > 0);
    if (std.mem.startsWith(u8, chunk.payload, "retry: ")) {
        watcher_consume(env, index, header_end + chunk.end);
        watcher_retry_check(env, index, chunk.payload);
        return watcher_refused_poll(env, index);
    }
    watcher_first_page_check(env, index, chunk.payload);
    watcher_consume(env, index, header_end + chunk.end);
    env.stats.done += 1;
    watcher_events_take(env, index);
}

fn watcher_answer_cut(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    const io_client = watcher_io(env, index);
    if (watcher.byte_tick) |byte_tick| {
        const closed_tick = watcher.closed_tick orelse env.ticks;
        if (closed_tick > byte_tick + prompt_ticks) watcher_panic(env, index, "sent a byte " ++
            "while the server ended its connection, which was not cut");
    }
    if (!io_client.server_closed) return;
    const cause = watcher.pipelined or watcher.stalled or watcher.byte_tick != null or
        ask_crossed(env, watcher);
    if (!cause) std.debug.panic(
        "streams fuzz: watcher {d}'s ask {d} ended with {d} bytes and no whole answer",
        .{ index, watcher.nonce, io_client.recv_len },
    );
    env.stats.answers_cut += 1;
    if (watcher.stalled and watcher.byte_tick == null) env.stats.holds_cut += 1;
    watcher_drain(env, index);
}

/// A retry: for a session change of about 1 s, before any CALL; for no
/// place, or a first page not given, 5 s to 60 s, spread.
fn watcher_retry_check(env: *Env, index: u8, chunk: []const u8) void {
    const watcher = &env.watchers[index];
    assert(std.mem.endsWith(u8, chunk, "\n\n"));
    const retry_ms = std.fmt.parseInt(u32, chunk["retry: ".len .. chunk.len - 2], 10) catch
        unreachable;
    const session = session_rule(env, watcher);
    const session_min = constants.live_session_retry_ms * 4 / 5;
    const session_max = constants.live_session_retry_ms * 6 / 5;
    if (retry_ms >= session_min and retry_ms <= session_max) {
        if (session == .must_not) watcher_panic(env, index, "was refused for a session " ++
            "change its cookie did not cross");
        if (watcher.calls > 0) watcher_panic(env, index, "was refused for a session change " ++
            "after a CALL of it");
        env.stats.refused_session += 1;
    } else {
        assert(retry_ms >= constants.live_retry_min_ms * 4 / 5);
        assert(retry_ms <= constants.live_retry_max_ms * 6 / 5);
        if (session == .must_refuse) watcher_panic(env, index, "crossed a session change " ++
            "within its window, and was not refused for it");
        watcher_retry_place_check(env, index);
    }
    watcher.state = .refused;
    watcher.retry_tick = watcher.answer_tick.?;
}

/// A retry of 5 s to 60 s: before any CALL, with the sidecar there and
/// no session change of the visitor, the refusal for no place, which
/// needs the visitor's places or the server's taken; after a CALL, a
/// first page not given, which needs a cause.
fn watcher_retry_place_check(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    const changed = ask_crossed(env, watcher);
    const sidecar_gone = env.epoch != watcher.ask_epoch;
    if (watcher.calls > 0) {
        if (!watcher.failure_answered and !changed and !sidecar_gone) {
            watcher_panic(env, index, "was not given its first page, with no cause");
        }
        env.stats.first_pages_not_given += 1;
        return;
    }
    if (changed or sidecar_gone) {
        env.stats.retried_unknown += 1;
        return;
    }
    if (watcher.others_maybe_max >= per_visitor_max) {
        env.stats.refused_visitor += 1;
    } else if (watcher.all_maybe_max >= streams_max) {
        env.stats.refused_all += 1;
    } else std.debug.panic(
        "streams fuzz: watcher {d} (visitor {d}) was refused for no place, and at most {d} " ++
            "of its visitor's other tabs, and {d} in all, could hold one",
        .{ index, watcher.visitor, watcher.others_maybe_max, watcher.all_maybe_max },
    );
}

/// What the window's rule says of the ask: refused for its session, not
/// refused for it, or either (a change while it was answered, a window
/// that ended then, the server's list near full).
const SessionRule = enum { must_refuse, must_not, either };

fn session_rule(env: *const Env, watcher: *const Watcher) SessionRule {
    const visitor = &env.visitors[watcher.visitor];
    if (visitor.changes != watcher.ask_changes) return .either;
    const latest = visitor.latest() orelse return .must_not;
    // The window compares the user the cookie is resolved to.
    const resolved = cookie_resolved(env, watcher.user, watcher.issued_ms, watcher.ask_revokes);
    const user = switch (resolved) {
        .user => |user| user,
        .either => return .either,
    };
    if (latest.user == user) return .must_not;
    // Its stream was asked for at a tick after `ask_tick`, and by now.
    if (watcher.ask_tick + 1 >= latest.tick + window_ticks + 1) return .must_not;
    if (session_list_crowded(env, env.ticks)) return .either;
    if (env.ticks + 1 < latest.tick + window_ticks) return .must_refuse;
    return .either;
}

/// A first page: the ask's own, at a version since it asked, opened
/// with places free and not across a session change.
fn watcher_first_page_check(env: *Env, index: u8, event: []const u8) void {
    const watcher = &env.watchers[index];
    watcher.user_called = first_page_user(env, index, event);
    const version = event_version(env, index, event);
    watcher_first_page_revokes(env, index, version);
    if (version < watcher.ask_version) watcher_panic(env, index, "was shown a version older " ++
        "than its ask");
    if (watcher.others_held_min >= per_visitor_max) std.debug.panic(
        "streams fuzz: watcher {d} (visitor {d}) opened a stream while {d} other tabs of its " ++
            "visitor held one throughout",
        .{ index, watcher.visitor, watcher.others_held_min },
    );
    if (watcher.all_held_min >= streams_max) std.debug.panic(
        "streams fuzz: watcher {d} opened a stream while {d} tabs held one throughout",
        .{ index, watcher.all_held_min },
    );
    if (session_rule(env, watcher) == .must_refuse) watcher_panic(env, index, "opened a " ++
        "stream with a cookie that crossed a session change within its window");
    watcher_first_page_changes(env, index, version);
    watcher.state = .open;
    watcher.version = version;
    watcher.events = 1;
    watcher.open_tick = watcher.answer_tick.?;
    env.stats.streams_opened += 1;
}

/// The user a first page names: its cookie's, or nobody for a cookie a
/// revoke covers, as `cookie_resolved` says.
fn first_page_user(env: *Env, index: u8, event: []const u8) u128 {
    const watcher = &env.watchers[index];
    const start = std.mem.indexOf(u8, event, "<div>") orelse event_panic(env, index, event);
    var fields = std.mem.splitScalar(u8, event[start + "<div>".len ..], '|');
    _ = fields.next() orelse event_panic(env, index, event);
    const user_text = fields.next() orelse event_panic(env, index, event);
    const user = std.fmt.parseInt(u128, user_text, 16) catch event_panic(env, index, event);
    switch (cookie_resolved(env, watcher.user, watcher.issued_ms, watcher.ask_revokes)) {
        .user => |expected| if (user != expected) event_panic(env, index, event),
        .either => if (user != watcher.user and user != 0) event_panic(env, index, event),
    }
    if (user == 0 and watcher.user != 0) env.stats.resolved_revoked += 1;
    return user;
}

/// A first page and the revokes that cover the ask's cookie. Naming
/// nobody, it was rendered after the first of them committed. Naming
/// the cookie's user, it was resolved before any of them: the first
/// that committed since must have ended the stream, and no event is as
/// new as it.
fn watcher_first_page_revokes(env: *Env, index: u8, version: i64) void {
    const watcher = &env.watchers[index];
    const first = revoke_covering(env, watcher.user, watcher.issued_ms) orelse return;
    const revoke = env.revokes[first];
    if (watcher.user_called == 0) {
        if (version < revoke.version) watcher_panic(env, index, "named nobody on a page " ++
            "older than the revoke that covers its cookie");
        return;
    }
    assert(first >= watcher.ask_revokes);
    if (version >= revoke.version) watcher_panic(env, index, "named a revoked user on a page " ++
        "rendered after the revoke");
    watcher.change_limit = @min(watcher.change_limit, revoke.version);
    if (!stream_ended(env, index)) watcher_panic(env, index, "was given its " ++
        "first page from before a revoke of its user, and the stream was not ended");
}

/// Session changes of the visitor since the ask. One its page read past
/// came before the stream opened: the cookie must name its user, unless
/// its window may have passed. The first its page did not read ends
/// the stream: it is over by now, and no event is as new.
fn watcher_first_page_changes(env: *Env, index: u8, version: i64) void {
    const watcher = &env.watchers[index];
    const visitor = &env.visitors[watcher.visitor];
    if (visitor.changes == watcher.ask_changes) return;
    const latest = visitor.latest().?;
    if (latest.version <= version and latest.user != watcher.user_called and
        env.ticks + 1 < latest.tick + window_ticks and
        !session_list_crowded(env, env.ticks))
    {
        watcher_panic(env, index, "opened a stream after a session change of its visitor, " ++
            "its cookie naming another user");
    }
    const kept = @min(visitor.changes - watcher.ask_changes, changes_kept);
    var limit: i64 = std.math.maxInt(i64);
    for (0..kept) |back| {
        const change = visitor.ring[(visitor.changes - 1 - back) % changes_kept];
        if (change.version > version) limit = @min(limit, change.version);
    }
    if (limit == std.math.maxInt(i64)) return;
    watcher.change_limit = limit;
    if (!stream_ended(env, index)) watcher_panic(env, index, "was given its first page from " ++
        "before a session change of its visitor, and the stream was not ended");
}

/// The version a page shows, its bytes checked: the tab's own page, of
/// its visitor, its cookie's user and its ask, at that version.
fn event_version(env: *Env, index: u8, event: []const u8) i64 {
    const watcher = &env.watchers[index];
    const start = std.mem.indexOf(u8, event, "<div>") orelse
        event_panic(env, index, event);
    const end = std.mem.indexOfPos(u8, event, start, "</div>") orelse
        event_panic(env, index, event);
    var fields = std.mem.splitScalar(u8, event[start + "<div>".len .. end], '|');
    _ = fields.next() orelse event_panic(env, index, event);
    _ = fields.next() orelse event_panic(env, index, event);
    const version_text = fields.next() orelse event_panic(env, index, event);
    const version = std.fmt.parseInt(i64, version_text, 10) catch event_panic(env, index, event);
    if (version < 1 or version > env.version) event_panic(env, index, event);
    var page_buffer: [page_max]u8 = undefined;
    const page = stream_page(
        &page_buffer,
        visitor_id(watcher.visitor),
        watcher.user_called,
        version,
        index,
        watcher.nonce,
    );
    var event_buffer: [2 * page_max]u8 = undefined;
    const expected = sim_io.page_event(&event_buffer, App.engine_build, page);
    if (!std.mem.eql(u8, expected, event)) event_panic(env, index, event);
    return version;
}

fn event_panic(env: *const Env, index: u8, event: []const u8) noreturn {
    const watcher = &env.watchers[index];
    std.debug.panic("streams fuzz: watcher {d} (visitor {x}, user {x}, ask {d}) was sent " ++
        "'{s}', which is not its page at any version up to {d}", .{
        index, visitor_id(watcher.visitor), watcher.user, watcher.nonce, event, env.version,
    });
}

fn watcher_panic(env: *const Env, index: u8, comptime what: []const u8) noreturn {
    const watcher = &env.watchers[index];
    const visitor = &env.visitors[watcher.visitor];
    std.debug.panic("streams fuzz: watcher {d} " ++ what ++ " (visitor {d}, cookie user {x}, " ++
        "user now {x}, changes {d} since the ask's {d}, ask {d} at tick {d}, now {d}, " ++
        "version {d})", .{
        index,         watcher.visitor,  watcher.user,
        visitor.user,  visitor.changes,  watcher.ask_changes,
        watcher.nonce, watcher.ask_tick, env.ticks,
        env.version,
    });
}

/// The stream's whole chunks, each one event, checked and taken. A
/// stream ended by a byte the tab sent is ended within a few ticks.
fn watcher_events_take(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    assert(watcher.state == .open);
    const io_client = watcher_io(env, index);
    for (0..io_client.recv_buf.len) |_| {
        const chunk = chunk_next(io_client.recv_buf[0..io_client.recv_len]) orelse break;
        if (chunk.payload.len == 0) {
            watcher_ended_whole(env, index);
        } else {
            watcher_event_check(env, index, chunk.payload);
        }
        watcher_consume(env, index, chunk.end);
    } else unreachable;
    const byte_tick: ?u64 = if (watcher.pipelined) watcher.open_tick else watcher.byte_tick;
    if (byte_tick) |tick_byte| {
        const closed_tick = watcher.closed_tick orelse env.ticks;
        if (closed_tick > tick_byte + prompt_ticks) watcher_panic(env, index, "sent a byte " ++
            "(after its request, or on its stream), and the stream was not ended");
    }
    if (!io_client.server_closed) return;
    // Ended, from the server's side: to its terminating chunk, unless a
    // byte ended it at once, or it was cut for a tab that did not read.
    watcher_end_check(env, index);
    if (watcher.pipelined) {
        env.stats.ended_pipelined += 1;
    } else if (watcher.byte_tick != null) {
        env.stats.ended_byte += 1;
    } else if (watcher.change_limit == std.math.maxInt(i64)) {
        env.stats.ended_other += 1;
    }
    watcher_drain(env, index);
}

/// The terminating chunk was read: the server ended the stream, or
/// refused it.
fn watcher_ended_whole(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    assert(!watcher.ended_whole);
    watcher.ended_whole = true;
    env.stats.ended_whole += 1;
}

/// The server closed the tab's connection. Without the terminating
/// chunk it was cut: for a byte the tab sent, or because it stopped
/// reading and its hold ended.
fn watcher_end_check(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    assert(watcher_io(env, index).server_closed);
    if (watcher.ended_whole or watcher.pipelined or watcher.byte_tick != null) return;
    if (!watcher.stalled) watcher_panic(env, index, "was cut with no terminating chunk, and " ++
        "it read all along");
    env.stats.holds_cut += 1;
}

/// An event of an open stream: a heartbeat, or the tab's page at a
/// version newer than its last event's, and older than a session change
/// that ended the stream.
fn watcher_event_check(env: *Env, index: u8, event: []const u8) void {
    const watcher = &env.watchers[index];
    if (std.mem.eql(u8, event, ":\n\n")) {
        env.stats.heartbeats += 1;
        return;
    }
    if (std.mem.startsWith(u8, event, "retry: ")) watcher_panic(env, index, "was told to " ++
        "retry on an open stream");
    const version = event_version(env, index, event);
    if (version <= watcher.version) std.debug.panic(
        "streams fuzz: watcher {d} was sent version {d} after version {d}",
        .{ index, version, watcher.version },
    );
    if (version >= watcher.change_limit) std.debug.panic(
        "streams fuzz: watcher {d} (visitor {d}, user {x}) was sent version {d}, rendered " ++
            "after its visitor's session change at version {d}",
        .{ index, watcher.visitor, watcher.user, version, watcher.change_limit },
    );
    watcher.version = version;
    watcher.events += 1;
    env.stats.stream_events += 1;
}

/// A refusal, its retry read: the terminating chunk follows, then the
/// connection's end, within the hold the server gives it to be sent, or
/// at once for a byte the tab sent.
fn watcher_refused_poll(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    assert(watcher.state == .refused);
    const io_client = watcher_io(env, index);
    if (chunk_next(io_client.recv_buf[0..io_client.recv_len])) |chunk| {
        if (chunk.payload.len > 0) watcher_panic(env, index, "was sent more after its retry");
        watcher_ended_whole(env, index);
        watcher_consume(env, index, chunk.end);
    }
    const byte_tick: ?u64 = if (watcher.pipelined) watcher.retry_tick else watcher.byte_tick;
    // Not seen ended yet: as if it were now.
    const closed_tick = watcher.closed_tick orelse env.ticks;
    if (byte_tick) |tick_byte| {
        if (closed_tick > tick_byte + prompt_ticks) watcher_panic(env, index, "sent a byte " ++
            "(after its request, or during its refusal), which was not ended");
    } else if (closed_tick > watcher.retry_tick + hold_ticks + 1) {
        watcher_panic(env, index, "was held past its refusal's hold");
    }
    if (!io_client.server_closed) return;
    watcher_end_check(env, index);
    watcher_drain(env, index);
}

/// The server ended the tab's connection: it waits for the server's side
/// to be over before it asks again.
fn watcher_drain(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    watcher.state = .draining;
    watcher_release_poll(env, index);
}

/// Over once its connection is free and no render of its ask runs; a
/// tab that left an open stream or one being ended has its connection freed
/// within a few ticks.
fn watcher_release_poll(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    assert(watcher.state == .draining);
    const live = connection_live(env, watcher.fd);
    if (live) {
        if (watcher.left_tick) |left_tick| {
            if (env.ticks > left_tick + prompt_ticks) watcher_panic(env, index, "left, and " ++
                "its connection was not freed");
        }
        return;
    }
    if (call_active(env, watcher)) return;
    const wait_max = if (watcher.left_tick != null) 50 else env.swarm.wait_ticks_max;
    watcher.state = .idle;
    watcher.wake_tick = if (env.asks_last)
        std.math.maxInt(u64)
    else
        env.ticks + env.prng.int_inclusive(u64, wait_max);
    watcher.left_tick = null;
    watcher.byte_tick = null;
}

fn watcher_consume(env: *Env, index: u8, len: usize) void {
    const io_client = watcher_io(env, index);
    assert(len <= io_client.recv_len);
    const remaining: u32 = io_client.recv_len - @as(u32, @intCast(len));
    stdx.copy_left(
        .exact,
        u8,
        io_client.recv_buf[0..remaining],
        io_client.recv_buf[len..io_client.recv_len],
    );
    io_client.recv_len = remaining;
}

/// The tab closes: during its ask, its stream, or its refusal.
fn watcher_leave(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    switch (watcher.state) {
        .open => env.stats.stream_leaves += 1,
        .refused => {},
        .asking => env.stats.ask_leaves += 1,
        .idle, .connecting, .draining => unreachable,
    }
    // An ask's connection may be held by a slot: no bound on its end.
    if (watcher.state != .asking) watcher.left_tick = env.ticks;
    env.io.disconnect_client(watcher_client_first + index);
    watcher.state = .draining;
}

/// The tab sends a byte on its open stream, or on a connection the
/// server is ending.
fn watcher_byte(env: *Env, index: u8) void {
    const watcher = &env.watchers[index];
    switch (watcher.state) {
        .open, .refused, .asking => {},
        .idle, .connecting, .draining => unreachable,
    }
    assert(watcher.byte_tick == null);
    watcher.byte_tick = env.ticks;
    env.io.inject_bytes(watcher_client_first + index, "x");
}

// =====================================================================
// The simulated sidecar: CALLs in, RESULTs out.
// =====================================================================

fn bus_connections_closed(env: *Env) bool {
    for (&env.server.sidecar_bus.connections) |*connection| {
        if (connection.state != .closed) return false;
    }
    return true;
}

/// A sidecar process connects and says READY. A new process each time:
/// it has seen no CALL.
fn sidecar_connect(env: *Env) void {
    assert(!env.server.sidecar_any_ready());
    env.process += 0x1_0000;
    env.holders = @splat(.{});
    for (0..env.pending.len) |index| pending_clear(env, index);
    env.io.connect_client(sidecar_client, sidecar_listen_fd);
    for (0..request_ticks_max) |_| {
        tick(env);
        if (env.io.clients[sidecar_client].accepted) break;
    } else @panic("streams fuzz: the sidecar's connection was not accepted");
    // Started now, in the one place there is; the one before reaped.
    if (env.server.supervised.places[0] != null) {
        Server.Processes.supervised_reaped(&env.server, 0);
    }
    Server.Processes.supervised_started(&env.server, 0, .{
        .id = env.process,
        .role = .requests,
        .group = env.io.client_peer_group(sidecar_client),
    });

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
    @panic("streams fuzz: READY was not taken");
}

/// The server closed the sidecar's connection (it killed the process):
/// another starts.
fn sidecar_ensure(env: *Env) void {
    if (env.server.sidecar_any_ready()) return;
    sidecar_replace(env);
}

/// The sidecar process ends, with whatever it had not answered, and
/// another starts.
fn sidecar_replace(env: *Env) void {
    env.epoch += 1;
    if (env.io.clients[sidecar_client].connected) env.io.disconnect_client(sidecar_client);
    for (0..env.pending.len) |index| pending_clear(env, index);
    for (0..request_ticks_max) |_| {
        if (bus_connections_closed(env)) break;
        tick(env);
    } else @panic("streams fuzz: the sidecar's connection did not close");
    sidecar_connect(env);
}

/// The CALL in a slot will not be answered: answered now, withdrawn, or
/// its process gone.
fn pending_clear(env: *Env, index: usize) void {
    const call = env.pending[index] orelse return;
    env.pending[index] = null;
    const watcher_index = call.watcher orelse return;
    const watcher = &env.watchers[watcher_index];
    assert(watcher.calls_pending > 0);
    watcher.calls_pending -= 1;
    watcher.call_tick = env.ticks;
}

/// The CALLs the server sent since the last step, each to be answered
/// after its delay; a stream's render is counted to its tab's ask.
fn calls_take(env: *Env) void {
    if (!env.server.sidecar_any_ready()) return;
    const region = env.server.shm_bus.region orelse return;
    for (&region.slots, &env.holders, 0..) |*slot, *holder, index| {
        const taken = switch (shm_process.call_take(slot, holder, env.process, &env.call_buf)) {
            .call => |taken| taken,
            .none, .other => continue,
            .finished => |why| {
                assert(why == .cancelled);
                continue;
            },
        };
        const assignment = taken.assignment;
        pending_clear(env, index);
        const call = call_read(@intCast(index), taken);
        const watcher_index = call_watcher(env, call);
        if (watcher_index) |watcher| {
            env.watchers[watcher].calls += 1;
            env.watchers[watcher].calls_pending += 1;
            env.watchers[watcher].call_tick = env.ticks;
        }
        env.pending[index] = .{
            .assignment = assignment,
            .due_tick = env.ticks + env.prng.int_inclusive(u32, env.swarm.delay_ticks_max),
            .watcher = watcher_index,
        };
    }
}

/// The CALLs due, answered in a random order.
fn calls_answer(env: *Env) void {
    var due: [Server.pipeline_slots_max]u8 = undefined;
    var due_count: u8 = 0;
    for (&env.pending, 0..) |*pending, index| {
        const call = pending.* orelse continue;
        if (call.due_tick > env.ticks) continue;
        due[due_count] = @intCast(index);
        due_count += 1;
    }
    env.prng.shuffle(u8, due[0..due_count]);
    for (due[0..due_count]) |index| {
        const assignment = env.pending[index].?.assignment;
        pending_clear(env, index);
        call_answer(env, index, assignment);
    }
}

const Call = struct {
    slot: u8,
    assignment: u64,
    request_id: u64,
    function: Function,
    visitor: u128,
    user: u128,
    args: []const u8,

    const Function = enum { handle_render, route_prefetch, submitted_prefetch };
};

fn call_read(slot_index: u8, taken: shm_process.Call) Call {
    // [context][args]
    const context = protocol.operation_context_read(taken.args).?;
    return .{
        .slot = slot_index,
        .assignment = taken.assignment,
        .request_id = taken.request_id,
        .function = std.meta.stringToEnum(Call.Function, taken.name).?,
        .visitor = context.visitor,
        .user = context.user,
        .args = taken.args[protocol.operation_context_size..],
    };
}

/// The tab whose stream a CALL renders, from its path, or null for any
/// other CALL. It is the tab's ask now: a tab asks again only once no
/// render of its last ask runs.
fn call_watcher(env: *Env, call: Call) ?u8 {
    if (call.function != .handle_render) return null;
    const seen = HandleRender.parse(call.args);
    if (seen.operation != .get_product_inventory) return null;
    const ask = ask_of_path(seen.path);
    assert(ask.watcher < env.swarm.watchers_count);
    const watcher = &env.watchers[ask.watcher];
    assert(ask.nonce == watcher.nonce);
    // Every render of a stream names who opened it: its cookie's user,
    // or nobody for a cookie a revoke covers; once open, its first
    // page's.
    const resolved = cookie_resolved(env, watcher.user, watcher.issued_ms, watcher.ask_revokes);
    const user_ok = switch (resolved) {
        .user => |user| call.user == user,
        .either => call.user == watcher.user or call.user == 0,
    };
    const user_open_ok = watcher.state != .open or call.user == watcher.user_called;
    if (call.visitor != visitor_id(watcher.visitor) or !user_ok or !user_open_ok) {
        std.debug.panic("streams fuzz: a render of watcher {d}'s stream names visitor {x} " ++
            "and user {x}; it opened as visitor {x} and user {x}", .{
            ask.watcher, call.visitor, call.user, visitor_id(watcher.visitor), watcher.user,
        });
    }
    return ask.watcher;
}

const Ask = struct { watcher: u8, nonce: u32 };

fn ask_of_path(path: []const u8) Ask {
    const query = path[(std.mem.indexOfScalar(u8, path, '?') orelse unreachable) + 1 ..];
    var parts = std.mem.splitScalar(u8, query, '&');
    const watcher = parts.next().?;
    const nonce = parts.next().?;
    assert(parts.next() == null);
    assert(std.mem.startsWith(u8, watcher, "w="));
    assert(std.mem.startsWith(u8, nonce, "n="));
    return .{
        .watcher = std.fmt.parseInt(u8, watcher[2..], 10) catch unreachable,
        .nonce = std.fmt.parseInt(u32, nonce[2..], 10) catch unreachable,
    };
}

fn call_answer(env: *Env, slot_index: usize, assignment: u64) void {
    if (!env.server.sidecar_any_ready()) return;
    const slot = &env.server.shm_bus.region.?.slots[slot_index];
    // Given up since: finished with nothing, the slot the server's.
    const taken = shm_process.call_again(slot, assignment, env.process, &env.call_buf) orelse
        return;
    const call = call_read(@intCast(slot_index), taken);
    switch (call.function) {
        .handle_render => handle_render_answer(env, call),
        // A transfer and a stream's page both run their queries on one
        // trip; nothing this fuzzer answers dispatches a worker, so no
        // operation is ever submitted.
        .route_prefetch, .submitted_prefetch => unreachable,
    }
}

/// handle_render args after the operation's context:
///   [operation u16][id 16][route_len u16][method u8][path]
///   [params_len u16][params][body_len u16][body][row_set_count u8][row sets]
const HandleRender = struct {
    operation: App.Operation,
    path: []const u8,
    body: []const u8,
    row_set_count: u8,
    rows: []const u8,

    fn parse(args: []const u8) HandleRender {
        const route_len = std.mem.readInt(u16, args[18..20], .big);
        const params_at = 20 + @as(usize, route_len);
        const params_len = std.mem.readInt(u16, args[params_at..][0..2], .big);
        const body_at = params_at + 2 + params_len;
        const body_len = std.mem.readInt(u16, args[body_at..][0..2], .big);
        const count_at = body_at + 2 + body_len;
        return .{
            .operation = @enumFromInt(std.mem.readInt(u16, args[0..2], .big)),
            .path = if (route_len > 0) args[21..][0 .. route_len - 1] else "",
            .body = args[body_at + 2 ..][0..body_len],
            .row_set_count = args[count_at],
            .rows = args[count_at + 1 ..],
        };
    }
};

fn handle_render_answer(env: *Env, call: Call) void {
    const seen = HandleRender.parse(call.args);
    if (App.is_cron(seen.operation)) return cron_answer(env, call, seen);
    switch (seen.operation) {
        .transfer_inventory => transfer_answer(env, call, seen),
        .get_product_inventory => stream_answer(env, call, seen),
        else => std.debug.panic(
            "streams fuzz: a handle_render CALL of {s}, which no request makes",
            .{@tagName(seen.operation)},
        ),
    }
}

/// A write: the version one more, and, sometimes, a session change.
fn transfer_answer(env: *Env, call: Call, seen: HandleRender) void {
    assert(seen.path.len > 0);
    const request = request_of_body(env, seen.body);
    assert(call.visitor == visitor_id(request.visitor));
    const resolved =
        cookie_resolved(env, request.cookie_user, request.cookie_issued_ms, request.sent_revokes);
    switch (resolved) {
        .user => |user| assert(call.user == user),
        .either => assert(call.user == request.cookie_user or call.user == 0),
    }
    if (env.prng.chance(env.swarm.handle_fails)) {
        env.stats.handle_failures += 1;
        return result_write(env, call, .failure, "\x01the handler threw");
    }
    request.session = if (!env.prng.chance(env.swarm.session)) .none else session_choose(env);
    var encoder: Encoder = .{ .buffer = env.answer };
    answer_head_encode(&encoder, request.session, 1);
    encoder.int(u16, write_sql.len);
    encoder.bytes(write_sql);
    encoder.int(u8, 2);
    encoder.value_hex(account_id(0));
    encoder.value_hex(request.tag);
    var page_buffer: [page_max]u8 = undefined;
    answer_tail_encode(&encoder, request_page(&page_buffer, request.tag));
    result_write(env, call, .success, encoder.written());
}

/// A session change: a sign-out, a sign-in as a new user, or a revoke
/// of a user some visitor has now (alone, or with a sign-in as it: the
/// same account on another browser, signing every other one out).
fn session_choose(env: *Env) Session {
    switch (env.prng.int_inclusive(u8, 3)) {
        0 => return .sign_out,
        1 => {},
        2, 3 => if (env.revokes_count + 1 < revokes_max) {
            const visitor = &env.visitors[env.prng.int_inclusive(u8, env.swarm.visitors_count - 1)];
            if (visitor.user != 0) {
                return if (env.prng.boolean())
                    .{ .revoke = visitor.user }
                else
                    .{ .revoke_sign_in = visitor.user };
            }
        },
        else => unreachable,
    }
    env.user_next += 1;
    return .{ .sign_in = env.user_next };
}

/// A stream's render, first or again: the version its CALL's row
/// carried, for the visitor and user the CALL named, and the ask its
/// path named.
fn stream_answer(env: *Env, call: Call, seen: HandleRender) void {
    const ask = ask_of_path(seen.path);
    const watcher = &env.watchers[ask.watcher];
    if (env.prng.chance(env.swarm.stream_fails)) {
        env.stats.stream_failures += 1;
        if (ask.nonce == watcher.nonce) watcher.failure_answered = true;
        return result_write(env, call, .failure, "\x01the handler threw");
    }
    assert(seen.row_set_count == 1);
    const version = row_version(seen.rows);
    assert(version >= 1);
    assert(version <= env.version);
    var page_buffer: [page_max]u8 = undefined;
    var encoder: Encoder = .{ .buffer = env.answer };
    answer_head_encode(&encoder, .none, 0);
    answer_tail_encode(&encoder, stream_page(
        &page_buffer,
        call.visitor,
        call.user,
        version,
        ask.watcher,
        ask.nonce,
    ));
    result_write(env, call, .success, encoder.written());
}

/// The version of the one row of one row set.
fn row_version(rows: []const u8) i64 {
    const header = protocol.read_row_set_header(rows, 0).?;
    const row_count = protocol.read_row_count(rows, header.pos).?;
    assert(row_count.count == 1);
    var pos = row_count.pos;
    var version: ?i64 = null;
    for (header.columns[0..header.count]) |column| {
        const read = protocol.read_value(rows, pos).?;
        pos = read.pos;
        if (std.mem.eql(u8, column.name, "version")) version = read.value.integer;
    }
    assert(pos == rows.len);
    return version.?;
}

/// A cron's run: nothing to do, nothing written.
fn cron_answer(env: *Env, call: Call, seen: HandleRender) void {
    assert(seen.path.len == 0);
    assert(seen.body.len == 0);
    var encoder: Encoder = .{ .buffer = env.answer };
    answer_head_encode(&encoder, .none, 0);
    answer_tail_encode(&encoder, null);
    result_write(env, call, .success, encoder.written());
}

fn request_of_body(env: *Env, body: []const u8) *Request {
    assert(body.len == Request.body_len);
    assert(std.mem.startsWith(u8, body, Request.body_head));
    assert(std.mem.endsWith(u8, body, Request.body_tail));
    const tag = stdx.parse_uuid(body[Request.body_head.len..][0..32]).?;
    const request = request_get(env, @intCast(tag)).?;
    assert(!request.answered);
    assert(request.commit == null);
    return request;
}

/// `[status_len][status "ok"][session][user, when the byte names one]
/// [keep][write_count][rows: unstated]`.
fn answer_head_encode(encoder: *Encoder, session: Session, write_count: u8) void {
    const status = "ok";
    encoder.int(u16, status.len);
    encoder.bytes(status);
    switch (session) {
        .none => encoder.int(u8, @intFromEnum(protocol.SessionByte.none)),
        .sign_out => encoder.int(u8, @intFromEnum(protocol.SessionByte.sign_out)),
        .sign_in, .revoke, .revoke_sign_in => |user| {
            assert(user != 0);
            const byte: protocol.SessionByte = switch (session) {
                .sign_in => .sign_in,
                .revoke => .revoke,
                .revoke_sign_in => .revoke_sign_in,
                else => unreachable,
            };
            encoder.int(u8, @intFromEnum(byte));
            std.mem.writeInt(
                u128,
                encoder.buffer[encoder.len..][0..protocol.session_user_size],
                user,
                .little,
            );
            encoder.len += protocol.session_user_size;
        },
    }
    encoder.int(u8, 0);
    encoder.int(u8, write_count);
    for (0..write_count) |_| {
        encoder.int(u8, @intFromEnum(protocol.RowsKind.unstated));
        encoder.int(u32, 0);
    }
}

/// `[dispatch_count][items]`: no dispatches, and the render's list
/// (protocol 19): the page as one html item, or no item for an
/// operation no render runs for (null).
fn answer_tail_encode(encoder: *Encoder, page: ?[]const u8) void {
    encoder.int(u8, 0);
    const html = page orelse return encoder.int(u8, 0);
    encoder.int(u8, 1);
    encoder.int(u8, @intFromEnum(protocol.ItemKind.html));
    encoder.int(u32, @intCast(html.len));
    encoder.bytes(html);
}

fn result_write(env: *Env, call: Call, flag: protocol.ResultFlag, data: []const u8) void {
    const slot = &env.server.shm_bus.region.?.slots[call.slot];
    const len = protocol.build_result(&slot.response, call.request_id, flag, data).?;
    shm_process.call_answer(slot, call.assignment, env.process, @intCast(len));
}
