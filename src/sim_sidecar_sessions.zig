//! Sidecar simulation tests: sessions. Who a request's cookie says is
//! asking, what each CALL tells the sidecar of it, and the cookie a
//! response sets when a handle signs in or out
//! (`docs/internal/decision-sessions.md`).
//!
//! Every request the harness sends carries a cookie signed for visitor
//! 1 and user 1 unless a test says otherwise (`SimIO.cookie`).

const std = @import("std");
const assert = std.debug.assert;
const sidecar_harness = @import("sim_sidecar_harness.zig");
const App = @import("app.zig");
const auth = @import("framework/auth.zig");
const marks = @import("framework/marks.zig");
const constants = @import("framework/constants.zig");
const sim_io = @import("sim_io.zig");
const test_key = sim_io.test_key;
const native_project = @import("project");
const native_script = sidecar_harness.native_script;
const native_path = sidecar_harness.native_path;
const two_trips_path = sidecar_harness.two_trips_path;
const TestHarness = sidecar_harness.TestHarness;
const slots_in_stage = sidecar_harness.slots_in_stage;
const one_slot_handle_pending = sidecar_harness.one_slot_handle_pending;
const one_slot_waits_for_the_turn = sidecar_harness.one_slot_waits_for_the_turn;

const default_identity: auth.CookieIdentity = .{
    .visitor = 1,
    .user = 1,
    .issued_ms = sim_io.cookie_issued_ms,
};
const user_signed_in: u128 = 0x00112233445566778899aabbccddeeff;

const row_new = "INSERT INTO login_codes (email, code, expires_at) VALUES ('c', 'd', 1);";
const row_taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', 'b', 1);";

comptime {
    assert(native_project.native_operation.is_mutation());
    assert(App.Operation.update_product.is_mutation());
}

/// A visitor and a user: what a CALL names, and a cookie without its
/// stamp.
const Who = struct { visitor: u128, user: u128 };

fn who(cookie: auth.CookieIdentity) Who {
    return .{ .visitor = cookie.visitor, .user = cookie.user };
}

/// The visitor and user the last request CALL named.
fn call_last(h: *TestHarness) Who {
    assert(h.sidecar.call_times_count > 0);
    const call = h.sidecar.call_times[h.sidecar.call_times_count - 1];
    return .{ .visitor = call.visitor, .user = call.user };
}

/// The cookie a response sets: it names `expected`, and is stamped at
/// a time the server's clock has been at, not before the tests' start:
/// or, with a revoke, a millisecond after its cutoff, which is that time
/// (`Revocations.stamp`).
fn cookie_naming(
    h: *const TestHarness,
    resp: sim_io.SimIO.HttpResponse,
    expected: Who,
) !auth.CookieIdentity {
    const cookie = (try resp.cookie()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(expected, who(cookie));
    try std.testing.expect(cookie.issued_ms >= sim_io.cookie_issued_ms);
    try std.testing.expect(cookie.issued_ms <= h.server.state_machine.now_ms + 1);
    return cookie;
}

/// Whether the row `row_new` inserts is in the database.
fn row_new_committed(h: *TestHarness) bool {
    if (!h.storage.execute(row_new, .{})) return true;
    assert(h.storage.execute("DELETE FROM login_codes WHERE email = 'c';", .{}));
    return false;
}

test "sessions: a CALL names the cookie's visitor and user, and the page sets no cookie" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expectEqual(who(default_identity), call_last(&h));
    try std.testing.expectEqual(@as(?auth.CookieIdentity, null), try resp.cookie());
}

test "sessions: a sign-in sets the cookie with the commit: the same visitor, the new user" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.write_sql = row_new;
    h.sidecar.session = .{ .sign_in = user_signed_in };
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expect(row_new_committed(&h));
    const cookie = (try resp.cookie()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(default_identity.visitor, cookie.visitor);
    try std.testing.expectEqual(user_signed_in, cookie.user);

    // The next request, with that cookie, is the user's.
    h.prepare_next_request();
    h.sidecar.write_sql = null;
    h.sidecar.session = .none;
    h.io.cookie = .{ .signed = cookie };
    h.inject_post();
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_next.expect_ok();
    try std.testing.expectEqual(who(cookie), call_last(&h));
    try std.testing.expectEqual(@as(?auth.CookieIdentity, null), try resp_next.cookie());
}

