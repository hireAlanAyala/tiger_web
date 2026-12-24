//! The sidecar answer fuzzer's streams: the kept streams (their
//! re-renders, events and ends), the parked requests, the requests
//! written together on one connection, and the checks of a stream
//! request's response. Its own file because `sidecar_answer_fuzz.zig`
//! passed tidy's 256 KiB blob limit; it is part of that fuzzer, which
//! owns the environment (`Env`) these functions take.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;
const protocol = @import("framework/protocol.zig");
const constants = @import("framework/constants.zig");
const auth = @import("framework/auth.zig");
const sim_io = @import("sim_io.zig");
const failure_page = @import("framework/failure_page.zig");
const checksum = @import("framework/checksum.zig").checksum;
const SimIO = sim_io.SimIO;

const answer_fuzz = @import("sidecar_answer_fuzz.zig");
const App = answer_fuzz.App;
const Call = answer_fuzz.Call;
const Encoder = answer_fuzz.Encoder;
const EndReason = answer_fuzz.EndReason;
const Env = answer_fuzz.Env;
const HandleRenderSeen = answer_fuzz.HandleRenderSeen;
const Headers = answer_fuzz.Headers;
const ModelItem = answer_fuzz.ModelItem;
const ModelOut = answer_fuzz.ModelOut;
const RequestForm = answer_fuzz.RequestForm;
const StreamClient = answer_fuzz.StreamClient;
const StreamPlan = answer_fuzz.StreamPlan;
const answer_check = answer_fuzz.answer_check;
const answer_form_of = answer_fuzz.answer_form_of;
const answer_form_stream = answer_fuzz.answer_form_stream;
const calls_answer = answer_fuzz.calls_answer;
const client_close_wait = answer_fuzz.client_close_wait;
const client_connect = answer_fuzz.client_connect;
const client_connect_index = answer_fuzz.client_connect_index;
const client_connection = answer_fuzz.client_connection;
const cookie_check = answer_fuzz.cookie_check;
const dispatch_room = answer_fuzz.dispatch_room;
const either_handle_check = answer_fuzz.either_handle_check;
const engine_event_model = answer_fuzz.engine_event_model;
const entry_appended = answer_fuzz.entry_appended;
const http_client = answer_fuzz.http_client;
const issued_choose = answer_fuzz.issued_choose;
const items_page = answer_fuzz.items_page;
const items_parse = answer_fuzz.items_parse;
const kills_take = answer_fuzz.kills_take;
const live_route_operation = answer_fuzz.live_route_operation;
const nothing_changed = answer_fuzz.nothing_changed;
const notice_check = answer_fuzz.notice_check;
const page_max = answer_fuzz.page_max;
const pages_pool = answer_fuzz.pages_pool;
const park_client_first = answer_fuzz.park_client_first;
const parks_max = answer_fuzz.parks_max;
const pipeline_max = answer_fuzz.pipeline_max;
const request_connection = answer_fuzz.request_connection;
const request_poll = answer_fuzz.request_poll;
const request_ticks_max = answer_fuzz.request_ticks_max;
const result_write = answer_fuzz.result_write;
const route_build = @import("sidecar_answer_fuzz_answers.zig").route_build;
const sdk_page_max = answer_fuzz.sdk_page_max;
const session_valid = answer_fuzz.session_valid;
const set_cookie_of = answer_fuzz.set_cookie_of;
const sidecar_ensure = answer_fuzz.sidecar_ensure;
const snapshot = answer_fuzz.snapshot;
const snapshot_after = answer_fuzz.snapshot_after;
const sse = answer_fuzz.sse;
const stream_client_first = answer_fuzz.stream_client_first;
const stream_clients_count = answer_fuzz.stream_clients_count;
const stream_list_max = answer_fuzz.stream_list_max;
const test_key = answer_fuzz.test_key;
const tick = answer_fuzz.tick;
const users_pool = answer_fuzz.users_pool;
const visitors_pool = answer_fuzz.visitors_pool;
const worker_answer_maybe = answer_fuzz.worker_answer_maybe;
const worker_ensure = answer_fuzz.worker_ensure;

/// A planned stream request's cookie: signed for its visitor, signed in
/// as a user of the pool or not, stamped as any request's may be.
pub fn cookie_planned(env: *Env, visitor: u128) void {
    const prng = &env.prng;
    const request = &env.request;
    const user: u128 = if (prng.boolean()) 0 else users_pool[prng.index(&users_pool)];
    const identity: auth.CookieIdentity = .{
        .visitor = visitor,
        .user = user,
        .issued_ms = issued_choose(env, user),
    };
    request.cookie = identity;
    request.user_expected = if (session_valid(env, identity)) user else 0;
    env.io.cookie = .{ .raw = auth.sign_cookie(&request.cookie_buf, identity, test_key) };
}

/// The headers of a planned stream request: Datastar's, or the
/// engine's stream (`Kissly-Stream`, its build) of its page, a call when
/// its order is not 0.
pub fn headers_planned(plan: StreamPlan) Headers {
    return switch (plan.form) {
        .datastar => .{ .datastar = true, .kissly = null, .build = .absent, .stream = false },
        .engine => .{
            .datastar = false,
            .kissly = .{ .page = plan.page, .order = plan.order },
            .build = .right,
            .stream = true,
        },
        .page => unreachable,
    };
}

/// A stream request to keep: mostly by the visitor that holds most
/// kept streams, so that it fills its places; the engine's or
/// Datastar's; for the engine, now and then the key of a stream the
/// visitor holds, and now and then a call (an order not 0). On a stream
/// client that holds no stream, one ended by its client when none is.
pub fn stream_plan_make(env: *Env) StreamPlan {
    const prng = &env.prng;
    var counts: [visitors_pool.len]u32 = @splat(0);
    for (&env.streams) |*stream| {
        if (stream.state != .open) continue;
        const index = std.mem.indexOfScalar(u128, &visitors_pool, stream.visitor).?;
        counts[index] += 1;
    }
    const fullest = std.mem.indexOfMax(u32, &counts);
    const visitor = visitors_pool[
        if (prng.chance(PRNG.ratio(3, 4))) fullest else prng.index(&visitors_pool)
    ];
    const form: RequestForm = if (prng.boolean()) .engine else .datastar;
    var page = pages_pool[prng.index(&pages_pool)];
    if (form == .engine and prng.boolean()) {
        for (&env.streams) |*stream| {
            if (stream.state != .open or stream.form != .engine) continue;
            if (stream.visitor != visitor) continue;
            page = stream.page;
            break;
        }
    }
    const order: u32 = if (form == .engine and prng.chance(PRNG.ratio(1, 4)))
        prng.range_inclusive(u32, 1, std.math.maxInt(u32))
    else
        0;
    return .{
        .client = stream_client_free(env, visitor),
        .visitor = visitor,
        .form = form,
        .page = if (form == .engine) page else 0,
        .order = order,
    };
}

