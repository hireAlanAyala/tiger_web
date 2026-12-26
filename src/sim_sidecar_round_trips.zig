//! Sidecar simulation tests: routes and round trips. What a one-trip
//! CALL predicts and carries, reroutes, two-trip declarations, body
//! limits, and prefetch queries that fail.

const std = @import("std");
const sidecar_harness = @import("sim_sidecar_harness.zig");
const stdx = @import("stdx");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");
const sidecar_dispatch = @import("framework/sidecar_dispatch.zig");
const App = @import("app.zig");
const marks = @import("framework/marks.zig");
const http = @import("framework/http.zig");
const two_trips_path = sidecar_harness.two_trips_path;
const TestHarness = sidecar_harness.TestHarness;
const Declarations = sidecar_harness.Declarations;
const expect_declarations_refused = sidecar_harness.expect_declarations_refused;

/// One 1-RT request; returns the params section the sidecar was given.
fn test_params_seen(
    h: *TestHarness,
    path: []const u8,
    body: []const u8,
    params_buf: *[256]u8,
) ![]const u8 {
    h.io.inject_post(TestHarness.http_slot, path, body);
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    const seen = h.sidecar.route_seen orelse return error.TestUnexpectedResult;
    const params = seen.params();
    stdx.copy_disjoint(.exact, u8, params_buf[0..params.len], params);
    return params_buf[0..params.len];
}

test "1-RT: an id the handler's route takes from the body is predicted from the body" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const text = @intFromEnum(protocol.TypeTag.text);
    var params_buf: [256]u8 = undefined;
    const params = try test_params_seen(
        &h,
        "/products",
        "{\"id\":\"aabbccdd11223344aabbccdd11223344\",\"name\":\"Widget\"}",
        &params_buf,
    );
    try std.testing.expectEqualSlices(
        u8,
        [_]u8{ 1, 1, text, 0, 32 } ++ "aabbccdd11223344aabbccdd11223344",
        params,
    );
}

test "1-RT: a body without the id predicts what the handler's route reads: no text" {
    // create_product.ts reads `String(parsed.id || "")` (and refuses
    // anything but 32 hex digits).
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const text = @intFromEnum(protocol.TypeTag.text);
    var params_buf: [256]u8 = undefined;
    const params = try test_params_seen(&h, "/products", "{\"name\":\"Widget\"}", &params_buf);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 1, text, 0, 0 }, params);
}

test "1-RT: a parameter the handler's route takes from the path is predicted from the path" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const text = @intFromEnum(protocol.TypeTag.text);
    var params_buf: [256]u8 = undefined;
    const params = try test_params_seen(
        &h,
        "/products/aabbccdd11223344aabbccdd11223344/transfer-inventory/" ++
            "11112222333344445555666677778888",
        "{\"quantity\":1}",
        &params_buf,
    );
    // Two queries: the source by the request's id, the target by the
    // path's second parameter.
    try std.testing.expectEqualSlices(
        u8,
        [_]u8{ 2, 1, text, 0, 32 } ++ "aabbccdd11223344aabbccdd11223344" ++
            [_]u8{ 1, text, 0, 32 } ++ "11112222333344445555666677778888",
        params,
    );
}

test "1-RT: a predicted parameter too long to send falls back to two round trips" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // The path's second parameter is a query's parameter; the params
    // section holds `handle_render_params_max` bytes.
    const path = "/products/aabbccdd11223344aabbccdd11223344/transfer-inventory/" ++
        "a" ** (sidecar_dispatch.handle_render_params_max + 1);
    h.io.inject_post(TestHarness.http_slot, path, "{\"quantity\":1}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expect(h.sidecar.route_seen == null);
}

test "2-RT: the second CALL carries no route, it was already run" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"q\":\"anything\"}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();

    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expect(h.sidecar.route_seen == null);
}