test "sessions: a sign-out keeps the visitor and clears the user" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.session = .sign_out;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    const cookie = (try resp.cookie()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(default_identity.visitor, cookie.visitor);
    try std.testing.expectEqual(@as(u128, 0), cookie.user);
}

test "sessions: a request with no cookie is a new visitor, named by its CALL and its cookie" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.io.cookie = .none;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    const called = call_last(&h);
    try std.testing.expect(called.visitor != 0);
    try std.testing.expectEqual(@as(u128, 0), called.user);
    const cookie = try cookie_naming(&h, resp, called);

    // Sent back, the cookie is the same visitor, and nothing new is set.
    h.prepare_next_request();
    h.io.cookie = .{ .signed = cookie };
    h.inject_post();
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_next.expect_ok();
    try std.testing.expectEqual(who(cookie), call_last(&h));
    try std.testing.expectEqual(@as(?auth.CookieIdentity, null), try resp_next.cookie());

    // Another request with no cookie is another visitor.
    h.prepare_next_request();
    h.io.cookie = .none;
    h.inject_post();
    const resp_other = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_other.expect_ok();
    try std.testing.expect(call_last(&h).visitor != cookie.visitor);
}

test "sessions: a cross-site write is refused before it is anyone's; from the site it signs in" {
    // The attack `SameSite=Lax` leaves: a form on another site posts to
    // a sign-in, sent without the cookie. Refused, it reaches no
    // handler, mints no visitor and sets no cookie (the browser keeps
    // its own), and leaves no record (no slot). The page names the cause
    // and the headers, escaped, with `--failures-on-page`.
    for ([_]bool{ false, true }) |is_call| {
        var h: TestHarness = undefined;
        try h.init();
        defer h.deinit();

        try h.failures_record(16, true);
        h.failures_on_page("tiger_web.db");
        h.connect_sidecar();
        h.connect_http();
        h.io.cookie = .none;
        h.sidecar.write_sql = row_new;
        h.sidecar.session = .{ .sign_in = user_signed_in };
        const call = "Kissly-Request: 0000000000000000000000000000a11e 1\r\n" ++
            sidecar_harness.engine_build_header;
        const site_other = "Host: shop.example\r\nOrigin: https://<evil>.example\r\n";
        const site_own = "Host: shop.example\r\nOrigin: https://shop.example\r\n";
        const calls_before = h.sidecar.call_times_count;
        var body_buffer: [128]u8 = undefined;
        h.io.inject_post_with_headers(
            TestHarness.http_slot,
            "/products",
            h.post_body(&body_buffer),
            if (is_call) call ++ site_other else site_other,
        );
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        if (is_call) {
            try resp.expect_failure_notice(.failed);
        } else {
            try resp.expect_failure(.failed);
        }
        try std.testing.expectEqual(@as(?auth.CookieIdentity, null), try resp.cookie());
        try std.testing.expectEqual(calls_before, h.sidecar.call_times_count);
        try std.testing.expect(!row_new_committed(&h));
        try std.testing.expectEqual(@as(u64, 0), h.failures.?.written);
        for ([_][]const u8{
            "<code>origin_other_host</code>",
            "Sec-Fetch-Site  (not sent)&#10;",
            "Origin          https://&lt;evil&gt;.example&#10;",
            "Host            shop.example</pre>",
        }) |part| {
            try std.testing.expect(std.mem.indexOf(u8, resp.body, part) != null);
        }
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "<evil>") == null);

        // The same form on the shop's own page.
        h.prepare_next_request();
        h.io.inject_post_with_headers(
            TestHarness.http_slot,
            "/products",
            h.post_body(&body_buffer),
            if (is_call) call ++ site_own else site_own,
        );
        const resp_site = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp_site.expect_ok();
        try std.testing.expect(row_new_committed(&h));
        const cookie = (try resp_site.cookie()) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(user_signed_in, cookie.user);
    }
}