/// A stream client with no stream, its connection let go of: one idle,
/// or one whose stream its client ends now, another visitor's when it
/// can be, so that `visitor`'s places stay full.
pub fn stream_client_free(env: *Env, visitor: u128) usize {
    var chosen: ?usize = null;
    for (&env.streams, 0..) |*stream, index| {
        if (stream.state == .idle) {
            chosen = index;
            break;
        }
    }
    if (chosen == null) {
        const first = env.prng.index(&env.streams);
        for (0..stream_clients_count) |offset| {
            const index = (first + offset) % stream_clients_count;
            if (env.streams[index].visitor != visitor) {
                chosen = index;
                break;
            }
        } else chosen = first;
        stream_end_client(env, chosen.?);
    }
    const client = stream_client_first + chosen.?;
    client_close_wait(env, client);
    env.io.clients[client].recv_len = 0;
    return client;
}

/// The planned request is refused for no place, as the model of the
/// places says: its visitor holds `live_streams_per_visitor_max` kept
/// streams the server has no reason to have ended, and none of its key
/// (which it would replace). Otherwise it may be given its place or be
/// refused for another reason (its operation paused, its cookie across
/// a session change), not predicted here.
pub fn stream_room_refused(env: *const Env, plan: StreamPlan) bool {
    var certain: u32 = 0;
    for (&env.streams) |*stream| {
        if (stream.state != .open or stream.visitor != plan.visitor) continue;
        if (plan.form == .engine and stream.form == .engine and stream.page == plan.page) {
            return false;
        }
        if (!stream.end_may and !stream.end_must) certain += 1;
    }
    assert(certain <= constants.live_streams_per_visitor_max);
    return certain == constants.live_streams_per_visitor_max;
}

/// The client closes its stream's connection (or a refusal's the
/// server holds or is ending), and connects again once the server has
/// let go of it: the stream's place with it.
pub fn stream_client_close(env: *Env) void {
    assert(!env.request.active);
    const fd = env.io.clients[http_client].fd;
    client_close_wait(env, http_client);
    assert(env.io.clients[http_client].fd == fd);
    client_connect(env);
}

/// A stream's response, once its first chunk is whole: the first event,
/// a retry, or for the engine's call its failure's notice (for the
/// engine, either of these with the terminating chunk after it). Its
/// body is that chunk's bytes. A stream stays open; a Datastar refusal
/// is held: neither waits for the server to close.
pub fn stream_response_read(env: *Env) ?SimIO.HttpResponse {
    const client = &env.io.clients[env.request.client];
    const bytes = client.recv_buf[0..client.recv_len];
    const header_end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return null;
    const head = bytes[0 .. header_end + 2];
    // Chunked: no length.
    assert(std.mem.indexOf(u8, head, "Content-Length") == null);
    const rest = bytes[header_end + 4 ..];
    const chunk = switch (chunk_read(rest)) {
        .incomplete => return null,
        .chunk => |chunk| chunk,
    };
    // Never the terminating chunk first.
    assert(chunk.data.len > 0);
    const data = chunk.data;
    const after = rest[chunk.len..];
    const retry = std.mem.startsWith(u8, data, "retry: ");
    const notice = !retry and env.request.form == .engine and
        failure_page.notice_of(data) != null;
    var consumed: usize = header_end + 4 + chunk.len;
    if ((retry or notice) and env.request.form == .engine) {
        // Ended cleanly: the terminating chunk, and nothing after it.
        if (after.len < sse.stream_end_chunk.len) return null;
        assert(std.mem.eql(u8, after, sse.stream_end_chunk));
        consumed += sse.stream_end_chunk.len;
    }
    if (retry and env.request.form == .datastar) {
        // A Datastar stream is never ended with the terminating chunk.
        assert(!std.mem.startsWith(u8, after, "0\r\n"));
    }
    env.request.stream_response = if (retry) .retry else if (notice) .notice else .event;
    env.request.stream_consumed = @intCast(consumed);
    return .{ .status_code = 200, .body = data, .set_cookie = set_cookie_of(head) };
}

/// One chunk of a chunked response at the start of `bytes`: its data
/// (none for the terminating chunk) and the bytes it takes, size line
/// and CR LF included; or not all of it yet.
pub const ChunkRead = union(enum) {
    incomplete,
    chunk: struct { data: []const u8, len: usize },
};

pub fn chunk_read(bytes: []const u8) ChunkRead {
    const line_end = std.mem.indexOf(u8, bytes, "\r\n") orelse {
        // A size line is a few hex digits.
        assert(bytes.len <= sse.stream_chunk_head_max);
        return .incomplete;
    };
    const size = std.fmt.parseInt(u32, bytes[0..line_end], 16) catch
        @panic("sidecar answer fuzz: a stream's chunk size is not hexadecimal");
    const data_at = line_end + 2;
    if (bytes.len < data_at + size + 2) return .incomplete;
    assert(std.mem.eql(u8, bytes[data_at + size ..][0..2], "\r\n"));
    return .{ .chunk = .{ .data = bytes[data_at..][0..size], .len = data_at + size + 2 } };
}