test "1-RT: the named operation's route declines, another's accepts → rerouted" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // The server guesses update_product from PUT /products/:id, a
    // mutation, and prefetches for it. The sidecar answers that
    // list_products' route is the one that accepted: a read.
    assert(App.Operation.update_product.is_mutation());
    assert(!App.Operation.list_products.is_mutation());
    h.sidecar.route_decline = .reroute;
    // A write returned for the rerouted operation must be judged
    // against that operation, not the guess: list_products is a read.
    h.sidecar.write_sql = "DELETE FROM login_codes";

    const mark = marks.check("sidecar: rerouted from");
    const path = "/products/aabbccdd11223344aabbccdd11223344";
    h.io.inject_put(TestHarness.http_slot, path, "{\"name\":\"Widget\"}");
    // The second CALL going out proves the server took the reroute.
    try wait_until_calls(&h, 2);
    try mark.expect_hit();

    // The guess gave back its place in the mutation order, while the
    // request is still in flight as a read.
    try std.testing.expect(h.server.mutation_turn == null);

    const refused = marks.check("sidecar: read action");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try refused.expect_hit();
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") == null);

    // Two round trips: the rerouted CALL, then handle_render with no
    // route section, as after route_prefetch.
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expect(h.sidecar.route_seen == null);
    try std.testing.expect(h.server.mutation_turn == null);
    for (h.server.pipeline_slots) |*slot| {
        try std.testing.expect(slot.stage == .idle);
    }
}

test "1-RT: rerouted to an operation that renders → 200 in two round trips" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_decline = .reroute;

    // The server guesses list_collections from GET /collections (one
    // trip: it runs that query ahead); only the handlers' `route`
    // functions can tell, and the simulated sidecar's names
    // list_products, a read that renders.
    assert(App.prefetch_specs[@intFromEnum(App.Operation.list_collections)] != null);
    h.io.inject_get(TestHarness.http_slot, "/collections");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") != null);
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    // The second CALL carried no route: it was already run.
    try std.testing.expect(h.sidecar.route_seen == null);

    // Without a reroute the same request is one round trip.
    h.sidecar.route_decline = .never;
    h.prepare_next_request();
    h.io.inject_get(TestHarness.http_slot, "/collections");
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_next.expect_ok();
    try std.testing.expectEqual(@as(u32, 3), h.sidecar.calls_processed);
    try std.testing.expect(h.sidecar.route_seen != null);
}

test "sidecar: rerouting a CALL that carried no route is refused → failed" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_decline = .reroute_unrouted;

    const mark = marks.check("sidecar: rerouted from");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"q\":\"anything\"}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_not_hit();
    try resp.expect_failure(.failed);
    for (h.server.pipeline_slots) |*slot| {
        try std.testing.expect(slot.stage == .idle);
    }
}

// A sidecar's failure flag, at every CALL that can receive it: the
// sidecar ran the request and refused it, so the same request would
// fail again (`failed`), whichever trip it came on.

/// One request whose sidecar answers its `calls`-th CALL with the
/// failure flag; the request is answered `failed` and changes nothing.
fn expect_failure_flag_failed(h: *TestHarness, calls: u32, call: bool) !void {
    const mark = marks.check("sidecar failed: .");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    if (call) {
        try resp.expect_failure_notice(.failed);
    } else {
        try resp.expect_failure(.failed);
    }
    try std.testing.expectEqual(calls, h.sidecar.calls_processed);
    for (h.server.pipeline_slots) |*slot| try std.testing.expect(slot.stage == .idle);
    // Not a violation: the sidecar stays connected.
    try std.testing.expect(h.server.sidecar_any_ready());
}

test "sidecar: failure flag to a one-trip handle_render → failed" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.handle_fails = true;
    h.inject_post();
    try expect_failure_flag_failed(&h, 1, false);
}

test "sidecar: failure flag to a one-trip handle_render, the engine's call → failed, as a notice" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.handle_fails = true;
    h.inject_post_call();
    try expect_failure_flag_failed(&h, 1, true);
}