test "sessions: a forged cookie, or one of the old format, is a new visitor" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var forged_buf: [auth.cookie_value_max]u8 = undefined;
    const forged = auth.sign_cookie(&forged_buf, .{
        .visitor = 5,
        .user = 6,
        .issued_ms = sim_io.cookie_issued_ms,
    }, test_key);
    // The user's last digit changed: the signature no longer holds.
    forged_buf[64] = if (forged_buf[64] == '7') '8' else '7';
    // The format before sessions: a user id, a dot, a signature.
    const old = "00000000000000000000000000000001." ++ "ab" ** 32;
    for ([_][]const u8{ forged, old }) |value| {
        h.io.cookie = .{ .raw = value };
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp.expect_ok();
        const called = call_last(&h);
        try std.testing.expect(called.visitor != 0);
        try std.testing.expect(called.visitor != 5);
        try std.testing.expectEqual(@as(u128, 0), called.user);
        _ = try cookie_naming(&h, resp, called);
        h.prepare_next_request();
    }
}

test "sessions: a write that fails sets no session; a new visitor still gets its cookie" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try std.testing.expect(h.storage.execute(row_taken, .{}));
    h.sidecar.write_sql = row_new;
    h.sidecar.write_sql_second = row_taken;
    h.sidecar.session = .{ .sign_in = user_signed_in };

    // A visitor the cookie names: no cookie at all.
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.failed);
    try std.testing.expect(!row_new_committed(&h));
    try std.testing.expectEqual(@as(?auth.CookieIdentity, null), try resp.cookie());

    // A new visitor: its cookie, and no one signed in.
    h.prepare_next_request();
    h.io.cookie = .none;
    h.inject_post();
    const resp_new = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_new.expect_failure(.failed);
    const called = call_last(&h);
    _ = try cookie_naming(&h, resp_new, .{ .visitor = called.visitor, .user = 0 });
}

test "sessions: a handle that fails sets no session" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.handle_fails = true;
    h.sidecar.session = .sign_out;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.failed);
    try std.testing.expectEqual(@as(?auth.CookieIdentity, null), try resp.cookie());
}

test "sessions: a sign-in as user zero is refused whole, as a violation" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.write_sql = row_new;
    h.sidecar.session = .{ .sign_in = 0 };
    const mark = marks.check("names user zero in its session change");
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    try std.testing.expect(!row_new_committed(&h));
    try std.testing.expectEqual(@as(?auth.CookieIdentity, null), try resp.cookie());
    h.run_until(TestHarness.sidecar_disconnected);
    try std.testing.expectEqual(@as(usize, 1), h.kills().len);
}

test "sessions: an operation a run submitted that signs in is refused; its failure one commits" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const wal_op_dispatched = try h.dispatch_worker();

    h.sidecar.submitted_session = .{ .sign_in = user_signed_in };
    const mark = marks.check("has no browser (submitted by a worker, or a cron)");
    h.worker_answer(.{ .named = .{
        .operation = sidecar_harness.worker_named,
        .id = sidecar_harness.worker_dispatch_id,
        .data = "{\"charge_id\":\"ch_1\"}",
    } });
    h.run_until(TestHarness.sidecar_disconnected);
    try mark.expect_hit();
    try std.testing.expectEqual(
        sidecar_harness.worker_named,
        h.sidecar.submitted_handle_last.?.operation,
    );
    // The run's end, and its named operation's failure, each entry 5.
    try std.testing.expectEqual(wal_op_dispatched + 2, h.wal.?.op);

    // Refused, the run's failure operation is submitted in its place,
    // told the operation failed, and resolves the dispatch.
    h.sidecar.submitted_session = .none;
    h.sidecar_replace_closed();
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(
        App.worker_failure(sidecar_harness.worker_operation),
        h.sidecar.submitted_handle_last.?.operation,
    );
    try std.testing.expectEqual(wal_op_dispatched + 3, h.wal.?.op);
}

test "sessions: a cron's run that signs out is refused as a failure of the run" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar_unsettled();
    h.sidecar.cron_operation = .purge_login_codes;
    h.sidecar.cron_session = .sign_out;
    const mark = marks.check("has no browser (submitted by a worker, or a cron)");
    h.run_until(TestHarness.sidecar_disconnected);
    try mark.expect_hit();
    const purge_index = for (App.crons, 0..) |operation, index| {
        if (operation == .purge_login_codes) break index;
    } else unreachable;
    try std.testing.expectEqual(@as(u32, 1), h.server.cron_schedule.entries[purge_index].failures);
}

/// The identity the server's connection of an HTTP client holds.
fn connection_identity(h: *TestHarness, client: usize) App.Identity {
    for (h.server.connections) |*conn| {
        if (conn.fd == h.io.clients[client].fd and conn.state != .free) return conn.identity.?;
    }
    unreachable;
}