/// Pair: the request holds a stream's place exactly when the model says
/// so (`stream_open`, `parse_route_prefetch_result_into_slot`).
pub fn stream_place_check(env: *Env) void {
    const conn = request_connection(env).?;
    const held = switch (env.server.live.place_of(env.server.connections, conn)) {
        .held => true,
        .none => false,
        // Ended by the server while it rendered: a revoke of its user
        // (a submitted operation's or a cron's; a request in flight is
        // this one). It is told to ask again, whatever its answer, and
        // its render runs on as a stream's.
        .ended => ended: {
            assert(env.request.user_ambiguous);
            assert(env.request.stream_held);
            env.request.stream_ended = true;
            break :ended true;
        },
    };
    assert(held == env.request.stream_held);
    if (held) assert(env.request.stream);
}

// =====================================================================
// Kept streams: re-renders, events, ends.
// =====================================================================

/// What the server must end a kept stream within, once it has a reason
/// to: at the commit of a session change or a revoke, at the re-render
/// that failed last, at the first event of a request of its key, at its
/// lifetime's end (`ServerStreams.periodic`, every tick); then the
/// engine's terminating chunk is sent within its hold.
pub const stream_end_ticks_max = constants.live_refusal_hold_ticks + 100;

/// A kept stream's lifetime, counted from when it was kept: it opened at
/// most a request's ticks before, and lives its lifetime spread by
/// `live_spread_percent` either way (`Streams.open_decide`).
pub const stream_lifetime_min_ticks = constants.live_lifetime_ticks *
    (100 - constants.live_spread_percent) / 100 - request_ticks_max;
pub const stream_lifetime_max_ticks = constants.live_lifetime_ticks *
    (100 + constants.live_spread_percent) / 100;

/// A stream's re-render (a write to a table its page read): a route
/// result and a handle answer, as a request of two trips has. For a
/// kept stream, valid: a page now and then the same as the last (not
/// sent), mostly another (sent, and read back as its event); now and
/// then failed, and always for a doomed stream, which the server ends
/// after `live_rerender_failures_max` in a row. For any other stream
/// (a drawn request's, or one its client ended), failed.
pub fn stream_rerender_answer(env: *Env, call: Call) void {
    const slot = &env.server.pipeline_slots[call.slot];
    assert(slot.kind == .stream);
    assert(slot.sidecar.request_id == call.request_id);
    assert(slot.stream != null);
    // Asked by no browser: no order of dispatch.
    assert(std.meta.eql(call.context.dispatch, @import("framework/http.zig").Dispatch.none));
    env.stats.results += 1;
    env.stats.stream_rerenders += 1;
    const fd = slot.connection.?.fd;
    if (env.request.active and env.request.plan != null and
        env.io.clients[env.request.client].fd == fd)
    {
        // A planned request whose first event its client has, all of
        // it (a stream is re-rendered only after its send ended), and
        // the driver has not taken yet.
        request_poll(env);
        assert(!env.request.active);
    }
    const index = stream_of_fd(env, fd) orelse return rerender_untracked(env, call);
    stream_read(env, index);
    const stream = &env.streams[index];
    if (stream.state != .open) return rerender_untracked(env, call);
    if (!stream.end_may and !stream.end_must) {
        // The identity its stream was opened with.
        assert(call.context.visitor == stream.visitor);
        assert(call.context.user == stream.user);
    }
    switch (call.kind) {
        .route_prefetch => rerender_route_answer(env, call, stream),
        .handle_render => rerender_handle_answer(env, call, stream),
        .submitted_prefetch => unreachable,
    }
}

pub fn rerender_untracked(env: *Env, call: Call) void {
    rerender_result(env, call, .failure, "");
}

/// A re-render's RESULT, taken: it changes nothing, and is no
/// violation.
pub fn rerender_result(env: *Env, call: Call, flag: protocol.ResultFlag, data: []const u8) void {
    const before = snapshot(env);
    result_write(env, call, @intFromEnum(flag), data);
    env.server.poll();
    const killed = kills_take(env);
    assert(!killed);
    const after = snapshot_after(env, before);
    nothing_changed(before, after, entry_appended(env, before, after));
}

pub fn rerender_route_answer(env: *Env, call: Call, stream: *StreamClient) void {
    const prng = &env.prng;
    if (stream.doomed or prng.chance(PRNG.ratio(1, 16))) {
        rerender_result(env, call, .failure, "");
        return rerender_failed(env, stream);
    }
    // Its own operation, and a query of `login_codes` at least: what it
    // reads, a write of which renders it again.
    var encoder: Encoder = .{ .buf = env.stream_answer };
    const record = route_build(env, &encoder, .{
        .operation = @intFromEnum(live_route_operation),
        .body_len = prng.int_inclusive(u32, 16),
        .queries = prng.range_inclusive(u8, 1, 2),
        .text_len = prng.int_inclusive(u32, 16),
    });
    assert(record.verdict == .accept);
    rerender_result(env, call, .success, env.stream_answer[0..record.len]);
}

pub fn rerender_handle_answer(env: *Env, call: Call, stream: *StreamClient) void {
    const prng = &env.prng;
    const seen = HandleRenderSeen.parse(call.args);
    assert(seen.operation == @intFromEnum(live_route_operation));
    assert(!seen.routed);
    // The last page taken was read, all of it: a stream is re-rendered
    // only after its send ended (`Streams.next`).
    assert(stream.pending_len == null);
    if (stream.doomed or prng.chance(PRNG.ratio(1, 16))) {
        rerender_result(env, call, .failure, "");
        return rerender_failed(env, stream);
    }
    var encoder: Encoder = .{ .buf = env.stream_answer };
    answer_head_write(&encoder);
    const list_at = encoder.len;
    assert(stream.last_len > 0);
    // The run's first page is the one sent last, and the next ones
    // another until one is sent, so that a seed with few re-renders
    // reaches both; then either.
    const drawn = prng.chance(PRNG.ratio(1, 3));
    const repeat = if (env.stats.rerenders_unchanged == 0)
        true
    else if (env.stats.rerenders_sent == 0)
        false
    else
        drawn;
    if (repeat) {
        encoder.bytes(stream.last[0..stream.last_len]);
    } else {
        list_write(prng, &encoder, prng.int_inclusive(u32, 1_500));
    }
    const list = env.stream_answer[list_at..encoder.len];
    rerender_result(env, call, .success, env.stream_answer[0..encoder.len]);
    // A page: the failures in a row are over.
    stream.failures_min = 0;
    stream.failures_max = 0;
    if (std.mem.eql(u8, list, stream.last[0..stream.last_len])) {
        // The page sent last: not sent again.
        env.stats.rerenders_unchanged += 1;
        return;
    }
    env.stats.rerenders_another += 1;
    stdx.copy_disjoint(.exact, u8, stream.pending[0..list.len], list);
    stream.pending_len = @intCast(list.len);
}