test "sidecar: failure flag to a route_prefetch → failed" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_prefetch_fails = true;
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"q\":\"anything\"}");
    try expect_failure_flag_failed(&h, 1, false);
}

test "sidecar: failure flag to a two-trip handle_render → failed" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.handle_fails = true;
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"q\":\"anything\"}");
    try expect_failure_flag_failed(&h, 2, false);
}

/// Tick until the sidecar has answered `count` CALLs.
fn wait_until_calls(h: *TestHarness, count: u32) !void {
    for (0..TestHarness.max_wait_ticks) |_| {
        if (h.sidecar.calls_processed >= count) return;
        h.tick_all();
    }
    return error.TestUnexpectedResult;
}

test "1-RT: a request the handler's route declines is answered as unmapped" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // A mutation, so the declined CALL also has to give back its place
    // in the mutation order.
    assert(App.Operation.update_product.is_mutation());
    h.sidecar.route_decline = .routed;

    const mark = marks.check("sidecar: route declined");
    const failures_before = sidecar_harness.failures_counted(&h);
    const path = "/products/aabbccdd11223344aabbccdd11223344";
    h.io.inject_put(TestHarness.http_slot, path, "{\"name\":\"Widget\"}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    // Not a failure: an unmapped answer is not counted, as a URL no
    // route matches is not (`trace_event.zig`).
    try sidecar_harness.expect_no_failures_counted(&h, failures_before);

    // The same answer a request with no matching pattern gets: the
    // sidecar is healthy, the request is not one the app accepts.
    try resp.expect_ok();
    try std.testing.expectEqualStrings("invalid request\n", resp.body);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);

    try std.testing.expect(h.server.mutation_turn == null);
    for (h.server.pipeline_slots) |*slot| {
        try std.testing.expect(slot.stage == .idle);
    }

    // The slot and channel are free again.
    h.sidecar.route_decline = .never;
    h.prepare_next_request();
    h.io.inject_put(TestHarness.http_slot, path, "{\"name\":\"Widget\"}");
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_next.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, resp_next.body, "<div>sim</div>") != null);
}

test "ids: a path whose :id is not an id is unmapped, and the sidecar is not asked" {
    // Never read as another id: not as zero, not padded, not cut. The
    // sidecar is not punished for it either: it is never called.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const paths = [_][]const u8{
        "/products/ff",
        "/products/" ++ "a" ** 31,
        "/products/" ++ "a" ** 33,
        "/products/AABBCCDD11223344AABBCCDD11223344",
        "/products/aabbccdd11223344aabbccdd1122334g",
        "/products/x')%3Balert(1)%3B('",
    };
    const failures_before = sidecar_harness.failures_counted(&h);
    for (paths, 0..) |path, index| {
        if (index > 0) h.prepare_next_request();
        const mark = marks.check("unmapped request");
        h.io.inject_get(TestHarness.http_slot, path);
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try mark.expect_hit();
        try resp.expect_ok();
        try std.testing.expectEqualStrings("invalid request\n", resp.body);
    }
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);
    try sidecar_harness.expect_no_failures_counted(&h, failures_before);
}

test "ids: an id with dashes names the id of its digits" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd-1122-3344-aabb-ccdd11223344");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    const seen = h.sidecar.route_seen orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u128, 0xaabbccdd11223344aabbccdd11223344), seen.id);
}

test "ids: a request with no id in its path carries the zero id" {
    // The present behaviour, which the owner decides on
    // (docs/plans/developer-primitives.md, "Strict ids"): an absent id
    // is the zero id, here as the CALL carries it to the sidecar, whose
    // `route` gives the handler its own id or none.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var params_buf: [256]u8 = undefined;
    _ = try test_params_seen(&h, "/products", "{\"name\":\"Widget\"}", &params_buf);
    const created = h.sidecar.route_seen orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u128, 0), created.id);

    // A read on one trip (list_collections), whose CALL carries its
    // route section.
    h.prepare_next_request();
    h.io.inject_get(TestHarness.http_slot, "/collections");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    const listed = h.sidecar.route_seen orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/collections", listed.path());
    try std.testing.expectEqual(@as(u128, 0), listed.id);
}