fn one_connection_waits(h: *TestHarness) bool {
    return h.server.mutation_waiting_head != null;
}

test "sessions: a request keeps its identity while it waits for the mutation turn (one trip)" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.io.inject_put(
        TestHarness.http_slot,
        "/products/aabbccdd11223344aabbccdd11223344",
        "{\"name\":\"A\"}",
    );
    h.run_server_until(one_slot_handle_pending);
    h.io.cookie = .none;
    h.io.inject_put(
        TestHarness.http_slot_b,
        "/products/bbccddee22334455bbccddee22334455",
        "{\"name\":\"B\"}",
    );
    h.run_server_until(one_connection_waits);
    // Resolved once, before the wait: a new visitor.
    const waiting = connection_identity(&h, TestHarness.http_slot_b);
    try std.testing.expect(waiting.is_new_visitor);

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.call_times_count);
    try std.testing.expectEqual(waiting.visitor, h.sidecar.call_times[1].visitor);
    _ = try cookie_naming(&h, resps.b, .{ .visitor = waiting.visitor, .user = 0 });
}

test "sessions: a request keeps its identity while it waits for the mutation turn (two trips)" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    // Two new visitors: each has its own.
    h.io.cookie = .none;
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"name\":\"A\"}");
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, "{\"name\":\"B\"}");
    h.run_server_until(two_slots_route_prefetch_pending);
    h.sidecar.tick();
    h.run_server_until(one_slot_waits_for_the_turn);
    const waiting_slot = for (h.server.pipeline_slots) |*slot| {
        if (slot.stage == .execute_route_prefetch) break slot;
    } else unreachable;
    const waiting = waiting_slot.identity.?;
    const waiting_client: usize = if (waiting_slot.connection.?.fd ==
        h.io.clients[TestHarness.http_slot].fd) TestHarness.http_slot else TestHarness.http_slot_b;

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    // Each request's two CALLs named its own visitor.
    try std.testing.expectEqual(@as(u32, 4), h.sidecar.call_times_count);
    var waiting_calls: u32 = 0;
    for (h.sidecar.call_times[0..4]) |call| {
        try std.testing.expect(call.visitor != 0);
        if (call.visitor == waiting.visitor) waiting_calls += 1;
    }
    try std.testing.expectEqual(@as(u32, 2), waiting_calls);
    const resp_waiting = if (waiting_client == TestHarness.http_slot) resps.a else resps.b;
    _ = try cookie_naming(&h, resp_waiting, .{ .visitor = waiting.visitor, .user = 0 });
}

fn two_slots_route_prefetch_pending(h: *TestHarness) bool {
    return slots_in_stage(h, .route_prefetch_pending) == 2;
}

test "sessions: a native handle is told the identity it waited with, and signs in" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    native_script.dispatch_count = 0;
    native_script.session = .{ .sign_in = user_signed_in };
    // A sidecar mutation holds the turn; the native one waits for it.
    h.io.inject_put(
        TestHarness.http_slot,
        "/products/aabbccdd11223344aabbccdd11223344",
        "{\"name\":\"A\"}",
    );
    h.run_server_until(one_slot_handle_pending);
    h.io.cookie = .none;
    h.io.inject_post(TestHarness.http_slot_b, native_path, "");
    h.run_server_until(one_connection_waits);
    const waiting = connection_identity(&h, TestHarness.http_slot_b);
    try std.testing.expect(waiting.is_new_visitor);

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    try std.testing.expectEqual(waiting, native_script.identity_seen.?);
    _ = try cookie_naming(&h, resps.b, .{ .visitor = waiting.visitor, .user = user_signed_in });
}

test "sessions: the page of writes saved and not shown carries the session's cookie" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 0;
    native_script.session = .{ .sign_in = user_signed_in };
    native_script.render_len = sidecar_harness.Server.Answers.native_page_max + 1;
    h.io.inject_post_call(TestHarness.http_slot, native_path, "", App.engine_build);
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure_notice(.saved_not_shown);
    _ = try cookie_naming(&h, resp, .{
        .visitor = default_identity.visitor,
        .user = user_signed_in,
    });
}

// --- Expiry and revocation ---