pub fn rerender_failed(env: *Env, stream: *StreamClient) void {
    env.stats.rerenders_failed += 1;
    stream.failures_min += 1;
    stream.failures_max += 1;
    if (stream.failures_max >= constants.live_rerender_failures_max) {
        const must = stream.failures_min >= constants.live_rerender_failures_max;
        stream_end_expect(env, stream, .failing, must);
    }
}

/// A handle answer's head as a read's valid answer has it: `ok`, no
/// session change, the keep byte 0, no write, no dispatch. Its list
/// follows.
pub fn answer_head_write(encoder: *Encoder) void {
    encoder.int(u16, 2);
    encoder.bytes("ok");
    encoder.int(u8, @intFromEnum(protocol.SessionByte.none));
    encoder.int(u8, 0);
    encoder.int(u8, 0);
    encoder.int(u8, 0);
}

/// A list of one to three html items whose join is `page_len` bytes of
/// letters, now and then with line breaks among them (LF, CR, CR LF).
pub fn list_write(prng: *PRNG, encoder: *Encoder, page_len: u32) void {
    const count = prng.range_inclusive(u8, 1, 3);
    encoder.int(u8, count);
    var left = page_len;
    for (0..count) |index| {
        const len = if (index + 1 == count) left else prng.int_inclusive(u32, left);
        encoder.int(u8, @intFromEnum(protocol.ItemKind.html));
        encoder.int(u32, len);
        encoder.letters(prng, len);
        if (len > 0 and prng.boolean()) {
            line_breaks_put(prng, encoder.buf[encoder.len - len ..][0..len]);
        }
        left -= len;
    }
    assert(left == 0);
}

/// Line breaks put among letters: LF or CR, a CR LF where two meet.
pub fn line_breaks_put(prng: *PRNG, bytes: []u8) void {
    assert(bytes.len > 0);
    const count = prng.range_inclusive(u32, 1, @min(bytes.len, 16));
    for (0..count) |_| {
        bytes[prng.index(bytes)] = if (prng.boolean()) '\n' else '\r';
    }
}

/// The server may end `stream` now (`must` false), or must have from
/// now on.
pub fn stream_end_expect(env: *Env, stream: *StreamClient, reason: EndReason, must: bool) void {
    assert(stream.state == .open);
    assert(reason != .none);
    if (must and !stream.end_must) {
        stream.end_must = true;
        stream.end_must_tick = env.server.tick_count;
        stream.end_reason = reason;
    }
    if (stream.end_reason == .none) stream.end_reason = reason;
    stream.end_may = true;
}

pub fn stream_of_fd(env: *const Env, fd: SimIO.fd_t) ?usize {
    for (&env.streams, 0..) |*stream, index| {
        if (stream.state != .open) continue;
        if (env.io.clients[stream_client_first + index].fd == fd) return index;
    }
    return null;
}

pub fn streams_poll(env: *Env) void {
    for (0..stream_clients_count) |index| stream_read(env, index);
}

/// Read what a kept stream's client has: whole chunks, each a heartbeat
/// or the event of the re-render page taken last, every byte; the
/// terminating chunk, or the server's close. Then the server's reasons to
/// end it, and how long it may be quiet.
pub fn stream_read(env: *Env, index: usize) void {
    const stream = &env.streams[index];
    if (stream.state != .open) return;
    const client = &env.io.clients[stream_client_first + index];
    const now = env.server.tick_count;
    var clean = false;
    // Bounded: each pass takes a chunk of the bytes the client holds.
    for (0..client.recv_len + 1) |_| {
        const chunk = switch (chunk_read(client.recv_buf[0..client.recv_len])) {
            .incomplete => break,
            .chunk => |chunk| chunk,
        };
        stream.active_tick = now;
        if (chunk.data.len == 0) {
            // The terminating chunk, and nothing after it.
            assert(client.recv_len == chunk.len);
            client.recv_len = 0;
            clean = true;
            break;
        }
        if (std.mem.eql(u8, chunk.data, stream_heartbeat)) {
            env.stats.heartbeats += 1;
        } else {
            stream_event_check(env, stream, chunk.data);
        }
        client_consume(client, chunk.len);
    } else unreachable;
    if (clean or client.server_closed) return stream_ended(env, index, clean);
    if (stream.end_must) {
        if (now -% stream.end_must_tick > stream_end_ticks_max) {
            std.debug.panic("sidecar answer fuzz: a kept stream the server must have ended " ++
                "is open (reason={s} form={s})", .{
                @tagName(stream.end_reason),
                @tagName(stream.form),
            });
        }
        return;
    }
    const age = now -% stream.kept_tick;
    if (age >= stream_lifetime_min_ticks) {
        stream_end_expect(env, stream, .lifetime, age >= stream_lifetime_max_ticks);
    }
    if (!stream.end_may) {
        // Never quiet for long: a heartbeat after `live_heartbeat_ms`.
        assert(now -% stream.active_tick <= 2 * constants.live_heartbeat_ticks);
    }
}

pub const stream_heartbeat = ":\n\n";

pub fn client_consume(client: *SimIO.SimClient, len: usize) void {
    assert(len <= client.recv_len);
    const remaining = client.recv_len - len;
    const rest = client.recv_buf[len..client.recv_len];
    stdx.copy_left(.exact, u8, client.recv_buf[0..remaining], rest);
    client.recv_len = @intCast(remaining);
}