test "2-RT: a request no handler's route accepts is answered as unmapped" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_decline = .routed;

    const mark = marks.check("sidecar: route declined");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"q\":\"anything\"}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();

    try resp.expect_ok();
    try std.testing.expectEqualStrings("invalid request\n", resp.body);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    for (h.server.pipeline_slots) |*slot| {
        try std.testing.expect(slot.stage == .idle);
    }
}

test "sidecar: declining a route it was never given is refused → failed" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_decline = .unrouted_handle_render;

    // 2-RT: the route already ran and accepted. A second CALL answered
    // with `route_declined` is a sidecar defect, not a bad request.
    const mark = marks.check("sidecar: route declined");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"q\":\"anything\"}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_not_hit();
    try resp.expect_failure(.failed);
}

test "sidecar: response timeout → terminate → nothing applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.inject_post();

    // Tick server (not sidecar) until the pipeline is pending.
    h.run_server_until(TestHarness.handler_pending);

    // Tick past the 500-tick timeout WITHOUT ticking the sidecar.
    // The sidecar is "stuck" — never responds to the CALL.
    h.run_server_until(TestHarness.sidecar_disconnected);

    // The original request's connection was closed during timeout.
    // Reconnect and verify nothing applied (sidecar is disconnected).
    h.prepare_next_request();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.nothing_applied);
}

/// The sim sidecar answers the next route_prefetch CALL with
/// `declarations`, and they are run: the handle_render CALL carries
/// `row_sets` row sets, and the handler's page is served.
fn expect_declarations_run(h: *TestHarness, declarations: []const u8, row_sets: u8) !void {
    const calls_before = h.sidecar.calls_processed;
    h.sidecar.route_declarations = declarations;
    h.sidecar.row_sets_seen = null;
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") != null);
    try std.testing.expectEqual(calls_before + 2, h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, row_sets), h.sidecar.row_sets_seen);
    h.sidecar.route_declarations = null;
    h.prepare_next_request();
}

test "2-RT: declarations of declarations_max bytes are run, one byte more is refused" {
    // Two queries whose parameters fill the declarations to the byte.
    // Before the limit the buffer held 4,113 bytes, sized by accident
    // for a route result.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const fixed = 1 + 2 * Declarations.query_size + 1 + 2 * Declarations.key_size;
    const texts_size = protocol.declarations_max - fixed;
    const text = try std.testing.allocator.alloc(u8, texts_size + 1);
    defer std.testing.allocator.free(text);

    @memset(text, 'w');
    const first = texts_size / 2;
    for ([_]usize{ 0, 1 }) |over| {
        var declarations = try Declarations.init(2);
        defer declarations.deinit();

        declarations.query(Declarations.sql, text[0..first]);
        declarations.query(Declarations.sql, text[first .. texts_size + over]);
        declarations.keys(2);
        try std.testing.expectEqual(protocol.declarations_max + over, declarations.len);
        if (over == 0) try expect_declarations_run(&h, declarations.data(), 2);
        if (over == 1) try expect_declarations_refused(
            &h,
            declarations.data(),
            "route_prefetch: declarations of .{s} are {d} bytes, limit {d}",
        );
    }
}

test "2-RT: a prefetch of queries_max queries is run, one more is refused before any runs" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var at_limit = try Declarations.init(protocol.queries_max);
    defer at_limit.deinit();

    for (0..protocol.queries_max) |_| at_limit.query(Declarations.sql, "a@example.com");
    at_limit.keys(protocol.queries_max);
    try expect_declarations_run(&h, at_limit.data(), protocol.queries_max);

    // The first query cannot run: had any run, the request would have
    // failed as a failed query, not been refused before any ran: the
    // warning says which (both answer `.failed`).
    var over = try Declarations.init(protocol.queries_max + 1);
    defer over.deinit();

    over.query("SELECT email FROM no_such_table WHERE email = ?1", "a@example.com");
    for (0..protocol.queries_max) |_| over.query(Declarations.sql, "a@example.com");
    over.keys(protocol.queries_max + 1);
    try expect_declarations_refused(
        &h,
        over.data(),
        "route_prefetch: .{s} declares {d} queries, limit {d}",
    );
}