/// A cookie of visitor `visitor` and user `user`, stamped `issued_ms`.
fn cookie_stamped(visitor: u128, user: u128, issued_ms: i64) sim_io.SimIO.RequestCookie {
    return .{ .signed = .{ .visitor = visitor, .user = user, .issued_ms = issued_ms } };
}

/// One request with `cookie` that answers no session change: who its
/// CALL named, and the cookie its response set, if any.
fn request_as(h: *TestHarness, cookie: sim_io.SimIO.RequestCookie) !struct {
    called: Who,
    cookie: ?auth.CookieIdentity,
} {
    h.prepare_next_request();
    h.sidecar.session = .none;
    h.sidecar.write_sql = null;
    h.io.cookie = cookie;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    const called = call_last(h);
    const set = try resp.cookie();
    if (set != null) _ = try cookie_naming(h, resp, called);
    return .{ .called = called, .cookie = set };
}

test "sessions: a revoke ends the user's cookies; the next request names nobody, rewritten" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.write_sql = row_new;
    h.sidecar.session = .{ .revoke = default_identity.user };
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expect(row_new_committed(&h));
    // A plain revoke changes no browser's cookie by itself.
    try std.testing.expectEqual(@as(?auth.CookieIdentity, null), try resp.cookie());
    const before_ms = h.storage.revoked_read(default_identity.user) orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(before_ms >= default_identity.issued_ms);
    try std.testing.expect(before_ms <= h.sm.now_ms);

    // The same cookie again: its visitor, nobody signed in, and the
    // cookie that says so.
    const mark = marks.check("session: revoked");
    const after = try request_as(&h, .{ .signed = default_identity });
    try mark.expect_hit();
    const nobody: Who = .{ .visitor = default_identity.visitor, .user = 0 };
    try std.testing.expectEqual(nobody, after.called);
    const rewritten = after.cookie orelse return error.TestUnexpectedResult;

    // The rewritten cookie names nobody and is not set again.
    const next = try request_as(&h, .{ .signed = rewritten });
    try std.testing.expectEqual(nobody, next.called);
    try std.testing.expectEqual(@as(?auth.CookieIdentity, null), next.cookie);
}

test "sessions: a revoke and sign-in keeps this browser and ends the user's others" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const other = cookie_stamped(2, user_signed_in, sim_io.cookie_issued_ms);
    // Both browsers are the user's before the revoke.
    try std.testing.expectEqual(
        Who{ .visitor = 2, .user = user_signed_in },
        (try request_as(&h, other)).called,
    );

    h.prepare_next_request();
    h.io.cookie = cookie_stamped(1, user_signed_in, sim_io.cookie_issued_ms);
    h.sidecar.session = .{ .revoke_sign_in = user_signed_in };
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    const kept = try cookie_naming(&h, resp, .{ .visitor = 1, .user = user_signed_in });
    const before_ms = h.storage.revoked_read(user_signed_in) orelse
        return error.TestUnexpectedResult;
    // Stamped after the cutoff it wrote, so the revoke does not end it.
    try std.testing.expect(kept.issued_ms > before_ms);

    const this = try request_as(&h, .{ .signed = kept });
    try std.testing.expectEqual(Who{ .visitor = 1, .user = user_signed_in }, this.called);
    try std.testing.expectEqual(@as(?auth.CookieIdentity, null), this.cookie);

    const ended = try request_as(&h, other);
    try std.testing.expectEqual(Who{ .visitor = 2, .user = 0 }, ended.called);
    _ = ended.cookie orelse return error.TestUnexpectedResult;

    // Another user's cookie, stamped as early, is untouched.
    const another = try request_as(&h, .{ .signed = default_identity });
    try std.testing.expectEqual(who(default_identity), another.called);
    try std.testing.expectEqual(@as(?auth.CookieIdentity, null), another.cookie);
}