/// A kept stream's event: the page of the re-render taken last, in the
/// stream's form, every byte, from this file's models.
pub fn stream_event_check(env: *Env, stream: *StreamClient, data: []const u8) void {
    const len = stream.pending_len orelse
        @panic("sidecar answer fuzz: a kept stream was sent an event no page was taken for");
    const list = stream.pending[0..len];
    const expected = stream_event_model(env, stream.form, list);
    assert(std.mem.eql(u8, data, expected));
    stdx.copy_disjoint(.exact, u8, stream.last[0..len], list);
    stream.last_len = len;
    stream.pending_len = null;
    env.stats.rerenders_sent += 1;
}

/// The event a stream of `form` is sent for a page of `list`: Datastar's
/// patch event of its html joined, or the engine's `kissly` event of its
/// items under the list's sum. Written into `env.expected_buf`.
pub fn stream_event_model(env: *Env, form: RequestForm, list: []const u8) []const u8 {
    var out: ModelOut = .{ .buf = env.expected_buf };
    switch (form) {
        .datastar => {
            const page_len = items_page(list, env.page_buf).?;
            datastar_event_model(&out, env.page_buf[0..page_len]);
        },
        .engine => {
            var items_buf: [protocol.items_max]ModelItem = undefined;
            const items = items_parse(list, &items_buf).?;
            engine_event_model(&out, checksum(list), items);
        },
        .page => unreachable,
    }
    return env.expected_buf[0..out.len];
}

/// Datastar's patch event of `page`: a data line of `elements` for each
/// of its lines (cut at CR LF, CR or LF; an empty page one empty line),
/// then the blank line.
pub fn datastar_event_model(out: *ModelOut, page: []const u8) void {
    out.raw("event: datastar-patch-elements\n");
    var start: usize = 0;
    // Bounded: a line for each line break, and the last.
    for (0..page.len + 1) |_| {
        const end = std.mem.indexOfAnyPos(u8, page, start, "\r\n");
        out.raw("data: elements ");
        out.raw(page[start .. end orelse page.len]);
        out.raw("\n");
        const at = end orelse break;
        const crlf = page[at] == '\r' and at + 1 < page.len and page[at + 1] == '\n';
        start = at + @as(usize, if (crlf) 2 else 1);
    } else unreachable;
    out.raw("\n");
}

/// A kept stream's end, seen by its client: the server had a reason to
/// end it, or a request of its key is being given its first event. The
/// engine's ends with the terminating chunk; Datastar's is cut, with at
/// most part of the chunk being sent.
pub fn stream_ended(env: *Env, index: usize, clean: bool) void {
    const stream = &env.streams[index];
    const client_index = stream_client_first + index;
    const client = &env.io.clients[client_index];
    if (!stream.end_may and !stream.end_must) {
        if (!replace_pending(env, stream)) {
            std.debug.panic("sidecar answer fuzz: a kept stream ended with no reason the " ++
                "server has to end it (form={s} clean={}): a request of its key not yet " ++
                "given its first event ends it?", .{ @tagName(stream.form), clean });
        }
        env.request.replaced_early = true;
        stream.end_reason = .replaced;
    }
    if (stream.form == .engine) {
        assert(clean);
    } else {
        assert(!clean);
        if (client.recv_len > 0) stream_cut_check(env, stream, client.recv_buf[0..client.recv_len]);
    }
    env.stats.streams_server_ended += 1;
    switch (stream.end_reason) {
        .none => unreachable,
        .replaced => env.stats.streams_replaced += 1,
        .session => env.stats.streams_ended_session += 1,
        .failing => env.stats.streams_ended_failing += 1,
        .lifetime => env.stats.streams_ended_lifetime += 1,
    }
    stream_reset(stream);
    client.recv_len = 0;
    if (client.connected) env.io.disconnect_client(client_index);
}

/// What a cut stream's client holds past its last whole chunk: part of
/// the chunk of a heartbeat or of the page taken last.
pub fn stream_cut_check(env: *Env, stream: *StreamClient, bytes: []const u8) void {
    const line_end = std.mem.indexOf(u8, bytes, "\r\n") orelse {
        assert(bytes.len < sse.stream_chunk_head_max);
        return;
    };
    const size = std.fmt.parseInt(u32, bytes[0..line_end], 16) catch unreachable;
    const data = bytes[line_end + 2 ..];
    if (size == stream_heartbeat.len and std.mem.startsWith(u8, stream_heartbeat, data)) return;
    const len = stream.pending_len.?;
    const expected = stream_event_model(env, stream.form, stream.pending[0..len]);
    assert(size == expected.len);
    if (data.len <= expected.len) {
        assert(std.mem.startsWith(u8, expected, data));
    } else {
        assert(std.mem.eql(u8, data[0..expected.len], expected));
        assert(std.mem.startsWith(u8, "\r\n", data[expected.len..]));
    }
}

/// A planned request of `stream`'s key is in flight, and the server has
/// opened its stream with its first event: rule 2 ends the stream it
/// replaces then, and not before.
pub fn replace_pending(env: *Env, stream: *const StreamClient) bool {
    const request = &env.request;
    if (!request.active) return false;
    const plan = request.plan orelse return false;
    if (plan.form != .engine or stream.form != .engine) return false;
    if (plan.visitor != stream.visitor or plan.page != stream.page) return false;
    const client = &env.io.clients[request.client];
    const received = client.recv_buf[0..client.recv_len];
    if (std.mem.startsWith(u8, received, sse.stream_status_and_headers)) {
        return true;
    }
    const conn = client_connection(env, request.client) orelse return false;
    return conn.state == .streaming;
}

pub fn stream_reset(stream: *StreamClient) void {
    stream.* = .{ .last = stream.last, .pending = stream.pending };
}

