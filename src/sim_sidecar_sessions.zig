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
const http_response = @import("framework/http_response.zig");
const test_key = @import("sim_io.zig").test_key;
const native_project = @import("project");
const native_script = sidecar_harness.native_script;
const native_path = sidecar_harness.native_path;
const two_trips_path = sidecar_harness.two_trips_path;
const TestHarness = sidecar_harness.TestHarness;
const slots_in_stage = sidecar_harness.slots_in_stage;
const one_slot_handle_pending = sidecar_harness.one_slot_handle_pending;
const one_slot_waits_for_the_turn = sidecar_harness.one_slot_waits_for_the_turn;

const default_identity: auth.CookieIdentity = .{ .visitor = 1, .user = 1 };
const user_signed_in: u128 = 0x00112233445566778899aabbccddeeff;

const row_new = "INSERT INTO login_codes (email, code, expires_at) VALUES ('c', 'd', 1);";
const row_taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', 'b', 1);";

comptime {
    assert(native_project.native_operation.is_mutation());
    assert(App.Operation.update_product.is_mutation());
}

/// The visitor and user the last request CALL named.
fn call_last(h: *TestHarness) auth.CookieIdentity {
    assert(h.sidecar.call_times_count > 0);
    const call = h.sidecar.call_times[h.sidecar.call_times_count - 1];
    return .{ .visitor = call.visitor, .user = call.user };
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
    try std.testing.expectEqual(default_identity, call_last(&h));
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
    try std.testing.expectEqual(cookie, call_last(&h));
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
    const cookie = (try resp.cookie()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(called, cookie);

    // Sent back, the cookie is the same visitor, and nothing new is set.
    h.prepare_next_request();
    h.io.cookie = .{ .signed = cookie };
    h.inject_post();
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_next.expect_ok();
    try std.testing.expectEqual(cookie, call_last(&h));
    try std.testing.expectEqual(@as(?auth.CookieIdentity, null), try resp_next.cookie());

    // Another request with no cookie is another visitor.
    h.prepare_next_request();
    h.io.cookie = .none;
    h.inject_post();
    const resp_other = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_other.expect_ok();
    try std.testing.expect(call_last(&h).visitor != cookie.visitor);
}

test "sessions: a forged cookie, or one of the old format, is a new visitor" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var forged_buf: [auth.cookie_value_max]u8 = undefined;
    const forged = auth.sign_cookie(&forged_buf, .{ .visitor = 5, .user = 6 }, test_key);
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
        try std.testing.expectEqual(@as(?auth.CookieIdentity, called), try resp.cookie());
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
    try std.testing.expectEqual(@as(?auth.CookieIdentity, .{
        .visitor = called.visitor,
        .user = 0,
    }), try resp_new.cookie());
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
    const mark = marks.check("signs in as user zero");
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    try std.testing.expect(!row_new_committed(&h));
    try std.testing.expectEqual(@as(?auth.CookieIdentity, null), try resp.cookie());
    h.run_until(TestHarness.sidecar_disconnected);
    try std.testing.expectEqual(@as(usize, 1), h.kills().len);
}

test "sessions: a worker's completion that signs in is refused, its dispatch dead" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const wal_op_dispatched = try h.dispatch_worker();

    h.sidecar.completion_session = .{ .sign_in = user_signed_in };
    const mark = marks.check("has no browser (a worker's completion or a cron)");
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.run_until(TestHarness.sidecar_disconnected);
    try mark.expect_hit();
    // Refused, it ends as dead in the log.
    try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);
    const seen = &h.sidecar.completion_last.?;
    try std.testing.expectEqual(sidecar_harness.worker_operation, seen.operation);
}

test "sessions: a cron's run that signs out is refused as a failure of the run" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar_unsettled();
    h.sidecar.cron_operation = .purge_login_codes;
    h.sidecar.cron_session = .sign_out;
    const mark = marks.check("has no browser (a worker's completion or a cron)");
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
    try std.testing.expectEqual(@as(?auth.CookieIdentity, .{
        .visitor = waiting.visitor,
        .user = 0,
    }), try resps.b.cookie());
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
    try std.testing.expectEqual(@as(?auth.CookieIdentity, .{
        .visitor = waiting.visitor,
        .user = 0,
    }), try resp_waiting.cookie());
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
    try std.testing.expectEqual(@as(?auth.CookieIdentity, .{
        .visitor = waiting.visitor,
        .user = user_signed_in,
    }), try resps.b.cookie());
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
    native_script.render_len = http_response.page_max(.connection, true) + 1;
    h.io.inject_post_datastar(TestHarness.http_slot, native_path, "");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure_datastar(.saved_not_shown);
    try std.testing.expectEqual(@as(?auth.CookieIdentity, .{
        .visitor = default_identity.visitor,
        .user = user_signed_in,
    }), try resp.cookie());
}