test "2-RT: declarations whose keys are not one whole key per query are refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // No key for the query.
    var no_key = try Declarations.init(1);
    defer no_key.deinit();

    no_key.query(Declarations.sql, "a@example.com");
    no_key.keys(0);
    try expect_declarations_refused(&h, no_key.data(), "names {d} keys for {d} queries");

    // A key whose name says five bytes and has two.
    var cut = try Declarations.init(1);
    defer cut.deinit();

    cut.query(Declarations.sql, "a@example.com");
    cut.int(u8, 1); // key_count
    cut.int(u8, 5); // key_len
    cut.bytes("ab");
    try expect_declarations_refused(&h, cut.data(), "keys cut short at byte");

    // No key count at all.
    var no_count = try Declarations.init(1);
    defer no_count.deinit();

    no_count.query(Declarations.sql, "a@example.com");
    try expect_declarations_refused(&h, no_count.data(), "names {d} keys for {d} queries");

    // A key whose mode is not its query's.
    var mode = try Declarations.init(1);
    defer mode.deinit();

    mode.query(Declarations.sql, "a@example.com");
    mode.int(u8, 1); // key_count
    mode.int(u8, 1); // key_len
    mode.bytes("k");
    mode.int(u8, @intFromEnum(protocol.QueryMode.query));
    try expect_declarations_refused(&h, mode.data(), "mode {d}, its query's {d}");

    // Bytes after the keys.
    var after = try Declarations.init(1);
    defer after.deinit();

    after.query(Declarations.sql, "a@example.com");
    after.keys(1);
    after.bytes("xyz");
    try expect_declarations_refused(&h, after.data(), "bytes after the keys");
}

test "2-RT: a search of 4,000 characters on the TypeScript example is served" {
    // `GET /products?q=` with 4,000 characters: list_products reads its
    // `// query` parameter on one trip, but a parameter of 4,000 bytes
    // is more than a CALL carries of the server's own
    // (`handle_render_params_max`), so the server sends a
    // route_prefetch CALL, answered with the search's body and
    // declarations. Its declarations are
    // 4,184 bytes (the query of 165 bytes, its parameter of 4,000, the
    // key "products"), under `protocol.declarations_max`. The body
    // {"query":q} is 4,012 bytes, under the default body limit (4,096),
    // and under this project's.
    comptime assert(4_184 <= protocol.declarations_max);
    comptime assert(4_012 <= http.body_max);
    comptime assert(4_012 <= App.route_body_max);
    comptime assert(4_000 > sidecar_dispatch.handle_render_params_max);
    assert(App.prefetch_specs[@intFromEnum(App.Operation.list_products)] != null);
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_search = true;

    const prefix = "/products?q=";
    var path: [prefix.len + 4_000]u8 = undefined;
    stdx.copy_disjoint(.exact, u8, path[0..prefix.len], prefix);
    @memset(path[prefix.len..], 'w');
    h.sidecar.row_sets_seen = null;
    h.io.inject_get(TestHarness.http_slot, &path);
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") != null);
    // The route_prefetch CALL, then handle_render with the search's
    // one row set and no route section.
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, 1), h.sidecar.row_sets_seen);
    try std.testing.expect(h.sidecar.route_seen == null);
}

/// A JSON object of `len` bytes: `{"id":"..."}` and spaces.
fn body_padded(buf: []u8, len: usize) []const u8 {
    const json = "{\"id\":\"" ++ ("ab" ** 16) ++ "\"}";
    assert(len >= json.len);
    assert(len <= buf.len);
    stdx.copy_disjoint(.exact, u8, buf[0..json.len], json);
    @memset(buf[json.len..len], ' ');
    return buf[0..len];
}