/// The planned request was given its first event: its stream is kept.
/// A kept stream of its key is replaced (rule 2: from that event on).
pub fn stream_adopt(env: *Env) void {
    const request = &env.request;
    const plan = request.plan.?;
    assert(request.stream_response == .event);
    const index = plan.client - stream_client_first;
    const stream = &env.streams[index];
    assert(stream.state == .idle);
    const context = request.context.?;
    assert(context.visitor == plan.visitor);
    assert(request.stream_list_len > 0);
    // Past its first event: what came after it, for its reads.
    client_consume(&env.io.clients[plan.client], request.stream_consumed);
    const now = env.server.tick_count;
    const last_len = request.stream_list_len;
    stream_reset(stream);
    stream.state = .open;
    stream.form = plan.form;
    stream.visitor = plan.visitor;
    stream.user = context.user;
    stream.page = plan.page;
    stream.last_len = last_len;
    stream.kept_tick = now;
    stream.active_tick = now;
    stream.doomed = env.prng.chance(PRNG.ratio(1, 6));
    env.stats.streams_kept += 1;
    if (plan.form != .engine) return;
    for (&env.streams, 0..) |*other, other_index| {
        if (other_index == index or other.state != .open) continue;
        if (other.form != .engine or other.visitor != plan.visitor) continue;
        if (other.page != plan.page) continue;
        stream_end_expect(env, other, .replaced, true);
    }
}

/// The list of a planned request's first event, kept for its stream: a
/// re-render of the same list is not sent.
pub fn stream_first_keep(env: *Env, list: []const u8) void {
    const plan = env.request.plan orelse return;
    const stream = &env.streams[plan.client - stream_client_first];
    assert(stream.state == .idle);
    assert(list.len > 0);
    assert(list.len <= stream_list_max);
    stdx.copy_disjoint(.exact, u8, stream.last[0..list.len], list);
    env.request.stream_list_len = @intCast(list.len);
}

/// A kept stream ended by its client: what came is read first, and the
/// driver goes on once the server let go of its connection.
pub fn stream_end_client(env: *Env, index: usize) void {
    stream_read(env, index);
    const stream = &env.streams[index];
    if (stream.state == .open) stream_reset(stream);
    const client = stream_client_first + index;
    client_close_wait(env, client);
    env.io.clients[client].recv_len = 0;
}

/// A client ends one of the kept streams: now and then a doomed one.
pub fn stream_client_end(env: *Env) void {
    const first = env.prng.index(&env.streams);
    for (0..stream_clients_count) |offset| {
        const index = (first + offset) % stream_clients_count;
        const stream = &env.streams[index];
        if (stream.state != .open) continue;
        if (stream.doomed and !env.prng.chance(PRNG.ratio(1, 4))) continue;
        return stream_end_client(env, index);
    }
}

pub fn streams_close_all(env: *Env) void {
    for (0..stream_clients_count) |index| {
        if (env.streams[index].state == .open) stream_end_client(env, index);
    }
}

/// At a long run's end: every kept stream lives until the server ends
/// it, at its lifetime's end at the latest.
pub fn streams_live_out(env: *Env) void {
    assert(!env.request.active);
    for (0..stream_lifetime_max_ticks + stream_end_ticks_max + request_ticks_max) |_| {
        for (&env.streams) |*stream| {
            if (stream.state == .open) break;
        } else return;
        tick(env);
        sidecar_ensure(env);
        worker_ensure(env);
        calls_answer(env);
        worker_answer_maybe(env);
        streams_poll(env);
    }
    @panic("sidecar answer fuzz: a kept stream outlived its lifetime");
}

// =====================================================================
// Parked requests: a large response that waits.
// =====================================================================

pub fn park_of_fd(env: *const Env, fd: SimIO.fd_t) ?usize {
    for (&env.parks, 0..) |*park, index| {
        if (park.active and env.io.clients[park_client_first + index].fd == fd) return index;
    }
    return null;
}

pub fn parks_large(env: *const Env) u8 {
    var count: u8 = 0;
    for (&env.parks) |*park| count += @intFromBool(park.active and park.large);
    return count;
}

/// A request on a client that reads nothing: its CALL answered with a
/// page over a connection's own buffer, which takes a large buffer while
/// it waits to be sent, or, with none free, is refused (`.nothing_applied`).
pub fn park_start(env: *Env) void {
    const index = for (&env.parks, 0..) |*park, index| {
        if (!park.active) break index;
    } else return;
    const client = park_client_first + index;
    client_close_wait(env, client);
    client_connect_index(env, client);
    env.io.stall_client(client, true);
    env.parks[index] = .{ .active = true };
    env.io.inject_bytes(client, "GET /collections HTTP/1.1\r\n\r\n");
    for (0..request_ticks_max) |_| {
        tick(env);
        sidecar_ensure(env);
        worker_ensure(env);
        calls_answer(env);
        worker_answer_maybe(env);
        streams_poll(env);
        // Answered: its response waits for the client.
        if (client_connection(env, client).?.state == .sending) break;
    } else @panic("sidecar answer fuzz: a parked request was not answered");
    if (env.parks[index].large) env.stats.parked += 1;
}

pub fn park_answer(env: *Env, call: Call, index: usize) void {
    const prng = &env.prng;
    // `list_collections`: one trip, a navigation's page.
    assert(call.kind == .handle_render);
    const seen = HandleRenderSeen.parse(call.args);
    assert(answer_form_of(.page, @enumFromInt(seen.operation), false) == .page);
    env.stats.results += 1;
    const free = env.server.response_pool.free_count();
    assert(free == constants.response_large_buffers_max - parks_large(env));
    const page_len = prng.range_inclusive(u32, page_max(.connection, false) + 1, sdk_page_max());
    var encoder: Encoder = .{ .buf = env.answer };
    answer_head_write(&encoder);
    encoder.int(u8, 1);
    encoder.int(u8, @intFromEnum(protocol.ItemKind.html));
    encoder.int(u32, page_len);
    encoder.letters(prng, page_len);
    rerender_result(env, call, .success, env.answer[0..encoder.len]);
    if (free > 0) {
        assert(env.server.response_pool.free_count() == free - 1);
        env.parks[index].large = true;
    } else {
        // None free: refused, nothing applied, asking again can work.
        assert(env.server.response_pool.free_count() == 0);
        env.stats.large_exhausted += 1;
    }
}

/// A parked request's client goes: its large buffer is back.
pub fn park_release(env: *Env) void {
    const first = env.prng.index(&env.parks);
    for (0..parks_max) |offset| {
        const index = (first + offset) % parks_max;
        if (!env.parks[index].active) continue;
        const free = env.server.response_pool.free_count();
        const large = env.parks[index].large;
        env.parks[index] = .{};
        client_close_wait(env, park_client_first + index);
        assert(env.server.response_pool.free_count() == free + @intFromBool(large));
        return;
    }
}