test "sessions: a cookie ends 30 days after its stamp, and one stamped ahead of the clock" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const hour_ms = std.time.ms_per_hour;
    const lifetime_ms = constants.session_lifetime_ms;
    const ahead_ms = constants.session_issued_ahead_max_ms;
    const Case = struct { issued_offset_ms: i64, ends: bool, mark: []const u8 };
    const cases = [_]Case{
        .{ .issued_offset_ms = -lifetime_ms - hour_ms, .ends = true, .mark = "session: expired" },
        .{ .issued_offset_ms = -lifetime_ms + hour_ms, .ends = false, .mark = "session: expired" },
        .{
            .issued_offset_ms = ahead_ms + hour_ms,
            .ends = true,
            .mark = "session: issued ahead of the clock",
        },
        .{
            .issued_offset_ms = @divExact(ahead_ms, 2),
            .ends = false,
            .mark = "session: issued ahead of the clock",
        },
    };
    for (cases) |case| {
        // The request is dispatched a few ticks after this: an hour
        // either side, or half the margin ahead, is not near an edge.
        const issued_ms = h.sm.now_ms + case.issued_offset_ms;
        const mark = marks.check(case.mark);
        const result = try request_as(&h, cookie_stamped(3, user_signed_in, issued_ms));
        if (case.ends) {
            try mark.expect_hit();
            try std.testing.expectEqual(Who{ .visitor = 3, .user = 0 }, result.called);
            _ = result.cookie orelse return error.TestUnexpectedResult;
        } else {
            try mark.expect_not_hit();
            try std.testing.expectEqual(Who{ .visitor = 3, .user = user_signed_in }, result.called);
            try std.testing.expectEqual(@as(?auth.CookieIdentity, null), result.cookie);
        }
    }
}

test "sessions: a revoke whose transaction fails revokes nobody" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try std.testing.expect(h.storage.execute(row_taken, .{}));
    h.sidecar.write_sql = row_new;
    h.sidecar.write_sql_second = row_taken;
    h.sidecar.session = .{ .revoke = default_identity.user };
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.failed);
    try std.testing.expect(!row_new_committed(&h));
    try std.testing.expectEqual(@as(?i64, null), h.storage.revoked_read(default_identity.user));

    h.sidecar.write_sql_second = null;
    const after = try request_as(&h, .{ .signed = default_identity });
    try std.testing.expectEqual(who(default_identity), after.called);
}

test "sessions: a revoke from a read operation is refused with the page" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    assert(!App.Operation.logout.is_mutation());
    h.sidecar.session = .{ .revoke = default_identity.user };
    const mark = marks.check("sidecar: read action");
    h.io.inject_post(TestHarness.http_slot, "/logout", "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    // Not a violation: the sidecar stays.
    try std.testing.expect(h.server.sidecar_any_ready());
    try std.testing.expectEqual(@as(?i64, null), h.storage.revoked_read(default_identity.user));
}

test "sessions: a revoke with no writes has its log entry, which records it" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_before = h.wal.?.op;
    h.sidecar.session = .{ .revoke = user_signed_in };
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    const header = try h.wal_entry_last();
    try std.testing.expectEqual(@as(u8, 0), header.write_count);
    try std.testing.expectEqual(@as(u8, 1), header.revoke);
    const recorded = (try h.wal_revocation_last()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(user_signed_in, recorded.user);
    try std.testing.expectEqual(h.storage.revoked_read(user_signed_in).?, recorded.before_ms);
}

test "sessions: an operation a run submitted may revoke" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();
    h.sidecar.submitted_session = .{ .revoke = user_signed_in };
    h.worker_answer(.{ .named = .{
        .operation = sidecar_harness.worker_named,
        .id = sidecar_harness.worker_dispatch_id,
        .data = "{}",
    } });
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expect(h.server.sidecar_any_ready());
    const recorded = (try h.wal_revocation_last()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(user_signed_in, recorded.user);
    try std.testing.expectEqual(h.storage.revoked_read(user_signed_in).?, recorded.before_ms);

    // A cookie of the user, stamped before, names nobody now.
    const ended = try request_as(&h, cookie_stamped(4, user_signed_in, sim_io.cookie_issued_ms));
    try std.testing.expectEqual(Who{ .visitor = 4, .user = 0 }, ended.called);
}

test "sessions: a cron's run may revoke" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.sidecar.cron_operation = .purge_login_codes;
    h.sidecar.cron_session = .{ .revoke = user_signed_in };
    h.connect_sidecar_unsettled();
    h.run_until(TestHarness.crons_settled);
    try std.testing.expect(h.server.sidecar_any_ready());
    try std.testing.expect(h.storage.revoked_read(user_signed_in) != null);
    for (h.server.cron_schedule.entries[0..App.crons.len]) |entry| {
        try std.testing.expectEqual(@as(u32, 0), entry.failures);
    }
}