fn http_server_closed(h: *TestHarness) bool {
    return h.io.clients[TestHarness.http_slot].server_closed;
}

test "body limits: this project's are not the default, nor a multiple of 16" {
    // `sim_sidecar_project.zig` declares them, so every test here runs
    // with them; the two differ so that one taken for the other fails.
    comptime assert(App.request_body_max == 5_000);
    comptime assert(App.route_body_max == 5_003);
    comptime assert(App.request_body_max != http.body_max);
    comptime assert(App.route_body_max % 16 != 0);
    // The message holds a worker's failure body, larger than either:
    // the framework keeps its room, and the project sets nothing for it.
    comptime assert(App.body_max == protocol.worker_failure_body_max);
    comptime assert(App.request_body_max % 16 != 0);
}

test "body limits: an HTTP body of request_body_max reaches the CALL whole, one more closes" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var buf: [App.request_body_max + 1]u8 = undefined;
    const body = body_padded(&buf, App.request_body_max);

    // One trip: `POST /products` (the server runs its prefetch and
    // sends the request for `route` to run).
    h.sidecar.body_seen = null;
    h.io.inject_post(TestHarness.http_slot, "/products", body);
    const one = h.wait_response() orelse return error.TestUnexpectedResult;
    try one.expect_ok();
    try std.testing.expect(h.sidecar.route_seen != null);
    try std.testing.expectEqualSlices(u8, body, h.sidecar.body_seen.?);
    h.prepare_next_request();

    // Two trips: `POST /orders`; the sim's `route` returns the request's
    // body as its own.
    h.sidecar.body_seen = null;
    h.io.inject_post(TestHarness.http_slot, two_trips_path, body);
    const two = h.wait_response() orelse return error.TestUnexpectedResult;
    try two.expect_ok();
    try std.testing.expect(h.sidecar.route_seen == null);
    try std.testing.expectEqualSlices(u8, body, h.sidecar.body_seen.?);
    h.prepare_next_request();

    // One byte more: it is answered that it is too large, and the
    // sidecar is not asked.
    const calls_before = h.sidecar.calls_processed;
    const over = body_padded(&buf, App.request_body_max + 1);
    const mark = marks.check("request too large: a body");
    h.io.inject_post(TestHarness.http_slot, "/products", over);
    const refused = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expectEqual(.failed, refused.failure().?);
    try std.testing.expect(std.mem.indexOf(u8, refused.body, "At most 5,000 bytes") != null);
    try std.testing.expectEqual(calls_before, h.sidecar.calls_processed);
}

test "body limits: a two-trip route body of body_max is served, one more is refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var route_body: [App.route_body_max + 1]u8 = undefined;
    @memset(&route_body, 'r');

    h.sidecar.route_body = route_body[0..App.route_body_max];
    h.sidecar.body_seen = null;
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const served = h.wait_response() orelse return error.TestUnexpectedResult;
    try served.expect_ok();
    try std.testing.expectEqualSlices(
        u8,
        route_body[0..App.route_body_max],
        h.sidecar.body_seen.?,
    );
    h.prepare_next_request();

    // One byte more: refused whole, never cut, and the handler is not
    // called.
    h.sidecar.route_body = &route_body;
    const calls_before = h.sidecar.calls_processed;
    const mark = marks.check("route body is {d} bytes, the most is {d} (body_max)");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const refused = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try refused.expect_failure(.failed);
    try std.testing.expectEqual(calls_before + 1, h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    // The SDK's limit is its build's, which READY does not check is
    // this one: not a violation, and the sidecar stays connected.
    try std.testing.expect(h.server.sidecar_any_ready());
}