pub fn parks_release_all(env: *Env) void {
    for (0..parks_max) |_| park_release(env);
    assert(parks_large(env) == 0);
    for (&env.parks) |*park| assert(!park.active);
}

// =====================================================================
// Requests written together on one connection.
// =====================================================================

/// Two to four requests in one write on the HTTP client (in one read
/// of the server's, now and then): `list_collections`, whose CALL is
/// answered with a page of its own, or the operation with a Zig
/// handler. Each draws its headers as a request sent alone does
/// (`headers_draw`) and is written by the same writer, so each is any
/// client, of any build, and may ask its connection closed. Each is
/// answered, in the order written, in the form its headers ask, until
/// an answer that closes the connection: the requests after that one
/// are not answered, and not run.
pub fn pipeline_run(env: *Env) void {
    assert(!env.request.active);
    const prng = &env.prng;
    const pipeline = &env.pipeline;
    pipeline.* = .{ .active = true, .count = prng.range_inclusive(u8, 2, pipeline_max) };
    // The least room for dispatches seen while they run: crons and
    // submitted runs answered meanwhile take room, and completions give
    // it back.
    var room = dispatch_room(env);
    var buf: [pipeline_max * answer_fuzz.request_bytes_max]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    for (pipeline.entries[0..pipeline.count]) |*entry| {
        const native = prng.chance(PRNG.ratio(1, 4));
        const headers = answer_fuzz.headers_draw(env);
        entry.* = .{ .request = answer_fuzz.request_modelled(headers, false, native) };
        var headers_buf: [256]u8 = undefined;
        const parts = [_][]const u8{answer_fuzz.headers_write(headers, &headers_buf)};
        var path_buf: [64]u8 = undefined;
        const path = if (native)
            std.fmt.bufPrint(&path_buf, "/orders/{x:0>32}/cancel", .{prng.int(u128) | 1}) catch
                unreachable
        else
            "/collections";
        answer_fuzz.request_bytes_write(
            stream.writer(),
            if (native) "POST" else "GET",
            path,
            false,
            "",
            &parts,
            if (native) "" else null,
        );
    }
    const client = &env.io.clients[http_client];
    assert(client.recv_len == 0);
    assert(!client.server_closed);
    env.io.recv_whole = prng.boolean();
    env.io.inject_bytes(http_client, stream.getWritten());
    var closes = false;
    for (0..@as(u32, pipeline.count) * request_ticks_max) |_| {
        tick(env);
        sidecar_ensure(env);
        worker_ensure(env);
        room = @min(room, dispatch_room(env));
        calls_answer(env);
        room = @min(room, dispatch_room(env));
        worker_answer_maybe(env);
        room = @min(room, dispatch_room(env));
        streams_poll(env);
        while (pipeline.read < pipeline.count and !closes) {
            // A response that says its connection closes ends at the
            // close: everything the server sent after its head is its
            // body, so a byte of a later request's answer fails it.
            const bytes = client.recv_buf[0..client.recv_len];
            const head_end = std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse break;
            const says_close =
                std.mem.indexOf(u8, bytes[0..head_end], "\r\nConnection: close") != null;
            if (says_close and !client.server_closed) break;
            const response = if (says_close)
                env.io.read_close_response(http_client).?
            else
                env.io.read_response(http_client) orelse break;
            closes = pipeline_response_check(env, pipeline.read, response, room);
            assert(closes == says_close);
            if (closes) client.recv_len = 0 else env.io.clear_response(http_client);
            pipeline.read += 1;
        }
        if (pipeline.read == pipeline.count or closes) break;
    } else @panic("sidecar answer fuzz: requests written together were not all answered");
    env.io.recv_whole = false;
    if (closes) {
        // The answer said its connection closes: the server closes it,
        // and the requests written after it are never run or answered.
        assert(client.server_closed);
        assert(client.recv_len == 0);
        for (pipeline.entries[pipeline.read..pipeline.count]) |*entry| {
            assert(entry.request.context == null);
        }
        if (pipeline.read < pipeline.count) env.stats.pipelines_cut += 1;
        client_close_wait(env, http_client);
        client_connect(env);
    } else {
        // Every one a document its request let the connection keep.
        assert(pipeline.read == pipeline.count);
        assert(!client.server_closed);
        assert(client_connection(env, http_client).?.state == .receiving);
    }
    pipeline.active = false;
    env.stats.pipelines += 1;
    env.stats.pipelined += pipeline.read;
    assert(client.recv_len == 0);
}

/// The CALL of the request written together that is next to have one:
/// the first not yet answered whose headers leave it one (not the Zig
/// handler's, not a call of another build). It carries the order of
/// dispatch that request stated, and a new visitor (no cookie was
/// sent). Answered with a page that names it.
pub fn pipeline_answer(env: *Env, call: Call) void {
    const pipeline = &env.pipeline;
    assert(call.kind == .handle_render);
    const seen = HandleRenderSeen.parse(call.args);
    const operation: App.Operation = @enumFromInt(seen.operation);
    assert(answer_form_of(.page, operation, false) == .page);
    const index = for (pipeline.entries[0..pipeline.count], 0..) |*entry, index| {
        if (entry.request.expect == .pending) break index;
    } else @panic("sidecar answer fuzz: a CALL of requests written together, past them");
    // One request of a connection at a time, in the order written.
    assert(index >= pipeline.read);
    const entry = &pipeline.entries[index];
    const request = &entry.request;
    assert(request.context == null);
    assert(std.meta.eql(call.context.dispatch, request.dispatch));
    assert(call.context.visitor != 0);
    assert(call.context.user == 0);
    request.context = call.context;
    request.answer_form = answer_form_of(request.form, operation, false);
    request.live = false;
    env.stats.results += 1;
    var page_buf: [64]u8 = undefined;
    const page = std.fmt.bufPrint(&page_buf, "<p>written together {d} {x}</p>", .{
        index,
        env.prng.int(u64),
    }) catch unreachable;
    var list: Encoder = .{ .buf = &entry.list };
    list.int(u8, 1);
    list.int(u8, @intFromEnum(protocol.ItemKind.html));
    list.int(u32, @intCast(page.len));
    list.bytes(page);
    entry.list_len = @intCast(list.len);
    var encoder: Encoder = .{ .buf = env.stream_answer };
    answer_head_write(&encoder);
    encoder.bytes(entry.list[0..entry.list_len]);
    // Taken, and nothing to check of the database after it: the next
    // request written together may run in the same poll (a Zig handler's
    // write) once this one's slot is free.
    const flag = @intFromEnum(protocol.ResultFlag.success);
    result_write(env, call, flag, env.stream_answer[0..encoder.len]);
    env.server.poll();
    assert(!kills_take(env));
    request.expect = .page;
}

/// The response to the `index`th request written together, held to
/// what a request sent alone is held to, by the same checks: what it
/// says of its connection, its cookie, and its answer in the form its
/// headers ask (the page of its CALL's answer or of the Zig handler,
/// the engine's notice to a call of another build), or a failure when
/// its CALL never came (its process went) or, for the operation with a
/// Zig handler, the dispatches outran the room. True when the answer
/// closes the connection.
pub fn pipeline_response_check(
    env: *Env,
    index: u8,
    response: SimIO.HttpResponse,
    room: u8,
) bool {
    const pipeline = &env.pipeline;
    const entry = &pipeline.entries[index];
    // The checks read the request in flight: this one, while they run.
    const request_kept = env.request;
    defer env.request = request_kept;

    env.request = entry.request;
    const request = &env.request;
    assert(response.status_code == 200);
    answer_fuzz.connection_check(env, response);
    cookie_check(env, response, .none);
    if (response.failure()) |outcome| assert(outcome != .saved_not_shown);
    switch (request.expect) {
        .native => {
            request.native_room_none = room < pipeline.count;
            answer_fuzz.native_check(env, response);
        },
        .out_of_date => {
            assert(request.context == null);
            notice_check(response, .out_of_date);
            env.stats.out_of_date += 1;
        },
        .page => {
            assert(response.failure() == null);
            answer_check(env, response, entry.list[0..entry.list_len]);
        },
        // Its CALL never came: its process went.
        .pending => answer_fuzz.failure_check(env, response, response.failure().?),
        else => unreachable,
    }
    switch (request.form) {
        .page => env.stats.pipelined_page += 1,
        .datastar => env.stats.pipelined_datastar += 1,
        .engine => env.stats.pipelined_engine += 1,
    }
    return request.close_expected;
}

/// The page the operation with a Zig handler renders (`native_script`'s
/// default).
pub const native_page = "<div>cancelled</div>";

/// A session change for `visitor` committed (`must`), or may have: the
/// kept streams of the visitor end.
pub fn streams_visitor_end(env: *Env, visitor: u128, must: bool) void {
    for (&env.streams) |*stream| {
        if (stream.state == .open and stream.visitor == visitor) {
            stream_end_expect(env, stream, .session, must);
        }
    }
}

/// A stream's response: the first event of the answer taken, every
/// byte; or the retry a request is told when its stream was refused (no
/// place, its operation paused) or its first page not given (refused,
/// failed, nothing applied), never the failure page. A stream's answer
/// changes no session: its cookie is a new visitor's or an ended
/// session's at most.
pub fn stream_response_check(env: *Env, response: SimIO.HttpResponse) void {
    const request = &env.request;
    assert(request.stream);
    assert(response.status_code == 200);
    cookie_check(env, response, .none);
    // The engine's stream request that is a call: its handler's failure
    // is told with the notice, not a retry (rule 3).
    const call = request.form == .engine and request.dispatch.order != 0;
    // Its place may have been ended while it rendered (a revoke of its
    // user): told to ask again, whatever its answer.
    const ended = request.stream_ended or request.user_ambiguous;
    switch (request.stream_response) {
        .none => unreachable,
        .event => {
            assert(!request.stream_ended);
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
            // A call is told to ask again only when no handler ran.
            if (call) assert(request.context == null or ended);
            if (!ended) switch (request.expect) {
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
                .page,
                .unmapped,
                .out_of_date,
                .cross_site,
                .invalid,
                .native,
                => std.debug.panic("sidecar answer fuzz: a stream's retry (expect={s})", .{
                    @tagName(request.expect),
                }),
            };
            env.stats.stream_retries += 1;
            env.stats.refused += 1;
        },
        .notice => {
            assert(call);
            assert(request.context == null or request.stream_held or request.stream_ambiguous);
            const notice = failure_page.notice_of(response.body).?;
            assert(notice == .failed or notice == .nothing_applied);
            notice_check(response, notice);
            // A request that held a slot (it made a CALL) gives its
            // reference.
            if (request.context != null) {
                assert(std.mem.indexOf(u8, response.body, "Reference: ") != null);
            }
            if (!ended and request.context != null) switch (request.expect) {
                .refused, .failed, .either_route => assert(notice == .failed),
                .nothing_applied => assert(notice == .nothing_applied),
                .pending_or_nothing_applied => assert(notice == .nothing_applied),
                .either_handle => {
                    assert(request.either_entry_len == 0);
                    assert(request.either_rows_delta == 0);
                    if (notice == .nothing_applied) assert(request.either_changes_delta == 0);
                },
                .pending,
                .page,
                .unmapped,
                .out_of_date,
                .cross_site,
                .invalid,
                .native,
                => std.debug.panic("sidecar answer fuzz: a stream's notice (expect={s})", .{
                    @tagName(request.expect),
                }),
            };
            env.stats.stream_notices += 1;
            env.stats.refused += 1;
        },
    }
}

/// A stream's retry: one SSE `retry` field, a whole number of
/// milliseconds over zero, and the blank line.
pub fn retry_check(body: []const u8) void {
    const prefix = "retry: ";
    assert(std.mem.startsWith(u8, body, prefix));
    assert(std.mem.endsWith(u8, body, "\n\n"));
    const digits = body[prefix.len .. body.len - 2];
    const retry_ms = std.fmt.parseInt(u32, digits, 10) catch
        @panic("sidecar answer fuzz: a stream's retry is not a number");
    assert(retry_ms > 0);
}