test "2-RT: a route result that names a worker's operation is a violation" {
    // A worker's operation names a run's function, not a handler a
    // request may take.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const worker_operation = sidecar_harness.worker_operation;
    comptime assert(worker_operation.is_worker());
    h.sidecar.route_operation = worker_operation;
    const mark = marks.check("route_prefetch: route result names .{s}, a worker's action");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    // The route_prefetch CALL only: no handle_render followed it.
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    try std.testing.expect(!h.server.sidecar_any_ready());

    h.sidecar.route_operation = null;
    h.sidecar_replace_closed();
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try next.expect_ok();
}

test "2-RT: a route result that names a cron's operation is a violation" {
    // Taken, it would run a cron's handle for a request: a cron has no
    // request, and no page.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const cron_operation = App.crons[0];
    comptime assert(App.is_cron(cron_operation));
    h.sidecar.route_operation = cron_operation;
    const calls_before = h.sidecar.calls_processed;
    const mark = marks.check("route_prefetch: route result names .{s}, a cron");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    // The route_prefetch CALL only: no handle_render followed it.
    try std.testing.expectEqual(calls_before + 1, h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    try std.testing.expect(!h.server.sidecar_any_ready());

    h.sidecar.route_operation = null;
    h.sidecar_replace_closed();
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try next.expect_ok();
}

test "2-RT: a declared parameter that runs past the RESULT is refused" {
    // Its length says more bytes than the RESULT holds. Read as given,
    // the parameters ran past the end of the declarations.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_query_sql = "SELECT email FROM login_codes WHERE email = ?1";
    h.sidecar.route_query_param = "a@example.com";
    h.sidecar.route_query_param_cut = true;
    const mark = marks.check("declaration malformed at byte");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    try std.testing.expect(!h.server.sidecar_any_ready());

    h.sidecar.route_query_param_cut = false;
    h.sidecar_replace_closed();
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try next.expect_ok();
}

test "2-RT: a prefetch query that fails fails the request" {
    // The handler's `prefetch` declared a query the database cannot
    // run. The handler must not be handed "no rows", which it cannot
    // tell from an empty table: it is never called, and the mutation's
    // turn is given back.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.sidecar.route_query_sql = "SELECT id FROM no_such_table";
    const mark = marks.check("prefetch query failed");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();

    try resp.expect_failure(.failed);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") == null);
    // The one CALL was route_prefetch; no handle_render followed.
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    // The database refused it, not the protocol: the sidecar stays.
    try std.testing.expect(h.server.sidecar_any_ready());

    // A query that runs is served, rows and all.
    h.sidecar.route_query_sql = "SELECT email FROM login_codes";
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_next.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, resp_next.body, "<div>sim</div>") != null);
}

test "1-RT: a prefetch query that fails is not sent as an empty table" {
    // The server runs the handler's queries itself before the one
    // CALL, with parameters it predicted. That run is a guess: the
    // handler's `route` has not run, and a query can fail on a wrong
    // guess (a parameter that is not the JSON the query parses) and
    // succeed on what `route` really gives. So a failure here decides
    // nothing. The CALL does not go out with rows the handler would
    // read as "nothing there"; the request takes two round trips,
    // where the handler's own declaration runs and a failure is final
    // (the test above).
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.storage.script_execute("DROP TABLE products;");
    const mark = marks.check("1-RT: prefetch query failed");
    h.io.inject_post(TestHarness.http_slot, "/products", "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();

    // route_prefetch, then handle_render with no route section. The
    // sim sidecar declares no queries of its own, so it is served.
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expect(h.sidecar.route_seen == null);
    try resp.expect_ok();
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
}

test "sidecar: a handle RESULT cut short is refused → failed" {
    // Too short to hold a status: nothing in it can be trusted, so no
    // page is made up for it.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.sidecar.handle_result_cut_short = true;
    const mark = marks.check("sidecar: handle RESULT refused");
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();

    try resp.expect_failure(.failed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    // No correct sidecar sends it: its connection is closed.
    try std.testing.expect(!h.server.sidecar_any_ready());

    h.sidecar.handle_result_cut_short = false;
    h.sidecar_replace_closed();
    h.prepare_next_request();
    h.inject_post();
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_next.expect_ok();
}

fn one_slot_route_prefetch_pending(h: *TestHarness) bool {
    return sidecar_harness.slots_in_stage(h, .route_prefetch_pending) == 1;
}

test "operation time: both round trips carry one time, and the log entry is stamped with it" {
    // An operation takes the server's clock when it starts and keeps
    // it: the sidecar answers the first CALL 1.5 s later, the clock
    // has moved on, and the second CALL and the log entry still carry
    // the time the operation started with.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // A write, so that the operation has a log entry.
    h.sidecar.write_sql = "DELETE FROM login_codes";
    const op_entry = h.wal.?.op;
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    h.run_server_until(one_slot_route_prefetch_pending);
    var now_ms: i64 = 0;
    for (h.server.pipeline_slots) |*slot| {
        if (slot.stage == .route_prefetch_pending) now_ms = slot.now_ms;
    }
    try std.testing.expect(now_ms > 0);

    sidecar_harness.run_server_ticks(&h, 150);
    try std.testing.expect(h.sm.now_ms >= now_ms + 1_500);

    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.call_times_count);
    const calls = h.sidecar.call_times[0..2];
    try std.testing.expectEqual(.route_prefetch, calls[0].function);
    try std.testing.expectEqual(.handle_render, calls[1].function);
    try std.testing.expectEqual(now_ms, calls[0].now_ms);
    try std.testing.expectEqual(now_ms, calls[1].now_ms);

    // The log's unit is the second: the operation's, not the clock's
    // when the entry was written.
    const entry = try h.wal_entry_last();
    try std.testing.expectEqual(op_entry, entry.op);
    try std.testing.expectEqual(@divFloor(now_ms, std.time.ms_per_s), entry.timestamp);
    try std.testing.expect(@divFloor(h.sm.now_ms, std.time.ms_per_s) > entry.timestamp);
}

test "order of dispatch: the Kissly-Request header reaches every CALL of its request" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // With the server's build: the engine's call, its answer the engine's.
    const header = "Kissly-Request: 00000000000000000000000000c0ffee 7\r\n" ++
        sidecar_harness.engine_build_header;
    const stated: http.Dispatch = .{ .page = 0xc0ffee, .order = 7 };

    // Two round trips: both CALLs carry it.
    const body = "{\"name\":\"A\"}";
    h.io.inject_post_with_headers(TestHarness.http_slot, two_trips_path, body, header);
    const two = h.wait_response() orelse return error.TestUnexpectedResult;
    try two.expect_ok();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.call_times_count);
    try std.testing.expect(h.sidecar.call_times[0].function == .route_prefetch);
    try std.testing.expectEqual(stated, h.sidecar.call_times[0].dispatch);
    try std.testing.expectEqual(stated, h.sidecar.call_times[1].dispatch);
    h.prepare_next_request();

    // Without the header (a navigation, a form): none.
    h.inject_post();
    const one = h.wait_response() orelse return error.TestUnexpectedResult;
    try one.expect_ok();
    try std.testing.expectEqual(@as(u32, 3), h.sidecar.call_times_count);
    try std.testing.expectEqual(http.Dispatch.none, h.sidecar.call_times[2].dispatch);
    h.prepare_next_request();

    // Malformed: invalid HTTP, the connection closed, the sidecar not asked.
    const calls_before = h.sidecar.calls_processed;
    const mark = marks.check("invalid HTTP");
    h.io.inject_post_with_headers(
        TestHarness.http_slot,
        "/products",
        "{}",
        "Kissly-Request: 00000000000000000000000000c0ffee 07\r\n",
    );
    h.run_until(http_server_closed);
    try mark.expect_hit();
    try std.testing.expectEqual(calls_before, h.sidecar.calls_processed);
}
