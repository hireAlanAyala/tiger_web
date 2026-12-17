//! The annotation scanner's tests (`annotation_scanner.zig`, and the
//! checks of a body it keeps in `annotation_body_checks.zig`), in a file
//! of their own as `state_machine_test.zig` and `wal_test.zig` are: the
//! scanner and its tests together passed the 256 KiB a file may have
//! (tidy, "tidy no large blobs"). What the tests name of the scanner is
//! named here once, through its imports.

const std = @import("std");
const scanner = @import("annotation_scanner.zig");
const body_checks = @import("annotation_body_checks.zig");
const assert = std.debug.assert;
const Phase = scanner.Phase;
const PrefetchQuery = scanner.PrefetchQuery;
const FileRecord = scanner.FileRecord;
const Annotation = scanner.Annotation;
const max_annotation_param_hints = scanner.max_annotation_param_hints;
const ParamHint = scanner.ParamHint;
const comment_prefix = scanner.comment_prefix;
const parse_annotation = scanner.parse_annotation;
const is_comment = scanner.is_comment;
const is_empty = scanner.is_empty;
const parse_match_directive = scanner.parse_match_directive;
const parse_query_directive = scanner.parse_query_directive;
const validate_route_pattern = scanner.validate_route_pattern;
const user_phase_name = scanner.user_phase_name;
const StatusSet = scanner.StatusSet;
const OperationStatuses = scanner.OperationStatuses;
const zig_adapter = scanner.zig_adapter;
const ts_adapter = scanner.ts_adapter;
const zig_status_patterns = scanner.zig_status_patterns;
const ts_status_patterns = scanner.ts_status_patterns;
const extract_statuses_from_body = scanner.extract_statuses_from_body;
const extract_statuses_from_handle = scanner.extract_statuses_from_handle;
const scan_file_content = scanner.scan_file_content;
const SqlStringIterator = scanner.SqlStringIterator;
const body_uses_identifier = body_checks.body_uses_identifier;
const body_names_string = body_checks.body_names_string;
const body_tests_string = body_checks.body_tests_string;
const worker_outcome_check = body_checks.worker_outcome_check;
const worker_declared = scanner.worker_declared;
const WorkerCallIterator = body_checks.WorkerCallIterator;
const worker_uses_check = body_checks.worker_uses_check;
const handle_may_write = body_checks.handle_may_write;
const sql_starts_with_select = scanner.sql_starts_with_select;
const sql_starts_with_write = scanner.sql_starts_with_write;
const body_references_sql = scanner.body_references_sql;
const RouteTrace = scanner.RouteTrace;
const server_queries = scanner.server_queries;
const route_trace_ts = scanner.route_trace_ts;
const route_request_name = scanner.route_request_name;
const pattern_path_params = scanner.pattern_path_params;
const prefetch_plan = scanner.prefetch_plan;
const declaration_async = body_checks.declaration_async;
const synchronous_message = body_checks.synchronous_message;
const NondeterminismIterator = body_checks.NondeterminismIterator;
const nondeterminism_check = body_checks.nondeterminism_check;
const prefetch_declared_max = body_checks.prefetch_declared_max;
const PrefetchMode = body_checks.PrefetchMode;
const PrefetchContractError = body_checks.PrefetchContractError;
const prefetch_declared = body_checks.prefetch_declared;
const function_header = body_checks.function_header;
const has_name = scanner.has_name;
const OperationEntry = scanner.OperationEntry;
const OperationValue = scanner.OperationValue;
const registry_value_max = scanner.registry_value_max;
const registry_parse = scanner.registry_parse;
const registry_assign = scanner.registry_assign;
const worker_check = scanner.worker_check;
const registry_derive_mutations = scanner.registry_derive_mutations;
const statuses_framework = scanner.statuses_framework;
const statuses_collect = scanner.statuses_collect;
const emit_is_worker = scanner.emit_is_worker;
const emit_manifest_queries = scanner.emit_manifest_queries;
const emit_routes_section = scanner.emit_routes_section;
const handler_imports_collect = scanner.handler_imports_collect;
const emit_handler_imports = scanner.emit_handler_imports;
const parse_timeout_directive = scanner.parse_timeout_directive;
const timeout_directive_take = scanner.timeout_directive_take;
const PendingTimeout = scanner.PendingTimeout;
const emit_worker_timeouts_section = scanner.emit_worker_timeouts_section;
const emit_manifest_worker = scanner.emit_manifest_worker;
const parse_every_directive = scanner.parse_every_directive;
const every_directive_take = scanner.every_directive_take;
const PendingEvery = scanner.PendingEvery;
const cron_check = scanner.cron_check;
const cron_prefetch_check = scanner.cron_prefetch_check;
const emit_cron_intervals_section = scanner.emit_cron_intervals_section;
const emit_manifest_cron = scanner.emit_manifest_cron;
const parse_live_directive = scanner.parse_live_directive;
const live_check = scanner.live_check;
const emit_live_section = scanner.emit_live_section;
const emit_prefetch_keys_section = scanner.emit_prefetch_keys_section;
const function_declared = scanner.function_declared;
const function_bind = scanner.function_bind;
const duplicate_check = scanner.duplicate_check;
const native_binding_check = scanner.native_binding_check;
const emit_manifest_function = scanner.emit_manifest_function;
const protocol = @import("framework/protocol.zig");

test "parse_annotation valid" {
    const result = parse_annotation("// [handle] .create_product", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.phase, .execute);
    try std.testing.expect(std.mem.eql(u8, result.?.operation, "create_product"));
}

test "parse_annotation with leading whitespace" {
    const result = parse_annotation("  // [render] .get_product", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.phase, .render);
}

test "parse_annotation python style" {
    const result = parse_annotation("# [route] .list_products", "#");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.phase, .translate);
    try std.testing.expect(std.mem.eql(u8, result.?.operation, "list_products"));
}

test "parse_annotation all user-facing phases" {
    const route = parse_annotation("// [route] .create_product", "//");
    try std.testing.expect(route != null);
    try std.testing.expectEqual(route.?.phase, .translate);

    const prefetch = parse_annotation("// [prefetch] .create_product", "//");
    try std.testing.expect(prefetch != null);
    try std.testing.expectEqual(prefetch.?.phase, .prefetch);

    const handle = parse_annotation("// [handle] .get_product", "//");
    try std.testing.expect(handle != null);
    try std.testing.expectEqual(handle.?.phase, .execute);

    const render = parse_annotation("// [render] .list_products", "//");
    try std.testing.expect(render != null);
    try std.testing.expectEqual(render.?.phase, .render);
}

test "parse_annotation rejects internal prefetch name" {
    // "prefetch" is a valid user-facing name (unlike translate/execute).
    const result = parse_annotation("// [prefetch] .get_product", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.phase, .prefetch);
}

test "user_phase_name round-trips" {
    try std.testing.expect(std.mem.eql(u8, user_phase_name(.translate), "route"));
    try std.testing.expect(std.mem.eql(u8, user_phase_name(.prefetch), "prefetch"));
    try std.testing.expect(std.mem.eql(u8, user_phase_name(.execute), "handle"));
    try std.testing.expect(std.mem.eql(u8, user_phase_name(.render), "render"));
}

test "parse_annotation rejects internal phase names" {
    // Internal names belong to Zig framework, not handler annotations.
    try std.testing.expect(parse_annotation("// [translate] .foo", "//") == null);
    try std.testing.expect(parse_annotation("// [execute] .foo", "//") == null);
}

test "parse_annotation invalid phase" {
    try std.testing.expect(parse_annotation("// [unknown] .foo", "//") == null);
}

test "parse_annotation no dot" {
    try std.testing.expect(parse_annotation("// [execute] create_product", "//") == null);
}

test "parse_annotation not a comment" {
    try std.testing.expect(parse_annotation("export function foo()", "//") == null);
}

test "is_comment" {
    try std.testing.expect(is_comment("// hello", "//"));
    try std.testing.expect(is_comment("  // hello", "//"));
    try std.testing.expect(!is_comment("export function", "//"));
    try std.testing.expect(is_comment("# hello", "#"));
}

test "is_empty" {
    try std.testing.expect(is_empty(""));
    try std.testing.expect(is_empty("  \t  "));
    try std.testing.expect(!is_empty("code"));
}

test "comment_prefix by extension" {
    // Adapter-known extensions return the appropriate comment marker.
    try std.testing.expect(std.mem.eql(u8, comment_prefix("foo.ts").?, "//"));
    try std.testing.expect(std.mem.eql(u8, comment_prefix("bar.js").?, "//"));
    try std.testing.expect(std.mem.eql(u8, comment_prefix("baz.zig").?, "//"));
    // Unknown extensions return null. comment_prefix is constrained to
    // adapter-known extensions (comptime check in the adapters block);
    // adding a polyglot language extends both comment_prefix and adapters
    // atomically.
    try std.testing.expect(comment_prefix("foo.py") == null);
    try std.testing.expect(comment_prefix("foo.go") == null);
    try std.testing.expect(comment_prefix("readme.md") == null);
}

// --- parse_match_directive tests ---

test "match: valid GET" {
    const result = parse_match_directive("// match GET /products/:id", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.method, .get);
    try std.testing.expect(std.mem.eql(u8, result.?.pattern, "/products/:id"));
}

test "match: valid POST with sub-resource" {
    const result = parse_match_directive("// match POST /orders/:id/complete", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.method, .post);
    try std.testing.expect(std.mem.eql(u8, result.?.pattern, "/orders/:id/complete"));
}

test "match: valid DELETE" {
    const result = parse_match_directive("// match DELETE /products/:id", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.method, .delete);
}

test "match: case insensitive method" {
    const result = parse_match_directive("// match get /products", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.method, .get);
}

test "match: root path" {
    const result = parse_match_directive("// match GET /", "//");
    try std.testing.expect(result != null);
    try std.testing.expect(std.mem.eql(u8, result.?.pattern, "/"));
}

test "match: python style" {
    const result = parse_match_directive("# match GET /products/:id", "#");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.method, .get);
}

test "match: rejects missing method" {
    try std.testing.expect(parse_match_directive("// match /products/:id", "//") == null);
}

test "match: rejects invalid method" {
    try std.testing.expect(parse_match_directive("// match TRACE /products", "//") == null);
}

test "match: rejects missing path" {
    try std.testing.expect(parse_match_directive("// match GET", "//") == null);
}

test "match: rejects path without leading slash" {
    try std.testing.expect(parse_match_directive("// match GET products/:id", "//") == null);
}

test "match: rejects non-match comment" {
    try std.testing.expect(parse_match_directive("// some comment", "//") == null);
}

test "match: rejects plain code" {
    try std.testing.expect(parse_match_directive("pub fn route() void {}", "//") == null);
}

test "match: leading whitespace" {
    const result = parse_match_directive("  // match GET /products", "//");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(result.?.method, .get);
}

// --- parse_query_directive tests ---

test "query: valid name" {
    const result = parse_query_directive("// query q", "//");
    try std.testing.expect(result != null);
    try std.testing.expect(std.mem.eql(u8, result.?, "q"));
}

test "query: underscore name" {
    const result = parse_query_directive("// query page_size", "//");
    try std.testing.expect(result != null);
    try std.testing.expect(std.mem.eql(u8, result.?, "page_size"));
}

test "query: leading whitespace" {
    const result = parse_query_directive("  // query q", "//");
    try std.testing.expect(result != null);
    try std.testing.expect(std.mem.eql(u8, result.?, "q"));
}

test "query: trailing whitespace" {
    const result = parse_query_directive("// query q  ", "//");
    try std.testing.expect(result != null);
    try std.testing.expect(std.mem.eql(u8, result.?, "q"));
}

test "query: python comment prefix" {
    const result = parse_query_directive("# query q", "#");
    try std.testing.expect(result != null);
    try std.testing.expect(std.mem.eql(u8, result.?, "q"));
}

test "query: rejects empty name" {
    try std.testing.expect(parse_query_directive("// query ", "//") == null);
}

test "query: rejects hyphenated name" {
    try std.testing.expect(parse_query_directive("// query q-name", "//") == null);
}

test "query: rejects dotted name" {
    try std.testing.expect(parse_query_directive("// query q.name", "//") == null);
}

test "query: rejects non-query comment" {
    try std.testing.expect(parse_query_directive("// some comment", "//") == null);
}

test "query: rejects match directive" {
    try std.testing.expect(parse_query_directive("// match GET /products", "//") == null);
}

test "query: rejects wrong prefix" {
    try std.testing.expect(parse_query_directive("# query q", "//") == null);
}

// --- validate_route_pattern tests ---

test "pattern: valid paths" {
    try std.testing.expect(validate_route_pattern("/") == null);
    try std.testing.expect(validate_route_pattern("/products") == null);
    try std.testing.expect(validate_route_pattern("/products/:id") == null);
    try std.testing.expect(validate_route_pattern("/orders/:id/complete") == null);
    try std.testing.expect(validate_route_pattern("/go/:slug") == null);
}

test "pattern: rejects empty" {
    try std.testing.expect(validate_route_pattern("") != null);
}

test "pattern: rejects no leading slash" {
    try std.testing.expect(validate_route_pattern("products") != null);
}

test "pattern: rejects trailing slash" {
    try std.testing.expect(validate_route_pattern("/products/") != null);
}

test "pattern: rejects double slash" {
    try std.testing.expect(validate_route_pattern("/products//list") != null);
}

test "pattern: rejects empty param name" {
    try std.testing.expect(validate_route_pattern("/products/:") != null);
}

test "pattern: rejects invalid param characters" {
    try std.testing.expect(validate_route_pattern("/products/:id-name") != null);
    try std.testing.expect(validate_route_pattern("/products/:id.format") != null);
}

test "pattern: accepts underscore in param" {
    try std.testing.expect(validate_route_pattern("/products/:product_id") == null);
}

test "match: PUT and PATCH" {
    const put = parse_match_directive("// match PUT /products/:id", "//");
    try std.testing.expect(put != null);
    try std.testing.expectEqual(put.?.method, .put);

    const patch = parse_match_directive("// match PATCH /products/:id", "//");
    try std.testing.expect(patch != null);
    try std.testing.expectEqual(patch.?.method, .patch);
}

// --- scan_file_content tests (match integration) ---

test "scan: route with match directive" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// match GET /products/:id
        \\pub fn route() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expectEqual(Phase.translate, result.annotations.items[0].phase);
    try std.testing.expect(result.annotations.items[0].has_body);
    try std.testing.expect(result.annotations.items[0].route_match != null);
    try std.testing.expectEqual(result.annotations.items[0].route_match.?.method, .get);
    const pat = result.annotations.items[0].route_match.?.pattern;
    try std.testing.expect(std.mem.eql(u8, pat, "/products/:id"));
}

test "scan: route without match directive" {
    var result = try test_scan(
        \\// [route] .get_product
        \\pub fn route() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expect(result.annotations.items[0].route_match == null);
}

test "scan: match directive on non-route phase is error" {
    var result = try test_scan(
        \\// [handle] .get_product
        \\// match GET /products/:id
        \\pub fn handle() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 1), result.errors);
}

test "scan: match directive without annotation is error" {
    var result = try test_scan(
        \\// match GET /products/:id
        \\pub fn route() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 1), result.errors);
}

test "scan: duplicate match directive is error" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// match GET /products/:id
        \\// match POST /products
        \\pub fn route() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 1), result.errors);
}

test "scan: invalid route pattern is error" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// match GET /products//list
        \\pub fn route() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 1), result.errors);
    // Invalid pattern — annotation registered without route_match.
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expect(result.annotations.items[0].route_match == null);
}

test "scan: route with match followed by another annotation does not leak" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// match GET /products/:id
        \\// [prefetch] .get_product
        \\pub fn prefetch() void {}
    );
    defer free_test_scan(&result.annotations);

    // Route had no body — error. Match pattern must be freed.
    try std.testing.expect(result.errors > 0);
}

test "scan: route with match at EOF does not leak" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// match GET /products/:id
    );
    defer free_test_scan(&result.annotations);

    // No function body follows — warning, no registration.
    // The duped pattern must be freed (std.testing.allocator catches leaks).
    try std.testing.expectEqual(@as(usize, 0), result.annotations.items.len);
}

// --- worker_failed: the old name, refused where it is code ---

/// The body of the first function at or after line 1, as the worker
/// validation extracts it.
fn test_handle_reads_worker_failed(content: []const u8) bool {
    const body = SqlStringIterator.init(content, 1, '`').body;
    assert(body.len > 0);
    return body_uses_identifier(body, "worker_failed", "//");
}

test "worker_failed: read as code is accepted" {
    try std.testing.expect(test_handle_reads_worker_failed(
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  if (ctx.worker_failed) {
        \\    db.execute("UPDATE orders SET payment_status = 'failed' WHERE id = ?", ctx.id);
        \\    return "failed";
        \\  }
        \\  return "ok";
        \\}
    ));
    // Negated, destructured, after a string and a comment on the same line.
    try std.testing.expect(test_handle_reads_worker_failed("function handle(ctx) {" ++
        " const s = \"it's fine\"; /* note */ if (!ctx.worker_failed) return \"ok\"; }"));
    try std.testing.expect(test_handle_reads_worker_failed(
        "function handle(ctx) { const { worker_failed } = ctx; return worker_failed ? 1 : 0; }",
    ));
    try std.testing.expect(test_handle_reads_worker_failed(
        "pub fn handle(ctx: Ctx) Status { return if (ctx.worker_failed) .failed else .ok; }",
    ));
}

test "worker_failed: mention in a comment is rejected" {
    try std.testing.expect(!test_handle_reads_worker_failed(
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  // TODO: check ctx.worker_failed
        \\  db.execute("UPDATE orders SET payment_status = 'paid' WHERE id = ?", ctx.id);
        \\  return "ok";
        \\}
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { /* ctx.worker_failed\n is handled elsewhere */ return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { return \"ok\"; // worker_failed\n}",
    ));
}

test "worker_failed: longer identifier is rejected" {
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { const worker_failed_count = 0; return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { if (ctx.is_worker_failed) return \"failed\"; return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { if (ctx.$worker_failed) return \"failed\"; return \"ok\"; }",
    ));
}

test "worker_failed: mention in a string literal is rejected" {
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { log(\"worker_failed\"); return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { log('ctx.worker_failed \\' still'); return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "function handle(ctx) { log(`worker_failed\nworker_failed`); return \"ok\"; }",
    ));
    // A Zig multiline string line.
    try std.testing.expect(!test_handle_reads_worker_failed(
        "pub fn handle(ctx: Ctx) Status {\n    const sql =\n" ++
            "        \\\\UPDATE t SET worker_failed = 1\n    ;\n    return .ok;\n}",
    ));
}

test "worker_failed: an unclosed quote does not hide the rest of the body" {
    try std.testing.expect(test_handle_reads_worker_failed(
        "function handle(ctx) {\n  const re = /\"/;\n" ++
            "  if (ctx.worker_failed) return \"failed\";\n}",
    ));
}

// --- worker outcomes: a worker's [handle] names each ---

/// What `worker_outcome_check` reports for the handle in `content` (the
/// body of its first function), into `buffer`.
fn test_worker_outcomes(content: []const u8, buffer: []u8) ![]const u8 {
    const body = SqlStringIterator.init(content, 1, '`').body;
    assert(body.len > 0);
    var stream = std.io.fixedBufferStream(buffer);
    var handle = test_annotation(.execute, "charge_payment");
    handle.line = 7;
    const errors = try worker_outcome_check(stream.writer(), handle, body, "//");
    const written = stream.getWritten();
    try std.testing.expectEqual(errors, @as(u32, @intCast(std.mem.count(u8, written, "\n"))));
    return written;
}

const outcomes_switch =
    \\export function handle(ctx: CompletionContext, db: WriteDb): string {
    \\  switch (ctx.outcome) {
    \\    case "returned":
    \\      db.execute("UPDATE orders SET charge_id = ?2 WHERE id = ?1", ctx.id, ctx.body.id);
    \\      return "ok";
    \\    case 'failed':
    \\    case "no_answer":
    \\      return "unknown";
    \\  }
    \\}
;

test "worker outcomes: a switch with a case for each is accepted" {
    var buffer: [1024]u8 = undefined;
    try std.testing.expectEqualStrings("", try test_worker_outcomes(outcomes_switch, &buffer));
    // Compared, not switched on, with the literal on either side.
    try std.testing.expectEqualStrings("", try test_worker_outcomes(
        "function handle(ctx) { if (ctx.outcome === \"returned\") return \"ok\";" ++
            " if ('failed' != ctx.outcome) return ctx.outcome == 'no_answer' ? \"a\" : \"b\";" ++
            " return \"c\"; }",
        &buffer,
    ));
    // The three are the protocol's names.
    try std.testing.expectEqual(@as(usize, 3), body_checks.worker_outcomes.len);
    try std.testing.expectEqualStrings("returned", body_checks.worker_outcomes[0]);
    try std.testing.expectEqualStrings("failed", body_checks.worker_outcomes[1]);
    try std.testing.expectEqualStrings("no_answer", body_checks.worker_outcomes[2]);
}

test "worker outcomes: each one missing is named, with the file and operation" {
    var buffer: [1024]u8 = undefined;
    for (body_checks.worker_outcomes) |outcome| {
        // The switch with this one's case taken out.
        var content_buffer: [outcomes_switch.len]u8 = undefined;
        var quoted_buffer: [16]u8 = undefined;
        const quote: u8 = if (std.mem.eql(u8, outcome, "failed")) '\'' else '"';
        const quoted =
            try std.fmt.bufPrint(&quoted_buffer, "{c}{s}{c}", .{ quote, outcome, quote });
        const replaced = std.mem.replace(u8, outcomes_switch, quoted, "\"other\"", &content_buffer);
        try std.testing.expectEqual(@as(usize, 1), replaced);
        const content = content_buffer[0 .. outcomes_switch.len - quoted.len + "\"other\"".len];

        const said = try test_worker_outcomes(content, &buffer);
        var expected_buffer: [256]u8 = undefined;
        const expected = try std.fmt.bufPrint(
            &expected_buffer,
            "error: t.ts:7: [handle] .charge_payment does not handle the outcome \"{s}\": " ++
                "a worker's [handle] tests each value of ctx.outcome " ++
                "(\"returned\", \"failed\", \"no_answer\"), with case \"x\": or a comparison\n",
            .{outcome},
        );
        try std.testing.expectEqualStrings(expected, said);
    }
    // None of them: three errors.
    const none = try test_worker_outcomes("function handle(ctx) { return \"ok\"; }", &buffer);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, none, "does not handle"));
}

test "worker outcomes: the old flag is refused, with what replaced it" {
    var buffer: [1024]u8 = undefined;
    // Even beside the three names: the flag is gone from the context.
    const said = try test_worker_outcomes(
        "function handle(ctx) { if (ctx.worker_failed) return \"failed\";" ++
            " switch (ctx.outcome) { case \"returned\": case \"failed\":" ++
            " case \"no_answer\": return \"ok\"; } }",
        &buffer,
    );
    try std.testing.expectEqualStrings("error: t.ts:7: [handle] .charge_payment reads " ++
        "ctx.worker_failed, which is gone: switch on ctx.outcome, with a case for " ++
        "\"returned\", \"failed\" and \"no_answer\"\n", said);
    // In a comment it is not read.
    try std.testing.expectEqualStrings("", try test_worker_outcomes(
        "function handle(ctx) {\n  // was: ctx.worker_failed\n" ++
            "  switch (ctx.outcome) { case \"returned\": case \"failed\": " ++
            "case \"no_answer\": return \"ok\"; }\n}",
        &buffer,
    ));
}

test "worker outcomes: a name only in a comment, a template or a longer string is not one" {
    try std.testing.expect(body_names_string("f() { x = \"no_answer\"; }", "no_answer", "//"));
    try std.testing.expect(body_names_string("f() { x = 'no_answer'; }", "no_answer", "//"));
    try std.testing.expect(!body_names_string("f() { // \"no_answer\"\n }", "no_answer", "//"));
    try std.testing.expect(!body_names_string("f() { /* 'no_answer' */ }", "no_answer", "//"));
    try std.testing.expect(!body_names_string("f() { x = `no_answer`; }", "no_answer", "//"));
    try std.testing.expect(!body_names_string("f() { x = \"no_answer \"; }", "no_answer", "//"));
    try std.testing.expect(!body_names_string("f() { x = \"is no_answer\"; }", "no_answer", "//"));
    try std.testing.expect(!body_names_string("f() { x = no_answer; }", "no_answer", "//"));
    // Quotes do not pair across kinds, and an unclosed one ends at its line.
    try std.testing.expect(!body_names_string("f() { x = \"no_answer'; }", "no_answer", "//"));
    try std.testing.expect(body_names_string(
        "f() {\n  const re = /\"/;\n  x = \"no_answer\";\n}",
        "no_answer",
        "//",
    ));
}

test "worker outcomes: a test is a case or a comparison, in either quote, with any spacing" {
    const accepted = [_][]const u8{
        "f() { switch (o) { case \"failed\": return 1; } }",
        "f() { switch (o) { case 'failed' : return 1; } }",
        "f() { switch (o) {\n  case\n    \"failed\"\n  :\n return 1; } }",
        "f() { if (ctx.outcome === \"failed\") return 1; }",
        "f() { if (ctx.outcome==='failed') return 1; }",
        "f() { if (ctx.outcome == \"failed\") return 1; }",
        "f() { if (ctx.outcome !== \"failed\") return 1; }",
        "f() { if (ctx.outcome != 'failed') return 1; }",
        "f() { if (\"failed\" === ctx.outcome) return 1; }",
        "f() { if ('failed'!==ctx.outcome) return 1; }",
        "f() { if (\"failed\"\n    == ctx.outcome) return 1; }",
        "f() { if (ctx.outcome ===\n    \"failed\") return 1; }",
    };
    for (accepted) |body| {
        try std.testing.expect(body_tests_string(body, "failed", "//"));
    }
}

test "worker outcomes: a literal that is not a test of the outcome does not count" {
    const refused = [_][]const u8{
        // A status the handle returns.
        "f() { return \"failed\"; }",
        "f() { return 'failed'; }",
        // In a comment, beside an operator or a case.
        "f() { // case \"failed\":\n }",
        "f() { /* ctx.outcome === \"failed\" */ }",
        "f() { // if (ctx.outcome ===\n  \"failed\"; }",
        "f() { // just in case\n  \"failed\": 1 }",
        // In SQL, or as an argument.
        "f() { db.execute(\"UPDATE t SET s = 'failed' WHERE s != 'failed'\", id); }",
        "f() { db.execute(\"UPDATE t SET s = ?1\", \"failed\"); }",
        // A value, an assignment, an ordering, a key, a longer word.
        "f() { const s = \"failed\"; }",
        "f() { s = \"failed\"; }",
        "f() { if (s >= \"failed\") return 1; }",
        "f() { return { \"failed\": 1 }; }",
        "f() { switch (o) { showcase \"failed\": 1 } }",
        "f() { x.case \"failed\": 1 }",
        "f() { case \"failed\"; }",
        "f() { if (ctx.outcome === `failed`) return 1; }",
        "f() { if (ctx.outcome === \"failed \") return 1; }",
    };
    for (refused) |body| {
        try std.testing.expect(!body_tests_string(body, "failed", "//"));
    }
}

test "worker outcomes: a returned status does not handle the outcome of its name" {
    var buffer: [1024]u8 = undefined;
    const said = try test_worker_outcomes(
        "function handle(ctx) {\n  switch (ctx.outcome) {\n" ++
            "    case \"returned\": return \"ok\";\n" ++
            "    case \"no_answer\": return \"failed\";\n  }\n" ++
            "  // \"failed\" falls through to here\n  return \"failed\";\n}",
        &buffer,
    );
    try std.testing.expectEqualStrings("error: t.ts:7: [handle] .charge_payment does not " ++
        "handle the outcome \"failed\" (\"failed\" appears, but not as a test of " ++
        "ctx.outcome: a returned status is not a test of the outcome): a worker's [handle] " ++
        "tests each value of ctx.outcome (\"returned\", \"failed\", \"no_answer\"), with " ++
        "case \"x\": or a comparison\n", said);
}

test "worker outcomes: the example's three workers test each outcome" {
    const workers = [_][]const u8{ "charge_payment", "process_image", "send_order_email" };
    var dir = try std.fs.cwd().openDir("examples/ecommerce-ts/handlers", .{});
    defer dir.close();

    for (workers) |worker| {
        var path_buffer: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}.ts", .{worker});
        const content = try dir.readFileAlloc(std.testing.allocator, path, 64 * 1024);
        defer std.testing.allocator.free(content);

        var annotation_buffer: [64]u8 = undefined;
        const annotation =
            try std.fmt.bufPrint(&annotation_buffer, "// [handle] .{s}\n", .{worker});
        const at = std.mem.indexOf(u8, content, annotation).?;
        const line: u32 = @intCast(std.mem.count(u8, content[0..at], "\n") + 1);
        const body = SqlStringIterator.init(content, line, '`').body;
        assert(body.len > 0);
        for (body_checks.worker_outcomes) |outcome| {
            try std.testing.expect(body_tests_string(body, outcome, "//"));
        }
    }
}

// --- function body ---

fn test_body(content: []const u8) []const u8 {
    return SqlStringIterator.init(content, 1, '`').body;
}

test "function body: braces in the signature are not the body" {
    // An object type among the parameters. The body was taken to be
    // the type, so every check of the code checked nothing.
    const parameter = test_body(
        \\// [handle] .charge_payment
        \\export function handle(ctx: Completion<{ charge_id: string }>, db: WriteDb): string {
        \\  if (ctx.outcome !== "returned") return "failed";
        \\  return "ok";
        \\}
    );
    try std.testing.expect(
        std.mem.startsWith(u8, parameter, "\n  if (ctx.outcome !== \"returned\")"),
    );
    try std.testing.expect(std.mem.indexOf(u8, parameter, "charge_id") == null);

    // A destructured parameter, and an object as the return type.
    const returned = test_body(
        \\// [handle] .a
        \\export function handle({ id, body }: HandleContext, db: WriteDb): { status: string } {
        \\  db.execute("UPDATE t SET a = 1 WHERE id = ?1", id);
        \\  return { status: "ok" };
        \\}
    );
    try std.testing.expect(std.mem.startsWith(u8, returned, "\n  db.execute("));

    // A promise of an object, and an arrow function.
    const promised = test_body(
        \\// [prefetch] .a
        \\export const prefetch = async (msg: Message, db: Db): Promise<{ a: number }> => {
        \\  return { a: 1 };
        \\};
    );
    try std.testing.expect(std.mem.startsWith(u8, promised, "\n  return { a: 1 };"));

    // An arrow whose body is the object it returns: the body is the
    // literal. It was read as a type, and the body search ran on into
    // the next function.
    const expression = test_body(
        \\// [prefetch] .a
        \\export const prefetch = (msg: Message, db: Db) => ({ a: db.query("SELECT 1") });
        \\
        \\// [handle] .a
        \\export function handle(ctx, db) { return "ok"; }
    );
    try std.testing.expectEqualStrings(" a: db.query(\"SELECT 1\") }", expression);

    // Zig: nothing to skip.
    const zig = test_body(
        \\// [handle] .a
        \\pub fn handle(ctx: Context, db: anytype) t.ExecuteResult {
        \\    _ = db;
        \\}
    );
    try std.testing.expect(std.mem.startsWith(u8, zig, "\n    _ = db;"));
}

test "function body: comments around and inside it do not move its ends" {
    // Between the annotation and the function.
    const before = test_body(
        \\// [handle] .a
        \\// Runs (later) when { the worker } has ended.
        \\export function handle(ctx) {
        \\  return "ok";
        \\}
    );
    try std.testing.expect(std.mem.startsWith(u8, before, "\n  return \"ok\";"));

    // An apostrophe or a brace in a comment inside the body: the body
    // ran on to the end of the file, into the next function.
    const inside = test_body(
        \\// [handle] .a
        \\export function handle(ctx) {
        \\  // don't count this { brace
        \\  /* nor this one: { */
        \\  return "ok";
        \\}
        \\
        \\// [render] .a
        \\export function render(ctx) { return "SELECT 1"; }
    );
    try std.testing.expect(std.mem.indexOf(u8, inside, "return \"ok\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, inside, "render") == null);

    // A brace in a string.
    const string = test_body(
        \\// [handle] .a
        \\export function handle(ctx, db) {
        \\  db.execute("UPDATE t SET doc = '{' WHERE id = ?1", ctx.id);
        \\  return "ok";
        \\}
        \\function after() {}
    );
    try std.testing.expect(std.mem.indexOf(u8, string, "return \"ok\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, string, "after") == null);
}

// --- worker call check ---

/// The workers the first function of `content` dispatches, joined by
/// commas.
fn test_worker_calls(content: []const u8, buffer: []u8) []const u8 {
    const body = SqlStringIterator.init(content, 1, '`').body;
    assert(body.len > 0);
    var calls = WorkerCallIterator{ .tokens = .{ .body = body, .line_comment = "//" } };
    var stream = std.io.fixedBufferStream(buffer);
    while (calls.next()) |name| {
        if (stream.pos > 0) stream.writer().writeByte(',') catch unreachable;
        stream.writer().writeAll(name) catch unreachable;
    }
    return stream.getWritten();
}

test "worker calls: each call in a handle body is found, in order" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("charge_payment,send_order_email", test_worker_calls(
        \\export function handle(ctx: HandleContext, db: WriteDb, worker: Workers): string {
        \\  db.execute("INSERT INTO orders (id) VALUES (?1)", ctx.id);
        \\  worker.charge_payment(ctx.id, { amount: 5 });
        \\  if (ctx.body.email) worker.send_order_email (ctx.id, { email: ctx.body.email });
        \\  return "ok";
        \\}
    , &buffer));
    // The same worker twice is two dispatches.
    try std.testing.expectEqualStrings("a,a", test_worker_calls(
        "function handle(ctx, db, worker) { worker.a(ctx.id); worker.a(ctx.id); return \"ok\"; }",
        &buffer,
    ));
}

test "worker calls: what is not a call of the worker argument is not one" {
    var buffer: [256]u8 = undefined;
    // A comment, a string, a template literal.
    try std.testing.expectEqualStrings("", test_worker_calls(
        \\export function handle(ctx: HandleContext, db: WriteDb, worker: Workers): string {
        \\  // worker.charge_payment(ctx.id) once payments exist
        \\  const note = "worker.send_order_email(id)";
        \\  /* worker.process_image(ctx.id) */
        \\  return "ok";
        \\}
    , &buffer));
    // A field of something else, a longer name, a property that is not
    // called, the argument on its own.
    try std.testing.expectEqualStrings("", test_worker_calls(
        "function handle(ctx, db, worker) { ctx.worker.a(1); my_worker.b(1); workers.c(1);" ++
            " const f = worker.d; helper(worker); return \"ok\"; }",
        &buffer,
    ));
}

test "worker calls: a call names a declared worker or it does not" {
    const annotations = [_]Annotation{
        .{
            .phase = .worker,
            .operation = "charge_payment",
            .file = "a.ts",
            .line = 1,
            .has_body = true,
        },
        .{
            .phase = .execute,
            .operation = "create_order",
            .file = "b.ts",
            .line = 1,
            .has_body = true,
        },
    };
    try std.testing.expect(worker_declared(&annotations, "charge_payment"));
    // An operation that is not a worker.
    try std.testing.expect(!worker_declared(&annotations, "create_order"));
    try std.testing.expect(!worker_declared(&annotations, "charge"));
}

/// The lines `worker_uses_check` reports for one TypeScript file, each
/// as `<line>:<first word of the reason>`, joined by commas.
fn test_worker_uses(content: []const u8, buffer: []u8) ![]const u8 {
    var annotations = std.ArrayList(Annotation).init(std.testing.allocator);
    defer free_test_scan(&annotations);

    const scan_errors = try scan_file_content(
        std.testing.allocator,
        content,
        "//",
        "file.ts",
        &annotations,
    );
    try std.testing.expectEqual(@as(u32, 0), scan_errors);

    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    const file: FileRecord = .{ .path = "file.ts", .content = content };
    const errors = try worker_uses_check(file, annotations.items, report.writer());

    var stream = std.io.fixedBufferStream(buffer);
    var lines = std.mem.splitScalar(u8, report.items, '\n');
    var count: u32 = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parts = std.mem.splitScalar(u8, line, ':');
        try std.testing.expectEqualStrings("error", parts.next().?);
        try std.testing.expectEqualStrings(" file.ts", parts.next().?);
        const number = parts.next().?;
        var words = std.mem.tokenizeScalar(u8, parts.next().?, ' ');
        try std.testing.expectEqualStrings("`worker`", words.next().?);
        _ = words.next().?;
        if (stream.pos > 0) try stream.writer().writeByte(',');
        try stream.writer().print("{s}:{s}", .{ number, words.next().? });
        count += 1;
    }
    try std.testing.expectEqual(errors, count);
    return stream.getWritten();
}

test "worker uses: the import and a call in a handle are what is allowed" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("", try test_worker_uses(
        \\import type { HandleContext, WriteDb } from "tigerweb-node";
        \\import {
        \\  worker,
        \\} from "tigerweb-node";
        \\
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  // worker is not code here, and "worker" is not either.
        \\  if (ctx.outcome !== "returned") return "failed";
        \\  worker.charge_payment(ctx.id, { amount: 5 });
        \\  worker.send_order_email (ctx.id);
        \\  return `<p>the worker.charge_payment is on its way</p>`;
        \\}
    , &buffer));
}

test "worker uses: a helper cannot dispatch, in any of the ways it could be written" {
    var buffer: [256]u8 = undefined;
    // A helper that dispatches, called from the handle: the indirect
    // call. Refused where the helper names `worker`.
    try std.testing.expectEqualStrings("4:used", try test_worker_uses(
        \\import { worker } from "tigerweb-node";
        \\
        \\function charge(id: string) {
        \\  worker.charge_payment(id);
        \\}
        \\
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext): string {
        \\  charge(ctx.id);
        \\  return "ok";
        \\}
    , &buffer));
    // The handle hands `worker` to a helper, stores it, picks the name
    // at run time, or reaches it through something else.
    try std.testing.expectEqualStrings("5:only,6:only,7:only,8:only", try test_worker_uses(
        \\import { worker } from "tigerweb-node";
        \\
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext): string {
        \\  helper(worker, ctx.id);
        \\  const dispatch = worker;
        \\  worker[ctx.body.name](ctx.id);
        \\  sdk.worker.charge_payment(ctx.id);
        \\  return "ok";
        \\}
    , &buffer));
    // Another phase, and a file with no handler in it at all.
    try std.testing.expectEqualStrings("5:used", try test_worker_uses(
        \\import { worker } from "tigerweb-node";
        \\
        \\// [render] .create_order
        \\export function render(ctx: RenderContext): string {
        \\  worker.charge_payment(ctx.id);
        \\  return "";
        \\}
    , &buffer));
    try std.testing.expectEqualStrings("2:used", try test_worker_uses(
        \\import { worker } from "tigerweb-node";
        \\export const charge = (id: string) => worker.charge_payment(id);
    , &buffer));
}

test "worker uses: the name cannot be given to anything else" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("1:only", try test_worker_uses(
        \\import { worker as jobs } from "tigerweb-node";
    , &buffer));
    try std.testing.expectEqualStrings("1:only", try test_worker_uses(
        \\import { jobs as worker } from "./jobs.ts";
    , &buffer));
    // The old form: `worker` as a parameter of handle.
    try std.testing.expectEqualStrings("2:used", try test_worker_uses(
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext, db: WriteDb, worker: Workers): string {
        \\  return "ok";
        \\}
    , &buffer));
}

test "worker uses: a call inside a template literal is refused, not missed" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("5:called", try test_worker_uses(
        \\import { worker } from "tigerweb-node";
        \\
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext): string {
        \\  const note = `it's ${worker.charge_payment(ctx.id)}`;
        \\  return "ok";
        \\}
    , &buffer));
}

/// What `worker_uses_check` reports for one Zig file: the number of
/// errors and the report.
fn test_worker_uses_zig(content: []const u8, report: *std.ArrayList(u8)) !u32 {
    var annotations = std.ArrayList(Annotation).init(std.testing.allocator);
    defer free_test_scan(&annotations);

    const scan_errors = try scan_file_content(
        std.testing.allocator,
        content,
        "//",
        "file.zig",
        &annotations,
    );
    try std.testing.expectEqual(@as(u32, 0), scan_errors);
    const file: FileRecord = .{ .path = "file.zig", .content = content };
    return worker_uses_check(file, annotations.items, report.writer());
}

test "worker uses: a Zig handler binds the name and calls it in its handle" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    try std.testing.expectEqual(@as(u32, 0), try test_worker_uses_zig(
        \\const t = @import("../prelude.zig");
        \\const worker = t.worker;
        \\
        \\// [handle] .create_order
        \\pub fn handle(ctx: Context, db: anytype) t.ExecuteResult {
        \\    // worker is not code here, and "worker" is not either.
        \\    _ = db;
        \\    worker.charge_payment(ctx.prefetched.order.id, .{ .amount = 5 });
        \\    return .{ .status = .ok };
        \\}
    , &report));
    try std.testing.expectEqualStrings("", report.items);
}

test "worker uses: in a Zig file too, only a handle dispatches, and only by that name" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    try std.testing.expectEqual(@as(u32, 4), try test_worker_uses_zig(
        \\const t = @import("../prelude.zig");
        \\const worker = t.worker;
        \\const other = t.worker;
        \\
        \\fn charge(id: u128) void {
        \\    worker.charge_payment(id, .{});
        \\}
        \\
        \\// [handle] .create_order
        \\pub fn handle(ctx: Context, db: anytype) t.ExecuteResult {
        \\    _ = db;
        \\    charge(ctx.prefetched.order.id);
        \\    const w = worker;
        \\    t.worker.charge_payment(1, .{});
        \\    return .{ .status = .ok };
        \\}
    , &report));
    try std.testing.expect(std.mem.indexOf(u8, report.items, "file.zig:3:") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.items, "file.zig:6:") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.items, "file.zig:13:") != null);
    try std.testing.expect(std.mem.indexOf(u8, report.items, "file.zig:14:") != null);
}

// --- scan_file_content tests ---

fn test_scan(content: []const u8) !struct { annotations: std.ArrayList(Annotation), errors: u32 } {
    var annotations = std.ArrayList(Annotation).init(std.testing.allocator);
    const errors = try scan_file_content(
        std.testing.allocator,
        content,
        "//",
        "test.zig",
        &annotations,
    );
    return .{ .annotations = annotations, .errors = errors };
}

fn free_test_scan(result: *std.ArrayList(Annotation)) void {
    for (result.items) |ann| {
        std.testing.allocator.free(ann.operation);
        std.testing.allocator.free(ann.file);
        if (ann.route_match) |rm| rm.deinit(std.testing.allocator);
    }
    result.deinit();
}

test "scan: annotation followed by code" {
    var result = try test_scan("// [route] .create_product\npub fn route() void {}\n");
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expectEqual(Phase.translate, result.annotations.items[0].phase);
    try std.testing.expect(result.annotations.items[0].has_body);
}

test "scan: bodyless handle followed by next annotation" {
    var result = try test_scan(
        \\// [handle] .get_product
        \\// [render] .get_product
        \\pub fn render() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 2), result.annotations.items.len);
    // First: handle, bodyless.
    try std.testing.expectEqual(Phase.execute, result.annotations.items[0].phase);
    try std.testing.expect(!result.annotations.items[0].has_body);
    // Second: render, with body.
    try std.testing.expectEqual(Phase.render, result.annotations.items[1].phase);
    try std.testing.expect(result.annotations.items[1].has_body);
}

test "scan: bodyless handle at EOF" {
    var result = try test_scan("// [handle] .get_product\n");
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expectEqual(Phase.execute, result.annotations.items[0].phase);
    try std.testing.expect(!result.annotations.items[0].has_body);
}

test "scan: non-handle without body followed by annotation is error" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// [prefetch] .get_product
        \\pub fn prefetch() void {}
    );
    defer free_test_scan(&result.annotations);

    // Route without body is an error, prefetch with body succeeds.
    try std.testing.expectEqual(@as(u32, 1), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expectEqual(Phase.prefetch, result.annotations.items[0].phase);
}

test "scan: all 4 phases with bodyless handle" {
    var result = try test_scan(
        \\// [route] .get_product
        \\pub fn route() void {}
        \\
        \\// [prefetch] .get_product
        \\pub fn prefetch() void {}
        \\
        \\// [handle] .get_product
        \\
        \\// [render] .get_product
        \\pub fn render() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 4), result.annotations.items.len);
    try std.testing.expectEqual(Phase.translate, result.annotations.items[0].phase);
    try std.testing.expect(result.annotations.items[0].has_body);
    try std.testing.expectEqual(Phase.prefetch, result.annotations.items[1].phase);
    try std.testing.expect(result.annotations.items[1].has_body);
    try std.testing.expectEqual(Phase.execute, result.annotations.items[2].phase);
    try std.testing.expect(!result.annotations.items[2].has_body);
    try std.testing.expectEqual(Phase.render, result.annotations.items[3].phase);
    try std.testing.expect(result.annotations.items[3].has_body);
}

test "scan: handle with body is mutation" {
    var result = try test_scan(
        \\// [handle] .create_product
        \\pub fn handle() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expect(result.annotations.items[0].has_body);
}

// --- Status extraction tests ---

test "status: extracts HandleResult literal patterns" {
    const content =
        \\// [handle] .get_product
        \\pub fn handle(ctx: Context, db: anytype) HandleResult {
        \\    _ = db;
        \\    if (ctx.prefetched.product == null)
        \\        return .{ .status = .not_found };
        \\    return .{};
        \\}
    ;
    const ss = extract_statuses_from_handle(content, 1, zig_status_patterns);
    try std.testing.expectEqual(@as(u8, 2), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "not_found"));
}

test "status: deduplicates same status" {
    const content =
        \\// [handle] .get_product
        \\pub fn handle(ctx: Context, db: anytype) HandleResult {
        \\    _ = db;
        \\    if (ctx.prefetched.product == null)
        \\        return .{ .status = .not_found };
        \\    if (!ctx.prefetched.product.?.active)
        \\        return .{ .status = .not_found };
        \\    return .{};
        \\}
    ;
    const ss = extract_statuses_from_handle(content, 1, zig_status_patterns);
    try std.testing.expectEqual(@as(u8, 2), ss.len);
}

test "status: always includes ok" {
    const content =
        \\// [handle] .cancel_order
        \\pub fn handle(ctx: Context, db: anytype) HandleResult {
        \\    _ = ctx; _ = db;
        \\    return .{ .status = .not_found };
        \\}
    ;
    const ss = extract_statuses_from_handle(content, 1, zig_status_patterns);
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "not_found"));
}

test "status: multiple distinct statuses" {
    const content =
        \\// [handle] .create_order
        \\pub fn handle(ctx: Context, db: anytype) HandleResult {
        \\    if (missing) return .{ .status = .not_found };
        \\    if (low) return .{ .status = .insufficient_inventory };
        \\    db.execute(sql.products.update, .{ params });
        \\    return .{};
        \\}
    ;
    const ss = extract_statuses_from_handle(content, 1, zig_status_patterns);
    try std.testing.expectEqual(@as(u8, 3), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "not_found"));
    try std.testing.expect(has_name(&ss, "insufficient_inventory"));
}

test "status: a session change still extracts ok" {
    const content =
        \\// [handle] .logout
        \\pub fn handle(ctx: Context, db: anytype) HandleResult {
        \\    _ = ctx; _ = db;
        \\    return .{ .session = .sign_out };
        \\}
    ;
    // .session = .sign_out does not match status patterns, but ok is always added.
    const ss = extract_statuses_from_handle(content, 1, zig_status_patterns);
    try std.testing.expectEqual(@as(u8, 1), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
}

test "status: TypeScript pattern" {
    const content =
        \\// [handle] .get_product
        \\export function handle(ctx) {
        \\    if (!ctx.prefetched.product)
        \\        return { status: "not_found", writes: [] };
        \\    return { status: "ok", writes: [] };
        \\}
    ;
    const ss = extract_statuses_from_handle(content, 1, ts_status_patterns);
    try std.testing.expectEqual(@as(u8, 2), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "not_found"));
}

test "status: a brace in the signature is not the body" {
    // A worker's completion handler names the result it reads as an
    // object type. Its body, not that type, holds the statuses.
    const content =
        \\// [handle] .charge_payment
        \\export function handle(ctx: CompletionContext<{ charge: string }>, db: WriteDb): string {
        \\  if (ctx.outcome !== "returned") {
        \\    return "failed";
        \\  }
        \\  return "ok";
        \\}
    ;
    const ss = extract_statuses_from_handle(content, 1, ts_status_patterns);
    try std.testing.expectEqual(@as(u8, 2), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "failed"));

    // The same, the parameters over lines of their own.
    const content_lines =
        \\// [handle] .process_image
        \\export function handle(
        \\  ctx: CompletionContext<{ thumbnail_url: string; full_url: string }>, db: WriteDb,
        \\): string {
        \\  if (ctx.outcome !== "returned") return "failed";
        \\  return "ok";
        \\}
    ;
    const ss_lines = extract_statuses_from_handle(content_lines, 1, ts_status_patterns);
    try std.testing.expectEqual(@as(u8, 2), ss_lines.len);
    try std.testing.expect(has_name(&ss_lines, "failed"));

    // A render: its statuses are read from its body the same way.
    const render =
        \\// [render] .charge_payment
        \\export function render(ctx: RenderContext & { extra: { a: 1 } }): string {
        \\  switch (ctx.status) {
        \\    case "failed": return "";
        \\    case "ok": return "";
        \\  }
        \\}
    ;
    const rs = extract_statuses_from_body(render, 1, ts_adapter.render_patterns);
    try std.testing.expectEqual(@as(u8, 2), rs.len);
    try std.testing.expect(has_name(&rs, "failed"));
    try std.testing.expect(has_name(&rs, "ok"));
}

test "status: no body (no brace) still returns ok" {
    const content = "// [handle] .get_product\n";
    const ss = extract_statuses_from_handle(content, 1, zig_status_patterns);
    try std.testing.expectEqual(@as(u8, 1), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
}

test "status: StatusSet deduplication" {
    var ss = StatusSet{};
    ss.add("ok");
    ss.add("not_found");
    ss.add("ok"); // duplicate
    ss.add("not_found"); // duplicate
    try std.testing.expectEqual(@as(u8, 2), ss.len);
}

// --- Render extraction tests ---

test "render: extracts Zig switch arms" {
    const content =
        \\// [render] .get_product
        \\pub fn render(ctx: Context) []const u8 {
        \\    return switch (ctx.status) {
        \\        .ok => render_product(ctx),
        \\        .not_found => "<div>Not found</div>",
        \\    };
        \\}
    ;
    const ss = extract_statuses_from_body(content, 1, zig_adapter.render_patterns);
    try std.testing.expectEqual(@as(u8, 2), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "not_found"));
}

test "render: extracts TS case statements" {
    const content =
        \\// [render] .get_product
        \\export function render(ctx) {
        \\    switch (ctx.status) {
        \\        case "ok": return renderProduct(ctx);
        \\        case "not_found": return "<div>Not found</div>";
        \\    }
        \\}
    ;
    const ss = extract_statuses_from_body(content, 1, ts_adapter.render_patterns);
    try std.testing.expectEqual(@as(u8, 2), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "not_found"));
}

test "render: suffix rejects non-switch-arm dots" {
    const content =
        \\// [render] .get_product
        \\pub fn render(ctx: Context) []const u8 {
        \\    const product = ctx.prefetched.product;
        \\    return switch (ctx.status) {
        \\        .ok => render_product(ctx),
        \\    };
        \\}
    ;
    const ss = extract_statuses_from_body(content, 1, zig_adapter.render_patterns);
    // .product and .prefetched should NOT be extracted — no "=>" suffix.
    // Only .ok should match.
    try std.testing.expectEqual(@as(u8, 1), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
}

// --- Integration test: scanner vs real handlers ---
//
// Reads every handler file from disk, extracts handle statuses using the
// scanner's patterns, and verifies they match the declared Status enum.
// Catches pattern regressions that unit tests with synthetic content miss.

test "integration: extracted handle statuses match declared Status enum" {
    const allocator = std.testing.allocator;

    // Read handler directory.
    var dir = try std.fs.cwd().openDir("examples/ecommerce-zig/handlers", .{ .iterate = true });
    defer dir.close();

    var walker = try dir.walk(allocator);
    defer walker.deinit();

    var checked: u32 = 0;

    while (try walker.next()) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;

        const content = try dir.readFileAlloc(allocator, entry.path, 1024 * 1024);
        defer allocator.free(content);

        // Find the [handle] annotation line.
        var handle_line: ?u32 = null;
        var line_num: u32 = 0;
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            line_num += 1;
            if (parse_annotation(line, "//")) |ann| {
                if (ann.phase == .execute) handle_line = line_num;
            }
        }
        const start_line = handle_line orelse continue;

        // Extract statuses from handle body.
        const extracted = extract_statuses_from_handle(
            content,
            start_line,
            zig_adapter.handle_patterns,
        );

        // Parse declared Status enum from "pub const Status = enum { ... };".
        var declared = StatusSet{};
        var decl_lines = std.mem.splitScalar(u8, content, '\n');
        while (decl_lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (std.mem.startsWith(u8, trimmed, "pub const Status = enum {")) {
                // Extract variants from "pub const Status = enum { ok, not_found };"
                const start = std.mem.indexOf(u8, trimmed, "{").? + 1;
                const end = std.mem.indexOf(u8, trimmed, "}").?;
                var variants = std.mem.splitScalar(u8, trimmed[start..end], ',');
                while (variants.next()) |v| {
                    const name = std.mem.trim(u8, v, " \t");
                    if (name.len > 0) declared.add(name);
                }
                break;
            }
        }

        // declared must have at least ok.
        assert(declared.len >= 1);
        assert(has_name(&declared, "ok"));

        // Every declared status must be in the extracted set.
        for (declared.slice()) |status| {
            if (!has_name(&extracted, status)) {
                std.debug.panic(
                    "handler {s}: declared status '{s}' not found by scanner extraction",
                    .{ entry.basename, status },
                );
            }
        }

        // Every extracted status must be in the declared set.
        for (extracted.slice()) |status| {
            if (!has_name(&declared, status)) {
                std.debug.panic(
                    "handler {s}: scanner extracted '{s}' but it's not in declared Status enum",
                    .{ entry.basename, status },
                );
            }
        }

        // route_method/route_pattern constants removed — annotations are the
        // single source of truth. Cross-validation no longer needed.

        checked += 1;
    }

    // Must have checked all 24 handlers.
    try std.testing.expectEqual(@as(u32, 24), checked);
}

test "render: Zig multi-status with other switches" {
    const content =
        \\// [render] .complete_order
        \\pub fn render(ctx: Context, db: anytype) []const u8 {
        \\    switch (ctx.status) {
        \\        .not_found => return "<div>Not found</div>",
        \\        .ok => {},
        \\    }
        \\    pos += h.raw(buf[pos..], switch (order.status) {
        \\        .pending => "Pending",
        \\        .confirmed => "Confirmed",
        \\        .failed => "Failed",
        \\        .cancelled => "Cancelled",
        \\    });
        \\    return buf[0..pos];
        \\}
    ;
    const ss = extract_statuses_from_body(content, 1, zig_adapter.render_patterns);
    // Picks up all switch arms: ok, not_found, pending, confirmed, failed, cancelled.
    // The exhaustiveness check only looks for handle statuses in this set,
    // so extra statuses from other switches are harmless.
    try std.testing.expect(has_name(&ss, "ok"));
    try std.testing.expect(has_name(&ss, "not_found"));
    try std.testing.expect(has_name(&ss, "pending"));
}

// =====================================================================
// SQL validation tests
// =====================================================================

test "sql: SqlStringIterator extracts SQL from TS prefetch" {
    const content =
        \\export function prefetch(msg) {
        \\  return {
        \\    product: { sql: "SELECT id, name FROM products WHERE id = ?1", params: [msg.id], mode: "one" },
        \\  };
        \\}
    ;
    var iter = SqlStringIterator.init(content, 1, '"');
    const sql1 = iter.next();
    try std.testing.expect(sql1 != null);
    try std.testing.expect(sql_starts_with_select(sql1.?));
    try std.testing.expect(iter.next() == null); // "one" is not SQL
}

test "sql: SqlStringIterator extracts SQL from TS handle" {
    const content =
        \\export function handle(ctx, db) {
        \\  db.execute("INSERT INTO products VALUES (?1, ?2)", [ctx.id, ctx.name]);
        \\  return "ok";
        \\}
    ;
    var iter = SqlStringIterator.init(content, 1, '"');
    const sql1 = iter.next();
    try std.testing.expect(sql1 != null);
    try std.testing.expect(sql_starts_with_write(sql1.?));
    try std.testing.expect(iter.next() == null); // "ok" is not SQL
}

test "sql: SqlStringIterator skips non-SQL strings" {
    const content =
        \\export function render(ctx) {
        \\  if (ctx.status === "ok") return "<div>Done</div>";
        \\  return "<div>Error</div>";
        \\}
    ;
    var iter = SqlStringIterator.init(content, 1, '"');
    // "ok", "<div>Done</div>", "<div>Error</div>" — none are SQL.
    try std.testing.expect(iter.next() == null);
}

test "sql: SqlStringIterator scoped to function body" {
    // Two functions — SQL in the second must not be found when scanning the first.
    const content =
        \\export function prefetch(msg) {
        \\  return { x: { sql: "SELECT 1", params: [], mode: "one" } };
        \\}
        \\export function handle(ctx, db) {
        \\  db.execute("INSERT INTO t VALUES (?1)", [1]);
        \\  return "ok";
        \\}
    ;
    // Scan from line 1 (prefetch) — should only find SELECT.
    var iter1 = SqlStringIterator.init(content, 1, '"');
    const sql1 = iter1.next();
    try std.testing.expect(sql1 != null);
    try std.testing.expect(sql_starts_with_select(sql1.?));
    try std.testing.expect(iter1.next() == null); // INSERT is in the next function

    // Scan from line 4 (handle) — should only find INSERT.
    var iter2 = SqlStringIterator.init(content, 4, '"');
    const sql2 = iter2.next();
    try std.testing.expect(sql2 != null);
    try std.testing.expect(sql_starts_with_write(sql2.?));
    try std.testing.expect(iter2.next() == null);
}

test "sql: sql_starts_with_select case insensitive" {
    try std.testing.expect(sql_starts_with_select("SELECT id FROM t"));
    try std.testing.expect(sql_starts_with_select("select id FROM t"));
    try std.testing.expect(sql_starts_with_select("  SELECT id FROM t"));
    try std.testing.expect(!sql_starts_with_select("INSERT INTO t VALUES (1)"));
    try std.testing.expect(!sql_starts_with_select("DELETE FROM t"));
    try std.testing.expect(!sql_starts_with_select(""));
}

test "sql: sql_starts_with_write" {
    try std.testing.expect(sql_starts_with_write("INSERT INTO t VALUES (1)"));
    try std.testing.expect(sql_starts_with_write("UPDATE t SET x = 1"));
    try std.testing.expect(sql_starts_with_write("DELETE FROM t WHERE id = 1"));
    try std.testing.expect(sql_starts_with_write("  insert into t values (1)"));
    try std.testing.expect(!sql_starts_with_write("SELECT id FROM t"));
    try std.testing.expect(!sql_starts_with_write(""));
}

test "sql: body_references_sql detects execute calls" {
    try std.testing.expect(body_references_sql("db.execute(sql, params)", .execute));
    // not db.execute
    try std.testing.expect(!body_references_sql("self.execute(callback)", .execute));
    try std.testing.expect(!body_references_sql("return \"ok\"", .execute));
    try std.testing.expect(body_references_sql("{ sql: variable }", .prefetch));
    try std.testing.expect(!body_references_sql("return {}", .prefetch));
}

test "sql: braces inside strings don't break body scoping" {
    const content =
        \\export function prefetch(msg) {
        \\  return { x: { sql: "SELECT json_col FROM t WHERE data = '{}'", params: [], mode: "one" } };
        \\}
        \\export function handle(ctx, db) {
        \\  db.execute("INSERT INTO t VALUES (?1)", [1]);
        \\  return "ok";
        \\}
    ;
    // Prefetch body should contain the SELECT but not the INSERT.
    var iter = SqlStringIterator.init(content, 1, '"');
    const sql1 = iter.next();
    try std.testing.expect(sql1 != null);
    try std.testing.expect(sql_starts_with_select(sql1.?));
    try std.testing.expect(iter.next() == null); // INSERT is in handle, not prefetch
}

test "sql: Zig handle with comptime SQL constant" {
    // Zig handlers use db.execute(t.sql.products.insert, ...) — no string literal.
    const content =
        \\pub fn handle(ctx: Context, db: anytype) t.HandleResult {
        \\    db.execute(t.sql.products.insert, .{ entity.id, entity.name });
        \\    return .{};
        \\}
    ;
    var iter = SqlStringIterator.init(content, 1, '"');
    // No SQL string literals found.
    try std.testing.expect(iter.next() == null);
    // But body references execute.
    const body = SqlStringIterator.init(content, 1, '"').body;
    try std.testing.expect(body_references_sql(body, .execute));
}

// --- Operation registry ---

fn test_registry_parse(content: []const u8) !std.ArrayList(OperationEntry) {
    var registry = std.ArrayList(OperationEntry).init(std.testing.allocator);
    errdefer registry.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try registry_parse(
        arena.allocator(),
        "operations.json",
        content,
        &registry,
        std.io.null_writer,
    );
    // Names live in the arena: keep only what the callers compare.
    for (registry.items) |*entry| entry.name = "";
    return registry;
}

test "registry: a valid file is read, sorted by value" {
    var registry = try test_registry_parse(
        \\{ "list_items": 2, "root": 0, "create_item": 7 }
    );
    defer registry.deinit();

    try std.testing.expectEqual(@as(usize, 3), registry.items.len);
    try std.testing.expectEqual(@as(OperationValue, 0), registry.items[0].value);
    try std.testing.expectEqual(@as(OperationValue, 2), registry.items[1].value);
    try std.testing.expectEqual(@as(OperationValue, 7), registry.items[2].value);
}

test "registry: a file that cannot be trusted is an error, never an empty registry" {
    const invalid = [_][]const u8{
        "", // empty file
        "{ \"root\": 0, ", // truncated
        "[0, 1]", // not an object
        "{ \"root\": 0, \"a\": \"1\" }", // value not an integer
        "{ \"root\": 0, \"a\": 65536 }", // value does not fit
        "{ \"root\": 0, \"a\": -1 }",
        "{ \"root\": 0, \"a\": 1, \"b\": 1 }", // one value, two names
        "{ \"root\": 0, \"a\": 1, \"a\": 2 }", // one name, two values
        "{ \"a\": 1 }", // no root
        "{ \"root\": 1 }", // root is not 0
        "{ \"a\": 0, \"root\": 1 }", // 0 is not root
        "{ \"root\": 0, \"Create-Item\": 1 }", // not an operation name
        "{ \"root\": 0, \"\": 1 }",
    };
    for (invalid) |content| {
        try std.testing.expectError(error.RegistryInvalid, test_registry_parse(content));
    }
}

fn test_annotation(phase: Phase, operation: []const u8) Annotation {
    return .{ .phase = phase, .operation = operation, .file = "t.ts", .line = 1, .has_body = true };
}

fn test_registry_assign(
    registry: *std.ArrayList(OperationEntry),
    annotations: []const Annotation,
) !u32 {
    return registry_assign(
        registry.allocator,
        registry,
        annotations,
        std.io.null_writer,
        std.io.null_writer,
    );
}

test "registry: new operations are numbered by name, not by scan order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const forward = [_]Annotation{
        test_annotation(.translate, "list_items"),
        test_annotation(.execute, "list_items"),
        test_annotation(.execute, "create_item"),
        test_annotation(.execute, "archive_item"),
    };
    const backward = [_]Annotation{
        test_annotation(.execute, "archive_item"),
        test_annotation(.execute, "create_item"),
        test_annotation(.execute, "list_items"),
    };
    for ([_][]const Annotation{ &forward, &backward }) |annotations| {
        var registry = std.ArrayList(OperationEntry).init(arena.allocator());
        try std.testing.expectEqual(@as(u32, 4), try test_registry_assign(&registry, annotations));
        try std.testing.expectEqualStrings("root", registry.items[0].name);
        try std.testing.expectEqualStrings("archive_item", registry.items[1].name);
        try std.testing.expectEqualStrings("create_item", registry.items[2].name);
        try std.testing.expectEqualStrings("list_items", registry.items[3].name);
        for (registry.items, 0..) |entry, index| {
            try std.testing.expectEqual(@as(OperationValue, @intCast(index)), entry.value);
        }
    }
}

test "registry: existing numbers are kept and a freed number is never reused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Value 1 was given out once and its operation is gone from the
    // file's point of view: there is a gap. `gone` has no handler.
    var registry = std.ArrayList(OperationEntry).init(arena.allocator());
    try registry.appendSlice(&.{
        .{ .name = "root", .value = 0 },
        .{ .name = "list_items", .value = 2 },
        .{ .name = "gone", .value = 5 },
    });
    const annotations = [_]Annotation{
        test_annotation(.execute, "list_items"),
        test_annotation(.execute, "create_item"),
    };
    try std.testing.expectEqual(@as(u32, 1), try test_registry_assign(&registry, &annotations));
    try std.testing.expectEqual(@as(usize, 4), registry.items.len);
    try std.testing.expectEqualStrings("list_items", registry.items[1].name);
    try std.testing.expectEqual(@as(OperationValue, 2), registry.items[1].value);
    try std.testing.expectEqualStrings("gone", registry.items[2].name);
    try std.testing.expectEqualStrings("create_item", registry.items[3].name);
    try std.testing.expectEqual(@as(OperationValue, 6), registry.items[3].value);

    // A second scan of the same handlers changes nothing.
    try std.testing.expectEqual(@as(u32, 0), try test_registry_assign(&registry, &annotations));
    try std.testing.expectEqual(@as(usize, 4), registry.items.len);
}

test "registry: an operation past the last number is an error, not a wrapped number" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var registry = std.ArrayList(OperationEntry).init(arena.allocator());
    try registry.appendSlice(&.{
        .{ .name = "root", .value = 0 },
        .{ .name = "last", .value = registry_value_max },
    });
    const annotations = [_]Annotation{test_annotation(.execute, "one_more")};
    try std.testing.expectError(
        error.RegistryFull,
        test_registry_assign(&registry, &annotations),
    );
    try std.testing.expectEqual(@as(usize, 2), registry.items.len);

    const bad_name = [_]Annotation{test_annotation(.execute, "Bad-Name")};
    registry.items[1].value = 1;
    try std.testing.expectError(
        error.RegistryInvalid,
        test_registry_assign(&registry, &bad_name),
    );
}

// --- Which operations write ---

fn test_handle_may_write(content: []const u8, line_comment: []const u8) bool {
    const body = SqlStringIterator.init(content, 1, '`').body;
    assert(body.len > 0);
    return handle_may_write(body, line_comment);
}

test "handle_may_write: a body that names neither db nor worker is a read" {
    try std.testing.expect(!test_handle_may_write(
        \\export function handle(_ctx: HandleContext): string {
        \\  return "ok";
        \\}
    , "//"));
    // Zig handlers take db and discard it.
    try std.testing.expect(!test_handle_may_write(
        \\pub fn handle(ctx: Context, db: anytype) t.HandleResult {
        \\    _ = db;
        \\    if (ctx.prefetched.product == null) return .{ .status = .not_found };
        \\    return .{};
        \\}
    , "//"));
    // Only in a comment, only in a string, only as part of a longer name.
    try std.testing.expect(!test_handle_may_write(
        \\function handle(ctx) {
        \\  // db.execute("DELETE FROM items") was here; worker too; revoke
        \\  const dbname = "db"; const coworker = `worker`; const revoked = "revoke";
        \\  return dbname + coworker + revoked;
        \\}
    , "//"));
}

test "handle_may_write: naming db or worker is a write" {
    try std.testing.expect(test_handle_may_write(
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  db.execute("INSERT INTO items (id) VALUES (?1)", ctx.id);
        \\  return "ok";
        \\}
    , "//"));
    // Passed to a helper: the scanner cannot see what the helper does.
    try std.testing.expect(test_handle_may_write(
        "function handle(ctx, db) { save(db, ctx); return \"ok\"; }",
        "//",
    ));
    // Dispatch only, no SQL.
    try std.testing.expect(test_handle_may_write(
        "function handle(ctx, db, worker) { worker.send_email(ctx.id, {}); return \"ok\"; }",
        "//",
    ));
    // A revoke, and no SQL: it writes the framework's table.
    try std.testing.expect(test_handle_may_write(
        "function handle(ctx) { return { status: \"ok\", session: { revoke: ctx.user } }; }",
        "//",
    ));
    try std.testing.expect(test_handle_may_write(
        "function handle(ctx) { return { session: { signIn: ctx.user, revoke: true } }; }",
        "//",
    ));
    try std.testing.expect(test_handle_may_write(
        "pub fn handle(ctx: Context, db: anytype) R { _ = db; " ++
            "return .{ .session = .{ .revoke_sign_in = ctx.user } }; }",
        "//",
    ));
    // An assignment that is not a discard.
    try std.testing.expect(test_handle_may_write(
        "pub fn handle(ctx: Context, db: anytype) R { const w = db; return run(w, ctx); }",
        "//",
    ));
    try std.testing.expect(test_handle_may_write(
        "pub fn handle(ctx: Context, db: anytype) R { value_ = db; return .{}; }",
        "//",
    ));
}

test "registry_derive_mutations: root, body-less, worker and unscanned operations" {
    var registry = [_]OperationEntry{
        .{ .name = "root", .value = 0 },
        .{ .name = "list_items", .value = 1 },
        .{ .name = "create_item", .value = 2 },
        .{ .name = "page", .value = 3 },
        .{ .name = "send_email", .value = 4 },
        .{ .name = "gone", .value = 5 },
    };
    const files = [_]FileRecord{
        .{ .path = "list.ts", .content = "function handle(_ctx) { return \"ok\"; }" },
        .{ .path = "create.ts", .content = "function handle(ctx, db) { db.execute(\"X\"); }" },
        // A worker completion that happens not to write.
        .{ .path = "email.ts", .content = "function handle(ctx) { return ctx.outcome; }" },
    };
    var annotations = [_]Annotation{
        test_annotation(.execute, "list_items"),
        test_annotation(.execute, "create_item"),
        test_annotation(.execute, "page"),
        test_annotation(.worker, "send_email"),
        test_annotation(.execute, "send_email"),
    };
    annotations[0].file = "list.ts";
    annotations[1].file = "create.ts";
    annotations[2].has_body = false;
    annotations[3].file = "email.ts";
    annotations[4].file = "email.ts";

    registry_derive_mutations(&registry, &annotations, &files);
    try std.testing.expect(!registry[0].mutation); // root
    try std.testing.expect(!registry[1].mutation); // cannot write
    try std.testing.expect(registry[2].mutation); // writes
    try std.testing.expect(!registry[3].mutation); // [handle] with no body
    try std.testing.expect(registry[4].mutation); // worker completion
    try std.testing.expect(registry[5].mutation); // no handler scanned

    // A worker is an operation with a [worker] phase in this scan. One
    // with no handler scanned is not known to be one.
    for (registry, 0..) |entry, index| {
        try std.testing.expectEqual(index == 4, entry.worker);
    }
}

test "handler imports: native handlers only, in registry order, paths from the output" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const registry = [_]OperationEntry{
        .{ .name = "root", .value = 0, .mutation = false },
        .{ .name = "get_item", .value = 1 },
        .{ .name = "send_email", .value = 2, .worker = true },
        .{ .name = "create_item", .value = 3 },
        .{ .name = "gone", .value = 4 },
    };
    var annotations = [_]Annotation{
        // Scan order is not registry order.
        test_annotation(.execute, "create_item"),
        test_annotation(.translate, "get_item"),
        test_annotation(.execute, "get_item"),
        test_annotation(.execute, "send_email"),
    };
    // A doubled separator, as a directory argument with a trailing
    // slash gives.
    annotations[0].file = "src/handlers//create_item.zig";
    annotations[1].file = "src/handlers/get_item.zig";
    annotations[2].file = "src/handlers/get_item.zig";
    annotations[3].file = "src/handlers/send_email.ts";

    const imports = try handler_imports_collect(arena, &annotations, &registry, "src/generated");
    try std.testing.expectEqual(@as(usize, 2), imports.len);
    try std.testing.expectEqualStrings("get_item", imports[0].operation);
    try std.testing.expectEqualStrings("../handlers/get_item.zig", imports[0].import_path);
    try std.testing.expectEqualStrings("create_item", imports[1].operation);
    try std.testing.expectEqualStrings("../handlers/create_item.zig", imports[1].import_path);

    var buf: [1024]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    try emit_handler_imports(stream.writer(), imports);
    // (Spelled in pieces: tidy reads an import written out in full,
    // even in a string, as a file this one depends on.)
    const import = "@" ++ "import";
    try std.testing.expect(std.mem.endsWith(
        u8,
        stream.getWritten(),
        "pub const handler_imports = struct {\n" ++
            "    pub const get_item = " ++ import ++ "(\"../handlers/get_item.zig\");\n" ++
            "    pub const create_item = " ++ import ++ "(\"../handlers/create_item.zig\");\n" ++
            "};\n",
    ));

    // A project with no native handlers: an empty table, which
    // compiles, and every operation runs in the sidecar.
    stream.reset();
    try emit_handler_imports(stream.writer(), &.{});
    try std.testing.expect(std.mem.endsWith(
        u8,
        stream.getWritten(),
        "pub const handler_imports = struct {};\n",
    ));
}

test "emit_is_worker: one arm per answer, and no empty arm" {
    var buf: [1024]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    try emit_is_worker(stream.writer(), &.{
        .{ .name = "root", .value = 0, .mutation = false },
        .{ .name = "create_item", .value = 1 },
        .{ .name = "send_email", .value = 2, .worker = true },
    });
    try std.testing.expectEqualStrings(
        \\    /// The operation completes a worker dispatch: it has a [worker]
        \\    /// phase, and no route. A request never runs it. An operation
        \\    /// with no handler in the scan is not known to be one.
        \\    pub fn is_worker(op: Operation) bool {
        \\        return switch (op) {
        \\            .send_email,
        \\            => true,
        \\            .root,
        \\            .create_item,
        \\            => false,
        \\        };
        \\    }
        \\
    , stream.getWritten());

    // A project with no workers: a `=> true` arm with nothing before it
    // would not compile.
    stream.reset();
    try emit_is_worker(stream.writer(), &.{.{ .name = "root", .value = 0, .mutation = false }});
    try std.testing.expect(std.mem.indexOf(u8, stream.getWritten(), "=> true") == null);
    try std.testing.expect(std.mem.indexOf(u8, stream.getWritten(), "=> false") != null);
}

// --- Status list ---

test "ts handle: a status returned as a bare string is extracted" {
    const content =
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  if (ctx.outcome !== "returned") return "failed";
        \\  if (!ctx.prefetched.item) return { status: "not_found" };
        \\  db.execute("DELETE FROM items WHERE id = ?1", ctx.id);
        \\  return "archived";
        \\}
    ;
    const statuses = extract_statuses_from_handle(content, 1, ts_adapter.handle_patterns);
    // `ok` is always present: every handler can return it.
    try std.testing.expectEqual(@as(u8, 4), statuses.len);
    try std.testing.expect(has_name(&statuses, "ok"));
    try std.testing.expect(has_name(&statuses, "failed"));
    try std.testing.expect(has_name(&statuses, "not_found"));
    try std.testing.expect(has_name(&statuses, "archived"));
}

test "statuses_collect: framework statuses first, the rest by name, each once" {
    var a = StatusSet{};
    a.add("ok");
    a.add("not_found");
    var b = StatusSet{};
    b.add("archived");
    b.add("not_found");
    b.add("storage_error");
    const op_statuses = [_]OperationStatuses{
        .{ .operation = "get_item", .statuses = a },
        .{ .operation = "archive_item", .statuses = b },
    };
    var statuses = try statuses_collect(std.testing.allocator, &op_statuses, std.io.null_writer);
    defer statuses.deinit();

    const expected = [_][]const u8{ "ok", "storage_error", "archived", "not_found" };
    try std.testing.expectEqual(expected.len, statuses.items.len);
    for (expected, statuses.items) |name_expected, name| {
        try std.testing.expectEqualStrings(name_expected, name);
    }

    // No handlers at all: the framework's statuses still exist.
    var none = try statuses_collect(std.testing.allocator, &.{}, std.io.null_writer);
    defer none.deinit();

    try std.testing.expectEqual(statuses_framework.len, none.items.len);
}

test "statuses_collect: a status that cannot be an enum field is an error" {
    var a = StatusSet{};
    a.add("Not Found");
    const op_statuses = [_]OperationStatuses{.{ .operation = "get_item", .statuses = a }};
    try std.testing.expectError(
        error.StatusInvalid,
        statuses_collect(std.testing.allocator, &op_statuses, std.io.null_writer),
    );
}

// --- Route table ---

test "routes: a TypeScript handler's route is in the table, with no handler module" {
    var list_items = test_annotation(.translate, "list_items");
    list_items.file = "src/list_items.ts";
    list_items.route_match = .{
        .method = .get,
        .pattern = "/items",
        .query_params = .{},
        .line = 1,
    };
    var get_item = test_annotation(.translate, "get_item");
    get_item.file = "src/handlers/get_item.zig";
    get_item.route_match = .{
        .method = .get,
        .pattern = "/items/:id",
        .query_params = .{},
        .line = 1,
    };

    var text = std.ArrayList(u8).init(std.testing.allocator);
    defer text.deinit();

    try emit_routes_section(std.testing.allocator, text.writer(), &.{ list_items, get_item });

    const expect = std.testing.expect;
    // Both languages, most specific pattern first.
    const zig_route = std.mem.indexOf(u8, text.items, ".operation = .get_item, .method = .get, " ++
        ".pattern = \"/items/:id\", .query_params = &.{} },") orelse return error.RouteMissing;
    const ts_route = std.mem.indexOf(u8, text.items, ".operation = .list_items, .method = .get, " ++
        ".pattern = \"/items\", .query_params = &.{} },") orelse return error.RouteMissing;
    try expect(zig_route < ts_route);
    // A route names no source file: the table is the same shape for
    // every language.
    try expect(std.mem.indexOf(u8, text.items, "@import(\"../handlers") == null);
    try expect(std.mem.indexOf(u8, text.items, ".handler =") == null);
    try expect(std.mem.indexOf(u8, text.items, "handler: type") == null);
    // And no framework type by name: the framework hands `Route` in.
    try expect(std.mem.indexOf(u8, text.items, "http") == null);

    // A project with no routes still compiles.
    text.clearRetainingCapacity();
    try emit_routes_section(std.testing.allocator, text.writer(), &.{});
    try expect(std.mem.endsWith(u8, text.items, "    return &.{};\n}\n"));
}

test "manifest: a sidecar operation's queries list each parameter's source" {
    // The sidecar reads this list to work out the parameters `route`'s
    // result calls for, and compares them with what the server used.
    const queries = [_]PrefetchQuery{
        .{
            .sql = "SELECT 1",
            .mode = .query,
            .params = &.{
                .{ .source = .id, .field = "", .int_val = 0 },
                .{ .source = .literal_int, .field = "", .int_val = 50 },
            },
            .key = "a",
        },
        .{
            .sql = "SELECT 2",
            .mode = .query_all,
            .params = &.{
                .{ .source = .body_field, .field = "target_id", .int_val = 0 },
                .{
                    .source = .body_json_array,
                    .field = "items",
                    .subfield = "product_id",
                    .int_val = 0,
                },
            },
            .key = "b",
        },
    };
    var buf = std.ArrayList(u8).init(std.testing.allocator);
    defer buf.deinit();

    try emit_manifest_queries(buf.writer(), &queries);
    try std.testing.expectEqualStrings(
        ", \"queries\": [" ++
            "{ \"params\": [{ \"source\": \"id\" }, " ++
            "{ \"source\": \"literal_int\", \"value\": 50 }] }, " ++
            "{ \"params\": [{ \"source\": \"body_field\", \"field\": \"target_id\" }, " ++
            "{ \"source\": \"body_json_array\", \"field\": \"items\", " ++
            "\"subfield\": \"product_id\" }] }]",
        buf.items,
    );

    // No queries is still a list: the operation takes one round trip,
    // and the server sends a count of zero.
    buf.clearRetainingCapacity();
    try emit_manifest_queries(buf.writer(), &.{});
    try std.testing.expectEqualStrings(", \"queries\": []", buf.items);
}

/// `prefetch_plan` of a TypeScript body with no `@param` hints.
fn test_plan(
    allocator: std.mem.Allocator,
    body: []const u8,
    literal_body: bool,
    found_sql: bool,
) @typeInfo(@TypeOf(prefetch_plan)).@"fn".return_type.? {
    const hints: [max_annotation_param_hints]?ParamHint = .{null} ** max_annotation_param_hints;
    return prefetch_plan(allocator, body, literal_body, '"', "//", found_sql, hints, 0);
}

test "prefetch_plan: a query with no SQL literal is two trips, not no queries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // The SQL is a template literal: no string literal to extract.
    const templated =
        \\{
        \\  const ids = msg.body.items.map(it => it.product_id);
        \\  return { products: db.queryAll(`SELECT id FROM products WHERE id IN (${ids})`, ...ids) };
        \\}
    ;
    const plan_templated =
        try test_plan(arena.allocator(), templated, false, false);
    try std.testing.expect(plan_templated == .two_trips);

    // Asks for nothing: one trip, no queries.
    const nothing = "{ return {}; }";
    const plan_nothing = try test_plan(arena.allocator(), nothing, false, false);
    try std.testing.expectEqual(@as(usize, 0), plan_nothing.one_trip.len);

    // A literal with parameters the scanner knows: one trip.
    const literal =
        \\{
        \\  const product = db.query("SELECT id FROM products WHERE id = ?1", msg.id);
        \\  return { product };
        \\}
    ;
    const plan_literal = try test_plan(arena.allocator(), literal, false, true);
    try std.testing.expectEqual(@as(usize, 1), plan_literal.one_trip.len);
    try std.testing.expect(plan_literal.one_trip[0].params[0].source == .id);

    // A literal with a parameter it does not know: two trips.
    const computed =
        \\{
        \\  const rows = db.queryAll("SELECT id FROM products WHERE name LIKE ?1", q);
        \\  return { rows };
        \\}
    ;
    try std.testing.expect(try test_plan(arena.allocator(), computed, false, true) ==
        .two_trips);

    // An arrow that is the object it returns: the same, one trip.
    const arrow = " product: db.query(\"SELECT id FROM products WHERE id = ?1\", msg.id) }";
    const plan_arrow = try test_plan(arena.allocator(), arrow, true, true);
    try std.testing.expectEqual(@as(usize, 1), plan_arrow.one_trip.len);
    try std.testing.expectEqualStrings("product", plan_arrow.one_trip[0].key);
    try std.testing.expect(plan_arrow.one_trip[0].params[0].source == .id);
}

test "prefetch_plan: msg.now as it is runs in one trip; arithmetic on it takes two" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // The operation's time, given as it is: the server writes it.
    const as_is =
        \\{
        \\  return { due: db.queryAll("SELECT id FROM jobs WHERE send_at <= ?1", msg.now) };
        \\}
    ;
    const plan = try test_plan(arena.allocator(), as_is, false, true);
    try std.testing.expectEqual(@as(usize, 1), plan.one_trip.len);
    try std.testing.expectEqual(@as(usize, 1), plan.one_trip[0].params.len);
    try std.testing.expect(plan.one_trip[0].params[0].source == .now);

    var buf = std.ArrayList(u8).init(std.testing.allocator);
    defer buf.deinit();

    try emit_manifest_queries(buf.writer(), plan.one_trip);
    try std.testing.expectEqualStrings(
        ", \"queries\": [{ \"params\": [{ \"source\": \"now\" }] }]",
        buf.items,
    );

    // Arithmetic is not read: the sidecar declares the query, with the
    // value its prefetch computed.
    const computed =
        \\{
        \\  return {
        \\    old: db.queryAll("SELECT id FROM jobs WHERE send_at <= ?1", msg.now - 86_400_000),
        \\  };
        \\}
    ;
    try std.testing.expect(try test_plan(arena.allocator(), computed, false, true) ==
        .two_trips);
}

test "prefetch_plan: msg.visitor and msg.user as they are run in one trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Who is asking, given as it is: the server writes both.
    const as_is =
        \\{
        \\  return {
        \\    seen: db.query("SELECT 1 FROM visits WHERE visitor = ?1", msg.visitor),
        \\    account: db.query("SELECT email FROM users WHERE user_id = ?1", msg.user),
        \\  };
        \\}
    ;
    const plan = try test_plan(arena.allocator(), as_is, false, true);
    try std.testing.expectEqual(@as(usize, 2), plan.one_trip.len);
    try std.testing.expect(plan.one_trip[0].params[0].source == .visitor);
    try std.testing.expect(plan.one_trip[1].params[0].source == .user);

    var buf = std.ArrayList(u8).init(std.testing.allocator);
    defer buf.deinit();

    try emit_manifest_queries(buf.writer(), plan.one_trip);
    try std.testing.expectEqualStrings(
        ", \"queries\": [{ \"params\": [{ \"source\": \"visitor\" }] }, " ++
            "{ \"params\": [{ \"source\": \"user\" }] }]",
        buf.items,
    );

    // Anything made from them is the sidecar's to compute: two trips.
    const computed =
        \\{
        \\  return { account: db.query("SELECT 1 FROM users WHERE user_id = ?1", msg.user + "") };
        \\}
    ;
    try std.testing.expect(try test_plan(arena.allocator(), computed, false, true) ==
        .two_trips);
}

test "prefetch_plan: two trips says why" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const hints: [max_annotation_param_hints]?ParamHint = .{null} ** max_annotation_param_hints;
    const TwoTrips = scanner.TwoTrips;
    const Case = struct { body: []const u8, found_sql: bool, reason: TwoTrips };
    const cases = [_]Case{
        .{ .found_sql = true, .reason = .loop, .body = 
        \\{
        \\  const rows = {};
        \\  for (const id of msg.body.ids) rows[id] = db.query("SELECT id FROM t WHERE id = ?1", id);
        \\  return rows;
        \\}
        },
        .{ .found_sql = false, .reason = .sql_built, .body = 
        \\{ return { rows: db.queryAll(`SELECT id FROM t WHERE id IN (${msg.body.ids})`) }; }
        },
        .{ .found_sql = true, .reason = .sql_built, .body = 
        \\{
        \\  const sql = "SELECT id FROM t WHERE kind = ?1";
        \\  return { rows: db.queryAll(names[msg.body.kind], "users") };
        \\}
        },
        .{ .found_sql = true, .reason = .queries_many, .body = 
        \\{
        \\  return {
        \\    a: db.query("SELECT 1"), b: db.query("SELECT 2"), c: db.query("SELECT 3"),
        \\    d: db.query("SELECT 4"), e: db.query("SELECT 5"),
        \\  };
        \\}
        },
        .{ .found_sql = true, .reason = .parameter, .body = 
        \\{ return { rows: db.queryAll("SELECT id FROM t WHERE name = ?1", pattern) }; }
        },
        .{ .found_sql = true, .reason = .returned_object, .body = 
        \\{
        \\  const rows = db.queryAll("SELECT id FROM t WHERE id = ?1", msg.id);
        \\  return rows;
        \\}
        },
    };
    for (cases) |case| {
        const plan = try prefetch_plan(
            arena.allocator(),
            case.body,
            false,
            '"',
            "//",
            case.found_sql,
            hints,
            0,
        );
        try std.testing.expect(plan == .two_trips);
        try std.testing.expectEqual(case.reason, plan.two_trips);
    }
    // Every reason says something of its own.
    for (std.enums.values(TwoTrips), 0..) |a, index| {
        try std.testing.expect(a.reason().len > 0);
        for (std.enums.values(TwoTrips)[index + 1 ..]) |b| {
            try std.testing.expect(!std.mem.eql(u8, a.reason(), b.reason()));
        }
    }
}

test "prefetch_plan: a comment does not change how a request runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // The word "for" in comments, of either kind; a comment before,
    // inside and after the returned object, between its entries and in
    // a query's parameters; a query in a comment, which is no query.
    const commented =
        \\{
        \\  // Looked for by id: for one order.
        \\  /* for each line, for(ever) */
        \\  // db.query("SELECT secret FROM keys"),
        \\  return {
        \\    // The order, if it is the visitor's.
        \\    order: db.query("SELECT id FROM orders WHERE id = ?1 AND visitor = ?2",
        \\      msg.id, // its id
        \\      /* who asks */ msg.visitor),
        \\    /* and its lines, return { x } */ lines: db.queryAll(
        \\      "SELECT id FROM lines WHERE order_id = ?1", msg.id), // all of them
        \\  }; // done, for now
        \\}
    ;
    const plan = try test_plan(arena.allocator(), commented, false, true);
    try std.testing.expect(plan == .one_trip);
    try std.testing.expectEqual(@as(usize, 2), plan.one_trip.len);
    try std.testing.expectEqualStrings("order", plan.one_trip[0].key);
    try std.testing.expectEqualStrings(
        "SELECT id FROM orders WHERE id = ?1 AND visitor = ?2",
        plan.one_trip[0].sql,
    );
    try std.testing.expectEqual(@as(usize, 2), plan.one_trip[0].params.len);
    try std.testing.expect(plan.one_trip[0].params[0].source == .id);
    try std.testing.expect(plan.one_trip[0].params[1].source == .visitor);
    try std.testing.expectEqualStrings("lines", plan.one_trip[1].key);
    try std.testing.expect(plan.one_trip[1].mode == .query_all);

    // The same without its comments: the same plan.
    const plain =
        \\{
        \\  return {
        \\    order: db.query("SELECT id FROM orders WHERE id = ?1 AND visitor = ?2",
        \\      msg.id,
        \\      msg.visitor),
        \\    lines: db.queryAll("SELECT id FROM lines WHERE order_id = ?1", msg.id),
        \\  };
        \\}
    ;
    const plan_plain = try test_plan(arena.allocator(), plain, false, true);
    try std.testing.expectEqual(plan.one_trip.len, plan_plain.one_trip.len);
    for (plan.one_trip, plan_plain.one_trip) |a, b| {
        try std.testing.expectEqualStrings(a.sql, b.sql);
        try std.testing.expectEqualStrings(a.key, b.key);
        try std.testing.expectEqual(a.params.len, b.params.len);
    }

    // A comment opener inside a string is text, and a real loop is
    // still a loop.
    const in_string =
        \\{ return { page: db.query("SELECT id FROM pages WHERE url = 'http://x' AND id = ?1", msg.id) }; }
    ;
    const plan_string = try test_plan(arena.allocator(), in_string, false, true);
    try std.testing.expectEqualStrings(
        "SELECT id FROM pages WHERE url = 'http://x' AND id = ?1",
        plan_string.one_trip[0].sql,
    );
    const looped =
        \\{
        \\  // one query per id
        \\  for (const id of msg.body.ids) db.query("SELECT id FROM t WHERE id = ?1", id);
        \\  return {};
        \\}
    ;
    const plan_looped = try test_plan(arena.allocator(), looped, false, true);
    try std.testing.expectEqual(scanner.TwoTrips.loop, plan_looped.two_trips);
}

test "two_trips_report: a count of one trip, a line for each of two, by name" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    var search = test_phase(.prefetch, "search", "h/search.ts", 14);
    search.two_trips = .parameter;
    var create = test_phase(.prefetch, "create_order", "h/create_order.ts", 47);
    create.two_trips = .sql_built;
    const annotations = [_]Annotation{
        test_phase(.prefetch, "get_order", "h/get_order.ts", 3),
        search,
        test_phase(.execute, "search", "h/search.ts", 20),
        create,
        test_phase(.prefetch, "list_orders", "h/list_orders.ts", 9),
        // A native prefetch is not the sidecar's: not counted.
        test_phase(.prefetch, "native", "h/native.zig", 1),
    };
    try scanner.two_trips_report(std.testing.allocator, report.writer(), &annotations);
    try std.testing.expectEqualStrings(
        "One round trip: 2 operation(s).\n" ++
            "Two round trips: 2 operation(s), whose queries the server cannot run ahead of " ++
            "the sidecar:\n" ++
            "  .create_order  " ++ comptime scanner.TwoTrips.sql_built.reason() ++
            " (h/create_order.ts:47)\n" ++
            "  .search        " ++ scanner.TwoTrips.parameter.reason() ++ " (h/search.ts:14)\n",
        report.items,
    );

    // All one trip: the count alone.
    report.clearRetainingCapacity();
    try scanner.two_trips_report(std.testing.allocator, report.writer(), annotations[0..1]);
    try std.testing.expectEqualStrings("One round trip: 1 operation(s).\n", report.items);

    // No sidecar: nothing.
    report.clearRetainingCapacity();
    try scanner.two_trips_report(std.testing.allocator, report.writer(), annotations[5..]);
    try std.testing.expectEqualStrings("", report.items);
}

test "project_zig_text: the project file is as zig fmt writes it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var annotations = std.ArrayList(Annotation).init(arena);
    const errors = try scan_file_content(arena,
        \\// [route] .get_item
        \\// match GET /items/:id
        \\// live
        \\export function route(req) { return { id: req.params.id }; }
        \\// [prefetch] .get_item
        \\export function prefetch(msg, db) { return {}; }
        \\// [handle] .get_item
        \\export function handle(ctx) { return "ok"; }
        \\// [render] .get_item
        \\export function render(ctx) { return ""; }
        \\// [route] .search
        \\// match GET /items
        \\// query q
        \\// query page
        \\export function route(req) { return { id: "" }; }
        \\// [route] .tagged
        \\// match GET /tagged
        \\// query tag
        \\export function route(req) { return { id: "" }; }
        \\// [worker] .charge
        \\// timeout 10s
        \\export async function charge(ctx) { return {}; }
        \\// [cron] .purge
        \\// every 1m
        \\// [prefetch] .purge
        \\export function prefetch(msg, db) { return {}; }
        \\// [handle] .purge
        \\export function handle(ctx, db) { return "ok"; }
        \\
    , "//", "h/items.ts", &annotations);
    try std.testing.expectEqual(@as(u32, 0), errors);
    try annotations.append(test_phase(.execute, "native", "h/native.zig", 1));

    // A query with each number of parameters the server takes, and one
    // of each kind.
    const ServerParam = scanner.ServerParam;
    const one = [_]ServerParam{.path_id};
    const two = [_]ServerParam{ .visitor, .user };
    const every = [_]ServerParam{
        .path_id,
        .{ .path_param = "slug" },
        .{ .body_field = .{ .field = "name", .absent = .null_value } },
        .zero_id,
        .{ .literal_int = -5 },
        .{ .body_json_array = .{ .field = "items", .subfield = "product_id" } },
        .now,
        .visitor,
        .user,
    };
    const query = PrefetchQuery{ .sql = "SELECT 1", .mode = .query, .params = &.{}, .key = "a" };
    const queries = [_]PrefetchQuery{ query, query, query, query };
    const server_params = [_][]const ServerParam{ &.{}, &one, &two, &every };
    for (annotations.items) |*ann| {
        if (ann.phase != .prefetch) continue;
        ann.prefetch_queries = &queries;
        ann.prefetch_server_queries = &server_params;
    }
    var two_trips = test_phase(.prefetch, "search", "h/items.ts", 1);
    two_trips.two_trips = .parameter;
    try annotations.append(two_trips);

    const registry = [_]OperationEntry{
        .{ .name = "root", .value = 0, .mutation = false },
        .{ .name = "get_item", .value = 1, .mutation = false },
        .{ .name = "search", .value = 2, .mutation = false },
        .{ .name = "charge", .value = 3, .worker = true },
        .{ .name = "purge", .value = 5 },
        .{ .name = "native", .value = 6 },
        .{ .name = "tagged", .value = 7 },
    };
    const statuses = [_][]const u8{ "ok", "storage_error", "not_found" };
    for ([_]?u32{ null, 8_192 }) |body_max| {
        const text = try scanner.project_zig_text(
            arena,
            annotations.items,
            &registry,
            &statuses,
            body_max,
            "tigerweb",
        );
        // The lists this test is for are in it.
        try std.testing.expect(std.mem.indexOf(u8, text, ".params = &.{ .{ .source = .visitor") !=
            null);
        try std.testing.expect(std.mem.indexOf(u8, text, ".query_params = &.{ \"q\", \"page\" }") !=
            null);

        const source = try arena.dupeZ(u8, text);
        var tree = try std.zig.Ast.parse(arena, source, .zig);
        defer tree.deinit(arena);

        try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
        const formatted = try tree.render(arena);
        try std.testing.expectEqualStrings(formatted, text);
    }
}

// --- Following `route` ---

fn test_route_trace(arena: std.mem.Allocator, body: []const u8, pattern: []const u8) RouteTrace {
    return route_trace_ts(arena, body, "req", pattern_path_params(arena, pattern));
}

test "route trace: the shapes the example app's routes take" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const expectEqualStrings = std.testing.expectEqualStrings;
    const expect = std.testing.expect;

    // The id is the path's; no body returned.
    const by_path = test_route_trace(arena,
        \\  return { id: req.params.id };
    , "/products/:id");
    try expectEqualStrings("id", by_path.id.path_param);
    try expect(by_path.body == .request);

    // Nothing returned: the zero id, the request's own body.
    const nothing = test_route_trace(arena, "  return {};", "/products");
    try expect(nothing.id == .zero_id);
    try expect(nothing.body == .request);
    try expectEqualStrings("name", nothing.field("name").body_field.field);
    try expect(nothing.field("name").body_field.absent == .null_value);

    // The id is in the body, zero when absent; a guard returns null.
    const by_body = test_route_trace(arena,
        \\  const parsed = JSON.parse(req.body || "{}");
        \\  const name = String(parsed.name || "");
        \\  if (name.length === 0) return null;
        \\  const id = String(parsed.id || "0".repeat(32));
        \\  return {
        \\    id,
        \\    body: {
        \\      id, name,
        \\      price_cents: Number(parsed.price_cents ?? 0),
        \\    },
        \\  };
    , "/products");
    try expectEqualStrings("id", by_body.id.body_field.field);
    try expect(by_body.id.body_field.absent == .zeros);
    try expectEqualStrings("name", by_body.field("name").body_field.field);
    try expect(by_body.field("name").body_field.absent == .empty);
    // Number(...) is not followed, and a field `route` did not return
    // is not guessed at.
    try expect(by_body.field("price_cents") == .unknown);
    try expect(by_body.field("description") == .unknown);

    // A body field that is another path parameter, and a constant id.
    const by_sub = test_route_trace(arena,
        \\  return { id: "0".repeat(32), body: { target_id: req.params.sub_id, quantity } };
    , "/products/:id/transfer-inventory/:sub_id");
    try expect(by_sub.id == .zero_id);
    try expectEqualStrings("sub_id", by_sub.field("target_id").path_param);
    try expect(by_sub.field("quantity") == .unknown);
}

test "route trace: a shape that is not followed is unknown, never guessed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const expect = std.testing.expect;

    // Two object returns: which one applies depends on the request.
    const two = test_route_trace(arena,
        \\  if (req.params.id) return { id: req.params.id };
        \\  return { id: "0".repeat(32) };
    , "/products/:id");
    try expect(two.id == .unknown);
    try expect(two.body == .unknown);

    // The result is built elsewhere.
    try expect(test_route_trace(arena, "  return build(req);", "/products").id == .unknown);

    // A spread could carry an id.
    try expect(test_route_trace(arena, "  return { ...base };", "/products").id == .unknown);

    // A query parameter is not a path parameter.
    const query = test_route_trace(arena,
        \\  const q = req.params.q || "";
        \\  return { id: "0".repeat(32), body: { query: q } };
    , "/products");
    try expect(query.field("query") == .unknown);

    // `parsed` is not the request body.
    const other = test_route_trace(arena,
        \\  const parsed = decode(req.body);
        \\  return { id: String(parsed.id || "") };
    , "/products");
    try expect(other.id == .unknown);

    // String(undefined) is the text "undefined", which the server
    // would not produce.
    const stringified = test_route_trace(arena,
        \\  const parsed = JSON.parse(req.body || "{}");
        \\  return { id: String(parsed.id) };
    , "/products");
    try expect(stringified.id == .unknown);

    // The body is not an object literal.
    const opaque_body = test_route_trace(arena,
        \\  const parsed = JSON.parse(req.body || "{}");
        \\  return { id: req.params.id, body: parsed };
    , "/products/:id");
    try expect(opaque_body.body == .unknown);

    // A name bound twice.
    const rebound = test_route_trace(arena,
        \\  const parsed = JSON.parse(req.body || "{}");
        \\  if (x) { const id = "a"; use(id); }
        \\  const id = String(parsed.id || "");
        \\  return { id };
    , "/products");
    try expect(rebound.id == .unknown);
}

test "server_queries: predicted from the trace, or not at all" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const expect = std.testing.expect;

    const queries = [_]PrefetchQuery{.{
        .sql = "SELECT 1",
        .mode = .query,
        .params = &.{
            .{ .source = .id, .field = "", .int_val = 0 },
            .{ .source = .body_field, .field = "target_id", .int_val = 0 },
            .{ .source = .literal_int, .field = "", .int_val = 50 },
        },
        .key = "a",
    }};

    const trace: RouteTrace = .{
        .id = .{ .path_param = "id" },
        .body = .{ .fields = &.{
            .{ .name = "target_id", .value = .{ .path_param = "sub_id" } },
        } },
    };
    const predicted = server_queries(arena, &queries, &trace) orelse return error.NotPredicted;
    try expect(predicted[0][0] == .path_id);
    try std.testing.expectEqualStrings("sub_id", predicted[0][1].path_param);
    try std.testing.expectEqual(@as(i64, 50), predicted[0][2].literal_int);

    // One parameter that cannot be predicted: no prediction at all.
    const partial: RouteTrace = .{ .id = .{ .path_param = "id" }, .body = .{ .fields = &.{} } };
    try expect(server_queries(arena, &queries, &partial) == null);
    try expect(server_queries(arena, &queries, &RouteTrace.unknown) == null);

    // A handler language the scanner does not follow keeps the old
    // assumption.
    const assumed = server_queries(arena, &queries, &RouteTrace.request_shaped) orelse
        return error.NotPredicted;
    try expect(assumed[0][0] == .path_id);
    try std.testing.expectEqualStrings("target_id", assumed[0][1].body_field.field);
}

test "route_request_name: the route function's own name for the request" {
    const source =
        \\// [route] .get_product
        \\// match GET /products/:id
        \\export function route(_request: RouteRequest): RouteResult | null {
        \\  return { id: _request.params.id };
        \\}
    ;
    try std.testing.expectEqualStrings("_request", route_request_name(source, 1).?);
    try std.testing.expect(route_request_name("export function route() {}", 1) == null);
}

// --- What a sidecar handler's prefetch may be ---

const test_prefetch_header = "export function prefetch(msg: PrefetchMessage, db: PrefetchDb) ";

var test_prefetch_keys_buffer: [512]u8 = undefined;

fn test_prefetch_keys(body: []const u8) PrefetchContractError![]const u8 {
    const declared = try prefetch_declared(test_prefetch_header, body, "//");
    var stream = std.io.fixedBufferStream(&test_prefetch_keys_buffer);
    for (declared.keys[0..declared.count]) |key| {
        stream.writer().print("{s}:{s} ", .{ key.key, @tagName(key.mode) }) catch unreachable;
    }
    return stream.getWritten();
}

test "prefetch_declared: queries are named in the order they are made" {
    try std.testing.expectEqualStrings("order:query ", try test_prefetch_keys(
        \\  return { order: db.query("SELECT id, total FROM orders WHERE id = ?1", msg.id) };
    ));
    const three = "source:query target:query all:query_all ";
    try std.testing.expectEqualStrings(three, try test_prefetch_keys(
        \\  const like = `%${msg.body.q}%`; // db.query( in a comment is no query
        \\  return {
        \\    source: db.query("SELECT a, b FROM t WHERE x IN (?1, ?2)", msg.id, like),
        \\    /* target: the other one */
        \\    target: db.query("SELECT ')' FROM t"),
        \\    all: db.queryAll("SELECT id FROM t LIMIT ?1", 50),
        \\  };
    ));
    // Held in a name first, returned by that name or another.
    try std.testing.expectEqualStrings("first:query rest:query_all ", try test_prefetch_keys(
        \\  const first = db.query("SELECT 1");
        \\  const rows = db.queryAll("SELECT 2");
        \\  return { first, rest: rows };
    ));
    try std.testing.expectEqualStrings("a:query b:query ", try test_prefetch_keys(
        \\  const a = db.query("SELECT 1");
        \\  return ({ a, b: db.query("SELECT 2") });
    ));
    // Nothing to read.
    try std.testing.expectEqualStrings("", try test_prefetch_keys("  return {};"));
    try std.testing.expectEqualStrings("", try test_prefetch_keys(""));
}

test "prefetch_declared: an arrow that is the object it returns" {
    const header = "export const prefetch = (msg: PrefetchMessage, db: PrefetchDb) => (";
    const declared = try prefetch_declared(header,
        \\ order: db.query("SELECT id FROM orders WHERE id = ?1", msg.id),
        \\  items: db.queryAll("SELECT id FROM items") }
    , "//");
    try std.testing.expectEqual(@as(u8, 2), declared.count);
    try std.testing.expectEqualStrings("order", declared.keys[0].key);
    try std.testing.expectEqual(PrefetchMode.query_all, declared.keys[1].mode);
    // Nothing to read.
    try std.testing.expectEqual(@as(u8, 0), (try prefetch_declared(header, " }", "//")).count);
    // The same rules: a value that is not a query, and a query not returned.
    try std.testing.expectError(error.ValueNotAQuery, prefetch_declared(
        header,
        " a: db.query(\"SELECT 1\"), b: 7 }",
        "//",
    ));
    try std.testing.expectError(error.Async, prefetch_declared(
        "export const prefetch = async (msg, db) => (",
        " a: db.query(\"SELECT 1\") }",
        "//",
    ));
}

test "prefetch_declared: async, and every other way to wait, is refused" {
    const body = "  return { a: db.query(\"SELECT 1\") };";
    try std.testing.expectError(error.Async, prefetch_declared(
        "export async function prefetch(msg: PrefetchMessage, db: PrefetchDb) ",
        body,
        "//",
    ));
    try std.testing.expectError(error.Async, prefetch_declared(
        "export const prefetch = async (msg: PrefetchMessage, db: PrefetchDb) => ",
        body,
        "//",
    ));
    try std.testing.expectError(error.Async, prefetch_declared(
        "export function prefetch(msg: Msg, db: Db): Promise<unknown> ",
        body,
        "//",
    ));
    // The word in a comment above the function is not the keyword.
    _ = try prefetch_declared("// not async\nexport function prefetch(msg, db) ", body, "//");

    try std.testing.expectError(error.Waits, test_prefetch_keys(
        \\  const a = await db.query("SELECT 1");
        \\  return { a };
    ));
    try std.testing.expectError(error.Waits, test_prefetch_keys(
        \\  const load = async () => db.query("SELECT 1");
        \\  return { a: load() };
    ));
    try std.testing.expectError(error.Waits, test_prefetch_keys(
        "  return Promise.resolve({ a: db.query(\"SELECT 1\") });",
    ));
    try std.testing.expectError(error.Waits, test_prefetch_keys(
        "  return helper(db).then((rows) => ({ rows }));",
    ));
    // Said in a comment or a string, it is not done.
    try std.testing.expectEqualStrings("a:query ", try test_prefetch_keys(
        \\  // no await here: the server reads it
        \\  return { a: db.query("SELECT 'await', 'then' FROM t") };
    ));
}

test "prefetch_declared: an arrow's header ends at its `=>`" {
    // A prefetch that is an arrow whose body is an expression, not the
    // object it returns: its header runs on into the next function, an
    // async worker. That one is not this one.
    const content =
        \\// [prefetch] .charge
        \\export const prefetch = (msg: PrefetchMessage, db: PrefetchDb) => none;
        \\
        \\// [worker] .charge
        \\export async function charge(ctx: WorkerContext): Promise<unknown> {
        \\  return {};
        \\}
    ;
    const header = function_header(content, 1);
    try std.testing.expect(std.mem.indexOf(u8, header, "async function charge") != null);
    const declared = try prefetch_declared(header, test_body(content), "//");
    try std.testing.expectEqual(@as(u8, 0), declared.count);
}

test "prefetch_declared: what is returned is the queries, each once, in order" {
    try std.testing.expectError(error.OrderDiffers, test_prefetch_keys(
        \\  const target = db.query("SELECT 2");
        \\  const source = db.query("SELECT 1");
        \\  return { source, target };
    ));
    try std.testing.expectError(error.OrderDiffers, test_prefetch_keys(
        \\  const a = db.query("SELECT 1");
        \\  return { b: db.query("SELECT 2"), a };
    ));
    try std.testing.expectError(error.OrderDiffers, test_prefetch_keys(
        \\  const a = db.query("SELECT 1");
        \\  return { a, again: a };
    ));
    try std.testing.expectError(error.QueryNotReturned, test_prefetch_keys(
        \\  const a = db.query("SELECT 1");
        \\  const unused = db.query("SELECT 2");
        \\  return { a };
    ));
    try std.testing.expectError(error.ValueNotAQuery, test_prefetch_keys(
        "  return { a: db.query(\"SELECT 1\"), limit: 50 };",
    ));
    try std.testing.expectError(error.ValueNotAQuery, test_prefetch_keys(
        \\  const rest = { limit: 50 };
        \\  return { a: db.query("SELECT 1"), ...rest };
    ));
    try std.testing.expectError(error.ValueNotAQuery, test_prefetch_keys(
        "  return { a: other.query(\"SELECT 1\"), b: db.query(\"SELECT 2\") };",
    ));
    try std.testing.expectError(error.ReturnsNoLiteral, test_prefetch_keys(
        \\  const queries = {};
        \\  queries.a = db.query("SELECT 1");
        \\  return queries;
    ));
    try std.testing.expectError(error.ReturnsNoLiteral, test_prefetch_keys(
        "  db.query(\"SELECT 1\");",
    ));
    try std.testing.expectError(error.ReturnsMore, test_prefetch_keys(
        \\  if (!msg.id) return {};
        \\  return { a: db.query("SELECT 1") };
    ));

    var many = std.ArrayList(u8).init(std.testing.allocator);
    defer many.deinit();

    try many.appendSlice("  return {");
    for (0..prefetch_declared_max) |index| {
        try many.writer().print(" k{d}: db.query(\"SELECT 1\"),", .{index});
    }
    const length_at_limit = many.items.len;
    try many.appendSlice(" };");
    const declared = try prefetch_declared(test_prefetch_header, many.items, "//");
    try std.testing.expectEqual(@as(u8, prefetch_declared_max), declared.count);
    many.shrinkRetainingCapacity(length_at_limit);
    try many.appendSlice(" one_more: db.query(\"SELECT 1\"), };");
    try std.testing.expectError(
        error.TooManyQueries,
        prefetch_declared(test_prefetch_header, many.items, "//"),
    );
}

test "declaration_async: an async route, handle or render is refused" {
    const refused = [_][]const u8{
        "// [handle] .a\nexport async function handle(ctx: HandleContext, db: WriteDb) ",
        "// [render] .a\nexport const render = async (ctx: RenderContext) => ",
        "// [route] .a\nexport const route = async req => ",
        "// [handle] .a\nexport function handle(ctx, db): Promise<string> ",
        "// [route] .a\nexport const route = (req: Req): Promise<Result | null> => ",
    };
    for (refused) |header| {
        try std.testing.expect(declaration_async(header, "//"));
    }
    const plain = "// [handle] .a\nexport function handle(ctx, db) ";
    try std.testing.expect(!declaration_async(plain, "//"));
    // The word in a comment above the function is not the keyword.
    try std.testing.expect(!declaration_async("// not async\nexport function render(ctx) ", "//"));

    // An arrow whose body is an expression: its header runs on into
    // the next function, an async worker. That one is not this one.
    const content =
        \\// [render] .charge
        \\export const render = (ctx: RenderContext) => "";
        \\
        \\// [worker] .charge
        \\export async function charge(ctx: WorkerContext, db: ReadDb): Promise<unknown> {
        \\  return {};
        \\}
    ;
    const header = function_header(content, 1);
    try std.testing.expect(std.mem.indexOf(u8, header, "async function charge") != null);
    try std.testing.expect(!declaration_async(header, "//"));
}

test "synchronous_message: says what to do instead" {
    for ([_]Phase{ .translate, .execute, .render }) |phase| {
        const message = synchronous_message(phase);
        try std.testing.expect(std.mem.startsWith(u8, message, "must not be async"));
        try std.testing.expect(std.mem.indexOf(u8, message, "remove `async`") != null);
    }
    const handle = synchronous_message(.execute);
    try std.testing.expect(std.mem.indexOf(u8, handle, "belongs in a worker") != null);
}

// --- What a sidecar handler may not call ---

/// The forms `NondeterminismIterator` finds in `body`, by name, joined
/// by commas.
fn test_nondeterministic(body: []const u8, buffer: []u8) ![]const u8 {
    var stream = std.io.fixedBufferStream(buffer);
    var found = NondeterminismIterator.init(body, "//");
    while (found.next()) |use| {
        assert(use.pos < body.len);
        if (stream.pos > 0) try stream.writer().writeByte(',');
        try stream.writer().writeAll(@tagName(use.form));
    }
    return stream.getWritten();
}

/// What `nondeterminism_check` reports for one TypeScript file.
fn test_nondeterminism_check(content: []const u8, report: *std.ArrayList(u8)) !u32 {
    var annotations = std.ArrayList(Annotation).init(std.testing.allocator);
    defer free_test_scan(&annotations);

    const scan_errors = try scan_file_content(
        std.testing.allocator,
        content,
        "//",
        "file.ts",
        &annotations,
    );
    try std.testing.expectEqual(@as(u32, 0), scan_errors);
    const file: FileRecord = .{ .path = "file.ts", .content = content };
    return nondeterminism_check(file, annotations.items, report.writer());
}

test "nondeterminism: each form is refused, whitespace between its parts" {
    const refused = [_]struct { code: []const u8, form: []const u8 }{
        .{ .code = "const row = await db.get(1);", .form = "await" },
        .{ .code = "const t = Date.now();", .form = "date_now" },
        .{ .code = "const t = Date\n  . now ( );", .form = "date_now" },
        .{ .code = "const d = new Date();", .form = "date_new" },
        .{ .code = "const d = new  Date( \n );", .form = "date_new" },
        .{ .code = "const d = new Date;", .form = "date_new" },
        .{ .code = "const s = Date();", .form = "date_call" },
        .{ .code = "const t = performance.now();", .form = "performance_now" },
        .{ .code = "const r = Math.random();", .form = "math_random" },
        .{ .code = "const id = crypto.randomUUID();", .form = "crypto_random_uuid" },
        .{ .code = "crypto.getRandomValues(bytes);", .form = "crypto_get_random_values" },
        .{ .code = "fetch(url);", .form = "fetch" },
        .{ .code = "const a = fetch\n(url);", .form = "fetch" },
        .{ .code = "const a = [...fetch(url)];", .form = "fetch" },
        .{ .code = "setTimeout(f, 10);", .form = "set_timeout" },
        .{ .code = "setInterval(f, 10);", .form = "set_interval" },
        .{ .code = "setImmediate(f);", .form = "set_immediate" },
        .{ .code = "queueMicrotask(f);", .form = "queue_microtask" },
        .{ .code = "p.then(f);", .form = "then" },
        .{ .code = "p\n  .then (f);", .form = "then" },
        .{ .code = "p?.then(f);", .form = "then" },
        .{ .code = "const p = new Promise((resolve) => resolve(1));", .form = "promise_new" },
        .{ .code = "const p = new Promise<void>((resolve) => resolve());", .form = "promise_new" },
    };
    var buffer: [256]u8 = undefined;
    for (refused) |case| {
        const found = try test_nondeterministic(case.code, &buffer);
        try std.testing.expectEqualStrings(case.form, found);
    }
}

test "nondeterminism: what only looks like a form is not one" {
    const accepted = [_][]const u8{
        "const q = prefetch(msg);",
        "const o = fetchOrder(1); const f = refetch(2); const s = mySetTimeout(f);",
        "const o = order.fetch(1); const p = api . fetch(2);",
        "const d = new Date(ctx.now); const e = new Date(row.created_at * 1000);",
        "const u = Date.UTC(2026, 1, 1); const p = Date.parse(text); let d: Date;",
        "const then = 1; const x = order.await; const r = obj.random();",
        "// Date.now(), Math.random(), fetch(url), await x, p.then(f)",
        "/* setTimeout(f, 10) and new Promise(r) */",
        "const a = \"fetch(url) await Date.now()\"; const b = 'setTimeout(f)';",
        "db.query(\"SELECT fetch(x), random() FROM t WHERE then = ?1\", ctx.id);",
        "const page = `<script>setTimeout(() => fetch(u).then(f), 1); await x;</script>`;",
        "const page = `${ctx.id} Math.random() ${row.name}`;",
        "const page = `a ${ { b: 1 }.b } c`; const d = new Date(ctx.now);",
        "const page = `a ${'}'} b ${\"`\"} c`;",
    };
    var buffer: [256]u8 = undefined;
    for (accepted) |code| {
        try std.testing.expectEqualStrings("", try test_nondeterministic(code, &buffer));
    }
}

test "nondeterminism: a template's `${...}` parts are code" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("math_random", try test_nondeterministic(
        "const page = `<p>${Math.random()}</p>`;",
        &buffer,
    ));
    // A template in a part, and its own part.
    try std.testing.expectEqualStrings("date_now", try test_nondeterministic(
        "const page = `<ul>${items.map((i) => `<li>${i.name} ${Date.now()}</li>`)}</ul>`;",
        &buffer,
    ));
    // Braces of code in a part, then code after the template.
    try std.testing.expectEqualStrings("fetch,set_timeout", try test_nondeterministic(
        "const page = `a ${ fetch({ b: 1 }) } setTimeout(f) c`; setTimeout(f);",
        &buffer,
    ));
    // Parts nested past what the build reads are refused, not passed.
    var nested: [256]u8 = undefined;
    var stream = std.io.fixedBufferStream(&nested);
    for (0..9) |_| try stream.writer().writeAll("`${");
    try std.testing.expectEqualStrings("templates_deep", try test_nondeterministic(
        stream.getWritten(),
        &buffer,
    ));
}

test "nondeterminism: refused in a handle and a render, with what to use instead" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    const errors = try test_nondeterminism_check(
        \\// [route] .a
        \\export function route(req) {
        \\  return { id: crypto.randomUUID() };
        \\}
        \\// [prefetch] .a
        \\export function prefetch(msg) {
        \\  setTimeout(f, 1);
        \\  return { a: db.query("SELECT 1 WHERE x = ?1", msg.id) };
        \\}
        \\// [handle] .a
        \\export function handle(ctx, db) {
        \\  if (Math.random() > 0.5) return "ok";
        \\  return "ok";
        \\}
        \\// [render] .a
        \\export function render(ctx) {
        \\  return `<p>${new Date()}</p><p>${fetch(ctx.id)}</p>`;
        \\}
    , &report);
    try std.testing.expectEqual(@as(u32, 5), errors);
    try std.testing.expectEqualStrings(
        "error: file.ts:3: [route] .a uses `crypto.randomUUID()`, which is not the " ++
            "operation's randomness: use `req.random`\n" ++
            "error: file.ts:7: [prefetch] .a uses `setTimeout()`, which waits: work that " ++
            "waits belongs in a [worker]\n" ++
            "error: file.ts:12: [handle] .a uses `Math.random()`, which is not the " ++
            "operation's randomness: use `ctx.random`\n" ++
            "error: file.ts:17: [render] .a uses `new Date()`, which reads the machine's " ++
            "clock: use `ctx.now`, the operation's time\n" ++
            "error: file.ts:17: [render] .a uses `fetch()`, which reaches outside the " ++
            "server: do it in a [worker]\n",
        report.items,
    );

    // Each form, in a handle and in a render.
    const forms = [_][]const u8{
        "await x",                   "Date.now()",    "new Date()",          "Date()",
        "performance.now()",         "Math.random()", "crypto.randomUUID()", "fetch(u)",
        "crypto.getRandomValues(b)", "setTimeout(f)", "setInterval(f)",      "setImmediate(f)",
        "queueMicrotask(f)",         "p.then(f)",     "new Promise(f)",
    };
    for (forms) |form| {
        for ([_][]const u8{ "handle(ctx, db)", "render(ctx)" }) |function| {
            var content: [256]u8 = undefined;
            const phase = function[0..std.mem.indexOfScalar(u8, function, '(').?];
            const source = try std.fmt.bufPrint(
                &content,
                "// [{s}] .a\nexport function {s} {{\n  const x = {s};\n  return \"ok\";\n}}\n",
                .{ phase, function, form },
            );
            report.clearRetainingCapacity();
            try std.testing.expectEqual(@as(u32, 1), try test_nondeterminism_check(
                source,
                &report,
            ));
        }
    }
}

test "nondeterminism: a prefetch's waits are its contract's, a worker's are its own" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();
    // `await` in a prefetch: `prefetch_declared` refuses it, with its
    // own message; this check says nothing more.
    try std.testing.expectEqual(@as(u32, 0), try test_nondeterminism_check(
        \\// [prefetch] .a
        \\export function prefetch(msg) {
        \\  const p = new Promise(f); p.then(g);
        \\  return { a: await db.query("SELECT 1 WHERE x = ?1", msg.id) };
        \\}
    , &report));
    try std.testing.expectEqual(@as(u32, 0), try test_nondeterminism_check(
        \\// [worker] .charge
        \\export async function charge(ctx, db) {
        \\  const row = await db.query("SELECT 1 WHERE x = ?1", ctx.id);
        \\  await new Promise((resolve) => setTimeout(resolve, 10));
        \\  const answer = await fetch(`https://example.com/${ctx.id}?t=${Date.now()}`);
        \\  return answer.json().then((x) => x);
        \\}
    , &report));
    try std.testing.expectEqualStrings("", report.items);
}

test "nondeterminism: every handler of the example passes, its workers included" {
    const allocator = std.testing.allocator;
    var dir = try std.fs.cwd().openDir("examples/ecommerce-ts/handlers", .{ .iterate = true });
    defer dir.close();

    var report = std.ArrayList(u8).init(allocator);
    defer report.deinit();

    var files: u32 = 0;
    var workers_waiting: u32 = 0;
    var iterator = dir.iterate();
    while (try iterator.next()) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".ts")) continue;
        const content = try dir.readFileAlloc(allocator, entry.name, 1024 * 1024);
        defer allocator.free(content);

        try std.testing.expectEqual(@as(u32, 0), try test_nondeterminism_check(
            content,
            &report,
        ));
        files += 1;
        if (std.mem.indexOf(u8, content, "// [worker]") != null and
            std.mem.indexOf(u8, content, "await new Promise") != null)
        {
            workers_waiting += 1;
        }
    }
    try std.testing.expectEqualStrings("", report.items);
    try std.testing.expect(files >= 26);
    // The three workers wait: their exemption is what lets them pass.
    try std.testing.expectEqual(@as(u32, 3), workers_waiting);
}

test "function_header: from the annotation to the body, types and all" {
    const content =
        \\// [route] .get_thing
        \\export function route(req: Req): Result | null { return {}; }
        \\
        \\// [prefetch] .get_thing
        \\export async function prefetch(msg: { id: string }, db: Db): Promise<{ a: number }> {
        \\  return {};
        \\}
    ;
    const header = function_header(content, 4);
    try std.testing.expect(std.mem.indexOf(u8, header, "async function prefetch") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "Promise<{ a: number }>") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "route") == null);
    try std.testing.expect(std.mem.indexOf(u8, header, "return") == null);
}

// --- A worker's timeout: `// timeout 2m` ---

test "timeout directive: seconds and minutes, both ends of the range" {
    const accepted = [_]struct { line: []const u8, timeout_ms: u32 }{
        .{ .line = "// timeout 1s", .timeout_ms = 1_000 },
        .{ .line = "// timeout 30s", .timeout_ms = 30_000 },
        .{ .line = "  //   timeout 2m  ", .timeout_ms = 120_000 },
        .{ .line = "// timeout 600s", .timeout_ms = 600_000 },
        .{ .line = "// timeout 10m", .timeout_ms = 600_000 },
        .{ .line = "// timeout 1m\r", .timeout_ms = 60_000 },
    };
    for (accepted) |case| {
        const directive = parse_timeout_directive(case.line, "//").?;
        try std.testing.expectEqual(case.timeout_ms, try directive.timeout_ms);
    }
    try std.testing.expectEqual(
        @as(u32, protocol.worker_timeout_max_ms),
        try parse_timeout_directive("// timeout 10m", "//").?.timeout_ms,
    );
    try std.testing.expectEqual(
        @as(u32, protocol.worker_timeout_min_ms),
        try parse_timeout_directive("// timeout 1s", "//").?.timeout_ms,
    );

    // Not a directive: another word, or not a comment.
    try std.testing.expect(parse_timeout_directive("// timeouts are handled below", "//") == null);
    try std.testing.expect(parse_timeout_directive("// timeout_ms 5", "//") == null);
    try std.testing.expect(parse_timeout_directive("// the timeout 2m", "//") == null);
    try std.testing.expect(parse_timeout_directive("timeout 2m", "//") == null);
    // Any language's comment.
    const hash = parse_timeout_directive("# timeout 2m", "#").?;
    try std.testing.expectEqual(@as(u32, 120_000), try hash.timeout_ms);
}

test "timeout directive: what is not a timeout, and why" {
    const refused = [_]struct { line: []const u8, err: scanner.TimeoutError }{
        .{ .line = "// timeout", .err = error.NotADuration },
        .{ .line = "// timeout 30", .err = error.NotADuration },
        .{ .line = "// timeout 2 m", .err = error.NotADuration },
        .{ .line = "// timeout 1.5m", .err = error.NotADuration },
        .{ .line = "// timeout m", .err = error.NotADuration },
        .{ .line = "// timeout -5s", .err = error.NotADuration },
        .{ .line = "// timeout 2m30s", .err = error.NotADuration },
        .{ .line = "// timeout: 2m", .err = error.NotADuration },
        .{ .line = "// timeout 500ms", .err = error.Unit },
        .{ .line = "// timeout 1h", .err = error.Unit },
        .{ .line = "// timeout 2M", .err = error.Unit },
        .{ .line = "// timeout 2min", .err = error.Unit },
        .{ .line = "// timeout 0s", .err = error.Zero },
        .{ .line = "// timeout 0m", .err = error.Zero },
        .{ .line = "// timeout 601s", .err = error.OverMax },
        .{ .line = "// timeout 11m", .err = error.OverMax },
        .{ .line = "// timeout 99999999999999999999999m", .err = error.OverMax },
    };
    for (refused) |case| {
        const directive = parse_timeout_directive(case.line, "//").?;
        try std.testing.expectError(case.err, directive.timeout_ms);
    }
}

fn test_timeout_take(
    report: *std.ArrayList(u8),
    phase: Phase,
    line: []const u8,
    pending: *PendingTimeout,
) !u32 {
    report.clearRetainingCapacity();
    return timeout_directive_take(
        report.writer(),
        "src/process_image.ts",
        8,
        phase,
        "process_image",
        parse_timeout_directive(line, "//").?,
        pending,
    );
}

test "timeout directive: the build's errors say what is wrong and what is accepted" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    const cases = [_]struct { line: []const u8, said: []const u8 }{
        .{
            .line = "// timeout 2 m",
            .said = "error: src/process_image.ts:8: [worker] .process_image timeout `2 m` " ++
                "is not a duration. Write a whole number and its unit with no space " ++
                "between them, from 1s to 10m: `// timeout 30s`, `// timeout 2m`\n",
        },
        .{
            .line = "// timeout 500ms",
            .said = "error: src/process_image.ts:8: [worker] .process_image timeout `500ms` " ++
                "has a unit that is not s (seconds) or m (minutes). A timeout is from 1s " ++
                "to 10m: `// timeout 30s`, `// timeout 2m`\n",
        },
        .{
            .line = "// timeout 0s",
            .said = "error: src/process_image.ts:8: [worker] .process_image timeout `0s` " ++
                "is zero. A timeout is from 1s to 10m\n",
        },
        .{
            .line = "// timeout 1h",
            .said = "error: src/process_image.ts:8: [worker] .process_image timeout `1h` " ++
                "has a unit that is not s (seconds) or m (minutes). A timeout is from 1s " ++
                "to 10m: `// timeout 30s`, `// timeout 2m`\n",
        },
        .{
            .line = "// timeout 20m",
            .said = "error: src/process_image.ts:8: [worker] .process_image timeout `20m` " ++
                "is over the most a worker may have, 10 minutes. A running worker holds " ++
                "one of the server's 16 places for workers for as long as it runs, and " ++
                "while every place is held no other worker runs\n",
        },
    };
    for (cases) |case| {
        var pending: PendingTimeout = .{};
        try std.testing.expectEqual(
            @as(u32, 1),
            try test_timeout_take(&report, .worker, case.line, &pending),
        );
        try std.testing.expectEqualStrings(case.said, report.items);
        try std.testing.expect(pending.timeout_ms == null);
    }

    // Given twice: the second is refused, also after a first refused.
    var pending: PendingTimeout = .{};
    try std.testing.expectEqual(
        @as(u32, 0),
        try test_timeout_take(&report, .worker, "// timeout 2m", &pending),
    );
    try std.testing.expectEqualStrings("", report.items);
    try std.testing.expectEqual(@as(?u32, 120_000), pending.timeout_ms);
    try std.testing.expectEqual(
        @as(u32, 1),
        try test_timeout_take(&report, .worker, "// timeout 5m", &pending),
    );
    try std.testing.expectEqualStrings("error: src/process_image.ts:8: [worker] " ++
        ".process_image has a second timeout. A worker has one\n", report.items);
    try std.testing.expectEqual(@as(?u32, 120_000), pending.timeout_ms);

    pending = .{};
    _ = try test_timeout_take(&report, .worker, "// timeout soon", &pending);
    try std.testing.expectEqual(
        @as(u32, 1),
        try test_timeout_take(&report, .worker, "// timeout 2m", &pending),
    );
    try std.testing.expect(std.mem.indexOf(u8, report.items, "a second timeout") != null);

    // On a request handler: refused, saying its one limit.
    for ([_]Phase{ .translate, .prefetch, .execute, .render }) |phase| {
        pending = .{};
        try std.testing.expectEqual(
            @as(u32, 1),
            try test_timeout_take(&report, phase, "// timeout 2m", &pending),
        );
        try std.testing.expect(std.mem.endsWith(u8, report.items, ".process_image cannot " ++
            "have a timeout: only a [worker] can. Request handlers have one limit, " ++
            "5 seconds; work that takes longer belongs in a worker\n"));
        try std.testing.expect(!pending.seen);
    }
    try std.testing.expect(std.mem.startsWith(
        u8,
        report.items,
        "error: src/process_image.ts:8: [render] .process_image",
    ));
}

test "scan: a worker's timeout is read, once, and only after [worker]" {
    {
        var result = try test_scan(
            \\// [worker] .process_image
            \\// timeout 2m
            \\export async function process_image() {}
            \\
            \\// [worker] .charge_payment
            \\export async function charge_payment() {}
        );
        defer free_test_scan(&result.annotations);

        try std.testing.expectEqual(@as(u32, 0), result.errors);
        try std.testing.expectEqual(@as(usize, 2), result.annotations.items.len);
        const timed = result.annotations.items[0];
        try std.testing.expectEqual(@as(?u32, 120_000), timed.timeout_ms);
        try std.testing.expectEqual(@as(u32, 120_000), scanner.worker_timeout_ms(timed));
        // None declared: the default, not the previous worker's.
        const plain = result.annotations.items[1];
        try std.testing.expectEqual(@as(?u32, null), plain.timeout_ms);
        try std.testing.expectEqual(
            @as(u32, protocol.worker_timeout_default_ms),
            scanner.worker_timeout_ms(plain),
        );
    }
    const refused = [_][]const u8{
        "// [worker] .a\n// timeout 2h\nexport async function a() {}\n",
        "// [worker] .a\n// timeout 0s\nexport async function a() {}\n",
        "// [worker] .a\n// timeout 11m\nexport async function a() {}\n",
        "// [worker] .a\n// timeout 30\nexport async function a() {}\n",
        "// [worker] .a\n// timeout 1m\n// timeout 2m\nexport async function a() {}\n",
        "// [handle] .a\n// timeout 1m\nexport function handle() {}\n",
        "// [route] .a\n// match GET /a\n// timeout 1m\nexport function route() {}\n",
    };
    for (refused) |content| {
        var result = try test_scan(content);
        defer free_test_scan(&result.annotations);

        try std.testing.expectEqual(@as(u32, 1), result.errors);
    }
}

test "emit_worker_timeouts_section: every worker's timeout, the default written out" {
    const timed: Annotation = .{
        .phase = .worker,
        .operation = "process_image",
        .file = "t.ts",
        .line = 1,
        .has_body = true,
        .timeout_ms = 120_000,
    };
    const annotations = [_]Annotation{
        timed,
        test_annotation(.execute, "process_image"),
        test_annotation(.worker, "charge_payment"),
        test_annotation(.execute, "create_item"),
    };
    var buf: [2048]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    // A value no operation has: null, as in the prefetch table.
    try emit_worker_timeouts_section(stream.writer(), &annotations, &.{
        .{ .name = "root", .value = 0, .mutation = false },
        .{ .name = "create_item", .value = 1 },
        .{ .name = "charge_payment", .value = 2, .worker = true },
        .{ .name = "process_image", .value = 4, .worker = true },
    });
    try std.testing.expectEqualStrings(
        \\/// Each worker's timeout in milliseconds: how long the server waits
        \\/// for a run of it to answer. Its `// timeout` directive's, or the
        \\/// default for a worker that declares none. Indexed by operation
        \\/// value. Null: not a worker.
        \\pub const worker_timeouts_ms = [5]?u32{
        \\    null, // not a worker: .root
        \\    null, // not a worker: .create_item
        \\    30000, // .charge_payment (the default)
        \\    null, // unused value 3
        \\    120000, // .process_image
        \\};
        \\
    , stream.getWritten());

    // And each worker's manifest entry says the same.
    stream.reset();
    try emit_manifest_worker(stream.writer(), timed);
    try std.testing.expectEqualStrings(", \"timeout_ms\": 120000", stream.getWritten());
    stream.reset();
    try emit_manifest_worker(stream.writer(), test_annotation(.worker, "charge_payment"));
    try std.testing.expectEqualStrings(", \"timeout_ms\": 30000", stream.getWritten());
}

// --- A cron: `// [cron] .name` and `// every 1m` ---

test "every directive: seconds, minutes and hours, both ends of the range" {
    const accepted = [_]struct { line: []const u8, every_ms: u32 }{
        .{ .line = "// every 1s", .every_ms = protocol.cron_interval_min_ms },
        .{ .line = "// every 30s", .every_ms = 30_000 },
        .{ .line = "  //   every 5m  ", .every_ms = 300_000 },
        .{ .line = "// every 1h", .every_ms = 3_600_000 },
        .{ .line = "// every 24h", .every_ms = protocol.cron_interval_max_ms },
        .{ .line = "// every 1440m", .every_ms = protocol.cron_interval_max_ms },
        .{ .line = "// every 86400s", .every_ms = protocol.cron_interval_max_ms },
        .{ .line = "// every 1m\r", .every_ms = 60_000 },
    };
    for (accepted) |case| {
        for ([_]bool{ true, false }) |strict| {
            const directive = parse_every_directive(case.line, "//", strict).?;
            try std.testing.expectEqual(case.every_ms, try directive.every_ms);
        }
    }

    // Not a directive anywhere: another word, or not a comment.
    for ([_]bool{ true, false }) |strict| {
        try std.testing.expect(parse_every_directive("// everything runs", "//", strict) == null);
        try std.testing.expect(parse_every_directive("// every_ms 5", "//", strict) == null);
        try std.testing.expect(parse_every_directive("// runs every 1m", "//", strict) == null);
        try std.testing.expect(parse_every_directive("every 1m", "//", strict) == null);
    }
    // After another annotation, a sentence that begins with "every" is
    // a comment; after a [cron] it is the directive, and refused.
    try std.testing.expect(parse_every_directive("// every item is read", "//", false) == null);
    try std.testing.expect(parse_every_directive("// every", "//", false) == null);
    const sentence = parse_every_directive("// every item is read", "//", true).?;
    try std.testing.expectError(error.NotADuration, sentence.every_ms);
    // Any language's comment.
    const hash = parse_every_directive("# every 2m", "#", true).?;
    try std.testing.expectEqual(@as(u32, 120_000), try hash.every_ms);
}

test "every directive: what is not an interval, and why" {
    const refused = [_]struct { line: []const u8, err: scanner.EveryError }{
        .{ .line = "// every", .err = error.NotADuration },
        .{ .line = "// every 30", .err = error.NotADuration },
        .{ .line = "// every 2 m", .err = error.NotADuration },
        .{ .line = "// every 1.5m", .err = error.NotADuration },
        .{ .line = "// every m", .err = error.NotADuration },
        .{ .line = "// every -5s", .err = error.NotADuration },
        .{ .line = "// every 1h30m", .err = error.NotADuration },
        .{ .line = "// every: 2m", .err = error.NotADuration },
        .{ .line = "// every 500ms", .err = error.Unit },
        .{ .line = "// every 2d", .err = error.Unit },
        .{ .line = "// every 2M", .err = error.Unit },
        .{ .line = "// every 2min", .err = error.Unit },
        .{ .line = "// every 0s", .err = error.Zero },
        .{ .line = "// every 0h", .err = error.Zero },
        .{ .line = "// every 25h", .err = error.OverMax },
        .{ .line = "// every 1441m", .err = error.OverMax },
        .{ .line = "// every 86401s", .err = error.OverMax },
        .{ .line = "// every 99999999999999999999999h", .err = error.OverMax },
    };
    for (refused) |case| {
        const directive = parse_every_directive(case.line, "//", true).?;
        try std.testing.expectError(case.err, directive.every_ms);
    }
}

fn test_every_take(
    report: *std.ArrayList(u8),
    phase: Phase,
    line: []const u8,
    pending: *PendingEvery,
) !u32 {
    report.clearRetainingCapacity();
    return every_directive_take(
        report.writer(),
        "src/purge.ts",
        5,
        phase,
        "purge",
        parse_every_directive(line, "//", phase == .cron).?,
        pending,
    );
}

test "every directive: the build's errors say what is wrong and what is accepted" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    const examples = "`// every 30s`, `// every 5m`, `// every 1h`\n";
    const cases = [_]struct { line: []const u8, said: []const u8 }{
        .{
            .line = "// every 2 m",
            .said = "error: src/purge.ts:5: [cron] .purge every `2 m` is not a duration. " ++
                "Write a whole number and its unit with no space between them, from 1s to " ++
                "24h: " ++ examples,
        },
        .{
            .line = "// every 2d",
            .said = "error: src/purge.ts:5: [cron] .purge every `2d` has a unit that is not " ++
                "s (seconds), m (minutes) or h (hours). An interval is from 1s to 24h: " ++
                examples,
        },
        .{
            .line = "// every 0s",
            .said = "error: src/purge.ts:5: [cron] .purge every `0s` is zero. An interval " ++
                "is from 1s to 24h\n",
        },
        .{
            .line = "// every 48h",
            .said = "error: src/purge.ts:5: [cron] .purge every `48h` is over the most a cron " ++
                "may have, 24 hours. The schedule is not kept across a restart: work due at " ++
                "a time of day belongs in a table with a time column, read by a cron that " ++
                "runs more often\n",
        },
    };
    for (cases) |case| {
        var pending: PendingEvery = .{};
        try std.testing.expectEqual(
            @as(u32, 1),
            try test_every_take(&report, .cron, case.line, &pending),
        );
        try std.testing.expectEqualStrings(case.said, report.items);
        // Seen, so that the cron is not also said to have none.
        try std.testing.expect(pending.seen);
        try std.testing.expect(pending.every_ms == null);
    }

    // Given twice: the second is refused, and the first is kept.
    var pending: PendingEvery = .{};
    const first = try test_every_take(&report, .cron, "// every 1m", &pending);
    try std.testing.expectEqual(@as(u32, 0), first);
    try std.testing.expectEqualStrings("", report.items);
    try std.testing.expectEqual(@as(?u32, 60_000), pending.every_ms);
    const second = try test_every_take(&report, .cron, "// every 5m", &pending);
    try std.testing.expectEqual(@as(u32, 1), second);
    try std.testing.expectEqualStrings(
        "error: src/purge.ts:5: [cron] .purge has a second `every`. A cron has one\n",
        report.items,
    );
    try std.testing.expectEqual(@as(?u32, 60_000), pending.every_ms);

    // After any other annotation: refused, saying what a cron is.
    for ([_]Phase{ .translate, .prefetch, .execute, .render, .worker }) |phase| {
        pending = .{};
        const errors = try test_every_take(&report, phase, "// every 1m", &pending);
        try std.testing.expectEqual(@as(u32, 1), errors);
        try std.testing.expect(std.mem.endsWith(u8, report.items, ".purge cannot have an " ++
            "`every`: only a [cron] can. A cron is `// [cron] .name` and `// every 1m`, above " ++
            "the operation's [prefetch] and [handle]\n"));
        try std.testing.expect(!pending.seen);
    }
    const last = "error: src/purge.ts:5: [worker] .purge";
    try std.testing.expect(std.mem.startsWith(u8, report.items, last));
}

const TestScan = struct { annotations: std.ArrayList(Annotation), errors: u32 };

fn test_scan_ts(content: []const u8) !TestScan {
    var annotations = std.ArrayList(Annotation).init(std.testing.allocator);
    const allocator = std.testing.allocator;
    const errors = try scan_file_content(allocator, content, "//", "t.ts", &annotations);
    return .{ .annotations = annotations, .errors = errors };
}

test "scan: a cron's interval is read, and a [cron] annotates no function" {
    {
        var result = try test_scan_ts(
            \\// [cron] .purge
            \\// every 1m
            \\
            \\// [prefetch] .purge
            \\export function prefetch() { return {}; }
            \\
            \\// [handle] .purge
            \\// every item is read here
            \\export function handle() { return "ok"; }
        );
        defer free_test_scan(&result.annotations);

        try std.testing.expectEqual(@as(u32, 0), result.errors);
        try std.testing.expectEqual(@as(usize, 3), result.annotations.items.len);
        const cron = result.annotations.items[0];
        try std.testing.expectEqual(Phase.cron, cron.phase);
        try std.testing.expectEqual(@as(?u32, 60_000), cron.every_ms);
        try std.testing.expect(!cron.has_body);
        // Only the cron has an interval.
        try std.testing.expectEqual(@as(?u32, null), result.annotations.items[1].every_ms);
        try std.testing.expectEqual(@as(?u32, null), result.annotations.items[2].every_ms);
    }
    const refused = [_][]const u8{
        // No `every`.
        "// [cron] .a\n// [prefetch] .a\nexport function prefetch() {}\n",
        // A refused `every`, and a second one.
        "// [cron] .a\n// every 2d\n// [prefetch] .a\nexport function prefetch() {}\n",
        "// [cron] .a\n// every 1m\n// every 2m\n// [prefetch] .a\nexport function prefetch() {}\n",
        // An `every` on another phase.
        "// [handle] .a\n// every 1m\nexport function handle() {}\n",
        "// [worker] .a\n// every 1m\nexport async function a() {}\n",
        // A [cron] followed by code, by a comment, by the end of the file.
        "// [cron] .a\n// every 1m\nexport function a() {}\n",
        "// [cron] .a\n// every 1m\n// what follows\n\n",
        "// [cron] .a\n// every 1m\n",
    };
    for (refused) |content| {
        var result = try test_scan_ts(content);
        defer free_test_scan(&result.annotations);

        try std.testing.expectEqual(@as(u32, 1), result.errors);
    }
}

fn test_cron(operation: []const u8, file: []const u8) Annotation {
    return .{
        .phase = .cron,
        .operation = operation,
        .file = file,
        .line = 1,
        .has_body = false,
        .every_ms = 60_000,
    };
}

fn test_phase(phase: Phase, operation: []const u8, file: []const u8, line: u32) Annotation {
    return .{
        .phase = phase,
        .operation = operation,
        .file = file,
        .line = line,
        .has_body = true,
    };
}

test "cron_check: a prefetch and a handle in its file, in TypeScript, at most crons_max" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    // What a cron is.
    try std.testing.expectEqual(@as(u32, 0), try cron_check(report.writer(), &.{
        test_cron("purge", "src/purge.ts"),
        test_phase(.prefetch, "purge", "src/purge.ts", 4),
        test_phase(.execute, "purge", "src/purge.ts", 9),
    }));
    try std.testing.expectEqualStrings("", report.items);

    const cases = [_]struct { annotations: []const Annotation, said: []const u8 }{
        .{
            .annotations = &.{
                test_cron("purge", "src/purge.ts"),
                test_phase(.prefetch, "purge", "src/purge.ts", 4),
            },
            .said = "error: src/purge.ts:1: cron .purge missing [handle] phase: a cron has a " ++
                "[prefetch] and a [handle]\n",
        },
        .{
            .annotations = &.{
                test_cron("purge", "src/purge.ts"),
                test_phase(.execute, "purge", "src/purge.ts", 9),
            },
            .said = "error: src/purge.ts:1: cron .purge missing [prefetch] phase: a cron has a " ++
                "[prefetch] and a [handle]\n",
        },
        .{
            .annotations = &.{
                test_cron("purge", "src/purge.ts"),
                test_phase(.prefetch, "purge", "src/purge.ts", 4),
                test_phase(.execute, "purge", "src/purge.ts", 9),
                test_phase(.render, "purge", "src/purge.ts", 14),
            },
            .said = "error: src/purge.ts:14: .purge is a cron: it cannot have a [render]. A " ++
                "cron has no request and no page: it has a [prefetch] and a [handle]\n",
        },
        .{
            .annotations = &.{
                test_cron("purge", "src/purge.ts"),
                test_phase(.translate, "purge", "src/purge.ts", 3),
                test_phase(.prefetch, "purge", "src/purge.ts", 4),
                test_phase(.execute, "purge", "src/purge.ts", 9),
            },
            .said = "error: src/purge.ts:3: .purge is a cron: it cannot have a [route]. A " ++
                "cron has no request and no page: it has a [prefetch] and a [handle]\n",
        },
        .{
            .annotations = &.{
                test_cron("purge", "src/purge.ts"),
                test_phase(.prefetch, "purge", "src/purge.ts", 4),
                test_phase(.execute, "purge", "src/purge.ts", 9),
                test_phase(.worker, "purge", "src/purge.ts", 12),
            },
            .said = "error: src/purge.ts:12: .purge is a cron: it cannot have a [worker]. A " ++
                "cron has no request and no page: it has a [prefetch] and a [handle]\n",
        },
        .{
            .annotations = &.{
                test_cron("purge", "src/purge.ts"),
                test_phase(.prefetch, "purge", "src/purge.ts", 4),
                test_phase(.execute, "purge", "src/other.ts", 9),
            },
            .said = "error: src/other.ts:9: [handle] .purge is not in the file of its [cron], " ++
                "src/purge.ts: a cron and its phases are written in one file\n",
        },
        .{
            .annotations = &.{
                test_cron("purge", "handlers/purge.zig"),
                test_phase(.prefetch, "purge", "handlers/purge.zig", 4),
                test_phase(.execute, "purge", "handlers/purge.zig", 9),
            },
            .said = "error: handlers/purge.zig:1: [cron] .purge is in a Zig handler: crons " ++
                "are written in TypeScript for now\n",
        },
    };
    for (cases) |case| {
        report.clearRetainingCapacity();
        try std.testing.expectEqual(@as(u32, 1), try cron_check(report.writer(), case.annotations));
        try std.testing.expectEqualStrings(case.said, report.items);
    }

    // At most crons_max: one more is refused, once, for the project.
    const names = [_][]const u8{
        "c0", "c1",  "c2",  "c3",  "c4",  "c5",  "c6",  "c7",  "c8",
        "c9", "c10", "c11", "c12", "c13", "c14", "c15", "c16",
    };
    comptime assert(names.len == protocol.crons_max + 1);
    var annotations: [names.len * 3]Annotation = undefined;
    for (names, 0..) |name, index| {
        annotations[index * 3 + 0] = test_cron(name, "src/c.ts");
        annotations[index * 3 + 1] = test_phase(.prefetch, name, "src/c.ts", 2);
        annotations[index * 3 + 2] = test_phase(.execute, name, "src/c.ts", 3);
    }
    report.clearRetainingCapacity();
    const most = annotations[0 .. protocol.crons_max * 3];
    try std.testing.expectEqual(@as(u32, 0), try cron_check(report.writer(), most));
    try std.testing.expectEqual(@as(u32, 1), try cron_check(report.writer(), &annotations));
    const said = "error: 17 crons: a project may have at most 16 crons. The server runs one " ++
        "at a time, and the last of 16 due together waits for the other 15; one cron can " ++
        "serve several kinds of work (each its own query for what is due)\n";
    try std.testing.expectEqualStrings(said, report.items);
}

test "worker_check: a handle, and no route, prefetch or render" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    const worker = test_phase(.worker, "send_email", "src/email.ts", 2);
    const handle = test_phase(.execute, "send_email", "src/email.ts", 9);
    const render = test_phase(.render, "send_email", "src/email.ts", 14);
    const route = test_phase(.translate, "send_email", "src/email.ts", 1);
    const prefetch = test_phase(.prefetch, "send_email", "src/email.ts", 5);
    // What a worker is; a request beside it is not the worker's.
    try std.testing.expectEqual(@as(u32, 0), try worker_check(report.writer(), &.{
        worker,
        handle,
        test_phase(.translate, "create_item", "src/item.ts", 1),
        test_phase(.render, "create_item", "src/item.ts", 20),
    }));
    try std.testing.expectEqualStrings("", report.items);

    const cases = [_]struct { annotations: []const Annotation, said: []const u8 }{
        .{
            .annotations = &.{worker},
            .said = "error: src/email.ts:2: worker .send_email missing [handle] phase: a " ++
                "worker's [handle] commits what the worker returned\n",
        },
        .{
            .annotations = &.{ worker, handle, render },
            .said = "error: src/email.ts:14: .send_email is a worker: it cannot have a " ++
                "[render]. Its completion has no browser to answer: pages update because " ++
                "its writes committed\n",
        },
        .{
            .annotations = &.{ worker, handle, route },
            .said = "error: src/email.ts:1: .send_email is a worker: it cannot have a " ++
                "[route]. Its [handle] completes the worker, given its result, and no " ++
                "request runs it\n",
        },
        .{
            .annotations = &.{ worker, handle, prefetch },
            .said = "error: src/email.ts:5: .send_email is a worker: it cannot have a " ++
                "[prefetch]. Its [handle] completes the worker, given its result, and no " ++
                "request runs it\n",
        },
    };
    for (cases) |case| {
        report.clearRetainingCapacity();
        const errors = try worker_check(report.writer(), case.annotations);
        try std.testing.expectEqual(@as(u32, 1), errors);
        try std.testing.expectEqualStrings(case.said, report.items);
    }

    // A [worker] on a cron is reported once, by `cron_check`.
    report.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u32, 0), try worker_check(report.writer(), &.{
        test_cron("purge", "src/purge.ts"),
        test_phase(.prefetch, "purge", "src/purge.ts", 4),
        test_phase(.execute, "purge", "src/purge.ts", 9),
        test_phase(.worker, "purge", "src/purge.ts", 12),
    }));
    try std.testing.expectEqualStrings("", report.items);
}

fn test_query(sql: []const u8, params: anytype) PrefetchQuery {
    return .{ .sql = sql, .mode = .query_all, .params = params, .key = "rows" };
}

fn test_cron_prefetch(report: *std.ArrayList(u8), annotations: []const Annotation) !u32 {
    report.clearRetainingCapacity();
    return cron_prefetch_check(report.writer(), annotations);
}

test "cron_prefetch_check: a cron's queries take msg.now as it is, or a number" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    // The scanner's parameter type, which it does not name publicly.
    const ParamSpec = @typeInfo(@FieldType(PrefetchQuery, "params")).pointer.child;
    const now_param = [_]ParamSpec{.{ .source = .now, .field = "", .int_val = 0 }};
    const literal_param = [_]ParamSpec{.{ .source = .literal_int, .field = "", .int_val = 16 }};
    const id_param = [_]ParamSpec{.{ .source = .id, .field = "", .int_val = 0 }};
    const field_param = [_]ParamSpec{.{ .source = .body_field, .field = "since", .int_val = 0 }};
    // A cron's run has no browser: nobody to name.
    const visitor_param = [_]ParamSpec{.{ .source = .visitor, .field = "", .int_val = 0 }};
    const user_param = [_]ParamSpec{.{ .source = .user, .field = "", .int_val = 0 }};
    const runnable = [_]PrefetchQuery{
        test_query("SELECT id FROM t WHERE at < ?1", &now_param),
        test_query("SELECT id FROM t LIMIT ?1", &literal_param),
        test_query("SELECT 1 AS one", &.{}),
    };

    var prefetch = test_phase(.prefetch, "purge", "src/purge.ts", 4);
    prefetch.prefetch_queries = &runnable;
    const cron = test_cron("purge", "src/purge.ts");
    try std.testing.expectEqual(@as(u32, 0), try test_cron_prefetch(&report, &.{ cron, prefetch }));
    try std.testing.expectEqualStrings("", report.items);

    const said = "error: src/purge.ts:4: [prefetch] .purge is a cron's: the server runs it " ++
        "with no request, so each query's parameters must be exactly `msg.now` or a number. " ++
        "Do any arithmetic in SQL: `WHERE created_at < ? - 86400000`, given `msg.now`\n";
    for ([_][]const ParamSpec{ &id_param, &field_param, &visitor_param, &user_param }) |params| {
        const refused = [_]PrefetchQuery{
            runnable[0],
            test_query("SELECT x FROM t WHERE x = ?1", params),
        };
        prefetch.prefetch_queries = &refused;
        report.clearRetainingCapacity();
        const errors = try test_cron_prefetch(&report, &.{ cron, prefetch });
        try std.testing.expectEqual(@as(u32, 1), errors);
        try std.testing.expectEqualStrings(said, report.items);
    }
    // Queries the build could not read (arithmetic on `msg.now`, a
    // computed SQL string): the sidecar would run the prefetch, and a
    // cron's is the server's.
    prefetch.prefetch_queries = &.{};
    prefetch.two_trips = .sql_built;
    report.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u32, 1), try test_cron_prefetch(&report, &.{ cron, prefetch }));
    try std.testing.expectEqualStrings(said, report.items);

    // The same prefetch of an operation that is not a cron: not checked.
    report.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u32, 0), try test_cron_prefetch(&report, &.{prefetch}));
}

test "emit_cron_intervals_section: every cron's interval, null for the rest" {
    var minute = test_cron("purge", "src/purge.ts");
    minute.every_ms = 60_000;
    var second = test_cron("tick", "src/tick.ts");
    second.every_ms = 1_000;
    const annotations = [_]Annotation{
        minute,
        test_annotation(.execute, "purge"),
        second,
        test_annotation(.execute, "create_item"),
    };
    var buf: [2048]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    try emit_cron_intervals_section(stream.writer(), &annotations, &.{
        .{ .name = "root", .value = 0, .mutation = false },
        .{ .name = "create_item", .value = 1 },
        .{ .name = "purge", .value = 2 },
        .{ .name = "tick", .value = 4 },
    });
    try std.testing.expectEqualStrings(
        \\/// Each cron's interval in milliseconds: its `// every` directive's,
        \\/// from the end of one run to the start of the next. Indexed by
        \\/// operation value. Null: not a cron.
        \\pub const cron_intervals_ms = [5]?u32{
        \\    null, // not a cron: .root
        \\    null, // not a cron: .create_item
        \\    60000, // .purge
        \\    null, // unused value 3
        \\    1000, // .tick
        \\};
        \\
    , stream.getWritten());

    // And the cron's manifest entry says the same.
    stream.reset();
    try emit_manifest_cron(stream.writer(), minute);
    try std.testing.expectEqualStrings(", \"every_ms\": 60000", stream.getWritten());
}

// --- A live page: `// live` in a [route]'s block ---

test "live directive: the word alone; after a [route] any `live` comment is one" {
    // After a [route] (strict).
    for ([_][]const u8{ "// live", "  //   live  ", "// live\r" }) |line| {
        const directive = parse_live_directive(line, "//", true).?;
        try std.testing.expectEqualStrings("", directive.text);
    }
    try std.testing.expectEqualStrings("5s", parse_live_directive("// live 5s", "//", true).?.text);
    try std.testing.expectEqualStrings(
        "updates here",
        parse_live_directive("// live updates here", "//", true).?.text,
    );
    // Another word, or no comment: not a directive anywhere.
    for ([_][]const u8{ "// lively", "// live_count", "// alive", "live", "# live" }) |line| {
        try std.testing.expect(parse_live_directive(line, "//", true) == null);
        try std.testing.expect(parse_live_directive(line, "//", false) == null);
    }
    // After any other annotation, a sentence is a comment.
    try std.testing.expect(parse_live_directive("// live data is read", "//", false) == null);
    try std.testing.expectEqualStrings("", parse_live_directive("// live", "//", false).?.text);
}

/// A TypeScript file and a Zig file: the two language adapters.
const test_live_paths = [_][]const u8{ "t.ts", "test.zig" };

fn test_scan_path(content: []const u8, path: []const u8) !TestScan {
    var annotations = std.ArrayList(Annotation).init(std.testing.allocator);
    const errors = try scan_file_content(std.testing.allocator, content, "//", path, &annotations);
    return .{ .annotations = annotations, .errors = errors };
}

test "scan: a route's `// live` is read, once, alone, in both languages" {
    const live_route =
        \\// [route] .order_status
        \\// match GET /orders/:id
        \\// live
        \\export function route() {}
        \\
        \\// [route] .get_product
        \\// match GET /products/:id
        \\export function route() {}
    ;
    // `// live` before `// match` is the same.
    const live_first =
        \\// [route] .order_status
        \\// live
        \\// match GET /orders/:id
        \\pub fn route() void {}
    ;
    for (test_live_paths) |path| {
        var result = try test_scan_path(live_route, path);
        defer free_test_scan(&result.annotations);

        try std.testing.expectEqual(@as(u32, 0), result.errors);
        try std.testing.expectEqual(@as(usize, 2), result.annotations.items.len);
        try std.testing.expect(result.annotations.items[0].live);
        // Not the previous route's.
        try std.testing.expect(!result.annotations.items[1].live);
    }
    {
        var result = try test_scan(live_first);
        defer free_test_scan(&result.annotations);

        try std.testing.expectEqual(@as(u32, 0), result.errors);
        try std.testing.expect(result.annotations.items[0].live);
        try std.testing.expect(result.annotations.items[0].route_match != null);
    }
    {
        // A sentence that begins with "live" after another phase.
        var result = try test_scan_ts("// [render] .a\n// live data is read\n" ++
            "// [render] .b\nexport function render() {}\n");
        defer free_test_scan(&result.annotations);

        try std.testing.expectEqual(@as(u32, 0), result.errors);
    }
    const refused = [_][]const u8{
        // Twice; with text after it.
        "// [route] .a\n// match GET /a\n// live\n// live\nexport function route() {}\n",
        "// [route] .a\n// match GET /a\n// live 5s\nexport function route() {}\n",
        "// [route] .a\n// match GET /a\n// live updates\nexport function route() {}\n",
        // On another phase.
        "// [handle] .a\n// live\nexport function handle() {}\n",
        "// [render] .a\n// live\nexport function render() {}\n",
        "// [prefetch] .a\n// live\nexport function prefetch() {}\n",
        "// [worker] .a\n// live\nexport async function a() {}\n",
        "// [cron] .a\n// every 1m\n// live\n// [prefetch] .a\nexport function prefetch() {}\n",
    };
    for (refused) |content| {
        for (test_live_paths) |path| {
            var result = try test_scan_path(content, path);
            defer free_test_scan(&result.annotations);

            try std.testing.expectEqual(@as(u32, 1), result.errors);
        }
    }
}

fn test_live_route(operation: []const u8, comptime method: ?[]const u8) Annotation {
    var route = test_phase(.translate, operation, "src/a.ts", 3);
    route.live = true;
    if (method) |name| {
        const parsed = parse_match_directive("// match " ++ name ++ " /a", "//").?;
        route.route_match = .{ .method = parsed.method, .pattern = parsed.pattern, .line = 4 };
    }
    return route;
}

test "live_check: a read's GET route with a page, not a worker or a cron" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    // A read: its [handle] has no body, or one that cannot write.
    const read_file =
        \\// [handle] .a
        \\export function handle(ctx: HandleContext): string {
        \\  return "ok";
        \\}
    ;
    const write_file =
        \\// [handle] .a
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  db.execute("UPDATE t SET x = 1");
        \\  return "ok";
        \\}
    ;
    const dispatch_file =
        \\// [handle] .a
        \\export function handle(ctx: HandleContext): string {
        \\  worker.charge(ctx.id, {});
        \\  return "ok";
        \\}
    ;
    const read = [_]FileRecord{.{ .path = "src/h.ts", .content = read_file }};
    const write = [_]FileRecord{.{ .path = "src/h.ts", .content = write_file }};
    const dispatch = [_]FileRecord{.{ .path = "src/h.ts", .content = dispatch_file }};
    const handle = test_phase(.execute, "a", "src/h.ts", 1);
    var handle_bodyless = handle;
    handle_bodyless.has_body = false;
    const render = test_phase(.render, "a", "src/a.ts", 20);
    const get = test_live_route("a", "GET");

    for ([_]Annotation{ handle, handle_bodyless }) |the_handle| {
        report.clearRetainingCapacity();
        const annotations = [_]Annotation{ get, the_handle, render };
        const errors = try live_check(report.writer(), &annotations, &read);
        try std.testing.expectEqual(@as(u32, 0), errors);
        try std.testing.expectEqualStrings("", report.items);
    }
    // A route that is not live is not checked.
    var post_not_live = test_live_route("a", "POST");
    post_not_live.live = false;
    const errors = try live_check(report.writer(), &.{post_not_live}, &.{});
    try std.testing.expectEqual(@as(u32, 0), errors);

    const prefix = "error: src/a.ts:3: [route] .a is live and ";
    const cases = [_]struct {
        annotations: []const Annotation,
        files: []const FileRecord,
        said: []const u8,
    }{
        .{
            .annotations = &.{ test_live_route("a", "POST"), handle, render },
            .files = &read,
            .said = "does not match a GET: a stream is opened by a GET, and sent again as one",
        },
        .{
            .annotations = &.{ test_live_route("a", null), handle, render },
            .files = &read,
            .said = "has no `// match`: the server must know from its route table that the " ++
                "request is a GET",
        },
        .{
            .annotations = &.{ get, handle },
            .files = &read,
            .said = "has no [render]: what is sent again is the page",
        },
        .{
            .annotations = &.{ get, handle, render },
            .files = &write,
            .said = "is not a read: its [handle] may write or dispatch a worker, and a page " ++
                "sent again runs it again",
        },
        .{
            .annotations = &.{ get, handle, render },
            .files = &dispatch,
            .said = "is not a read: its [handle] may write or dispatch a worker, and a page " ++
                "sent again runs it again",
        },
        .{
            // No [handle] in the scan: taken to write, as the registry
            // takes it.
            .annotations = &.{ get, render },
            .files = &read,
            .said = "is not a read: its [handle] may write or dispatch a worker, and a page " ++
                "sent again runs it again",
        },
        .{
            .annotations = &.{ get, test_phase(.worker, "a", "src/a.ts", 9), handle, render },
            .files = &read,
            .said = "is a worker: its completion is not a page a browser holds open",
        },
        .{
            .annotations = &.{ get, test_cron("a", "src/a.ts"), handle },
            .files = &read,
            .said = "is a cron: it has no request and no page",
        },
    };
    for (cases) |case| {
        report.clearRetainingCapacity();
        try std.testing.expectEqual(@as(u32, 1), try live_check(
            report.writer(),
            case.annotations,
            case.files,
        ));
        try std.testing.expectStringStartsWith(report.items, prefix);
        try std.testing.expectStringEndsWith(report.items, "\n");
        const said = report.items[prefix.len .. report.items.len - 1];
        try std.testing.expectEqualStrings(case.said, said);
    }
}

test "emit_live_section: true for a live operation, false for the rest" {
    var live = test_annotation(.translate, "order_status");
    live.live = true;
    const annotations = [_]Annotation{
        live,
        test_annotation(.translate, "create_item"),
        test_annotation(.worker, "charge_payment"),
    };
    var buf: [2048]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    try emit_live_section(stream.writer(), &annotations, &.{
        .{ .name = "root", .value = 0, .mutation = false },
        .{ .name = "create_item", .value = 1 },
        .{ .name = "charge_payment", .value = 2, .worker = true },
        .{ .name = "order_status", .value = 4, .mutation = false },
    });
    try std.testing.expectEqualStrings(
        \\/// Whether each operation is live: its `[route]` has `// live`, and a
        \\/// page of it that a browser holds open is sent again when a table
        \\/// it read is written. Indexed by operation value.
        \\pub const live_operations = [5]bool{
        \\    false, // .root
        \\    false, // .create_item
        \\    false, // .charge_payment
        \\    false, // unused value 3
        \\    true, // .order_status
        \\};
        \\
    , stream.getWritten());
}

test "emit_prefetch_keys_section: each operation's keys in order, empty for the rest" {
    var dashboard = test_annotation(.prefetch, "dashboard");
    dashboard.prefetch_keys = &.{
        .{ .key = "products", .mode = .query_all },
        .{ .key = "order", .mode = .query },
    };
    var item = test_annotation(.prefetch, "create_item");
    item.prefetch_keys = &.{.{ .key = "existing", .mode = .query }};
    const annotations = [_]Annotation{
        dashboard,
        item,
        test_annotation(.translate, "dashboard"),
        test_annotation(.worker, "charge_payment"),
    };
    var buf: [2048]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    try emit_prefetch_keys_section(stream.writer(), &annotations, &.{
        .{ .name = "root", .value = 0, .mutation = false },
        .{ .name = "create_item", .value = 1 },
        .{ .name = "charge_payment", .value = 2, .worker = true },
        .{ .name = "dashboard", .value = 4, .mutation = false },
    });
    try std.testing.expectEqualStrings(
        \\/// The names each operation's prefetch returns its queries under, in
        \\/// the order it makes them: the names its handlers give the row sets
        \\/// of a CALL. Indexed by operation value.
        \\pub const prefetch_keys = [5][]const []const u8{
        \\    &.{}, // .root
        \\    &.{"existing"}, // .create_item
        \\    &.{}, // .charge_payment
        \\    &.{}, // unused value 3
        \\    &.{ "products", "order" }, // .dashboard
        \\};
        \\
    , stream.getWritten());
}

test "sql_names_reserved: a word that begins with the framework's prefix, outside a string" {
    const names_reserved = scanner.sql_names_reserved;
    try std.testing.expect(names_reserved("SELECT marker_op FROM tiger_web_log"));
    try std.testing.expect(names_reserved("UPDATE TIGER_WEB_LOG SET marker_op = 1"));
    try std.testing.expect(names_reserved("DELETE FROM \"tiger_web_other\""));
    try std.testing.expect(names_reserved("SELECT * FROM main.tiger_web_log"));
    // Not a name: a value, and a word that only holds the prefix.
    try std.testing.expect(!names_reserved("SELECT id FROM shops WHERE name = 'tiger_web_shop'"));
    try std.testing.expect(!names_reserved("SELECT id FROM my_tiger_web_log"));
    try std.testing.expect(!names_reserved("SELECT 'it''s', name FROM tiger_web"));
    try std.testing.expect(names_reserved("SELECT 'it''s' FROM tiger_web_log"));
}

// --- The function under an annotation: `function_bind` ---

const TestDeclared = struct { line: []const u8, name: []const u8, exported: bool };

fn test_function_declared(adapter: @TypeOf(ts_adapter), cases: []const TestDeclared) !void {
    for (cases) |expected| {
        const declared = try function_declared(expected.line, adapter);
        try std.testing.expectEqualStrings(expected.name, declared.name);
        try std.testing.expectEqual(expected.exported, declared.exported);
    }
}

test "function_declared: a TypeScript function, named on its line, exported or not" {
    try test_function_declared(ts_adapter, &.{
        .{ .line = "export function save(ctx): string {", .name = "save", .exported = true },
        .{ .line = "export function page<T>(ctx: T) {", .name = "page", .exported = true },
        .{ .line = "export async function deliver(input) {", .name = "deliver", .exported = true },
        .{ .line = "export const accept = (req) => {", .name = "accept", .exported = true },
        .{ .line = "export const reads: Prefetch = (m) => ({", .name = "reads", .exported = true },
        .{ .line = "  export\tfunction  spaced (req) {", .name = "spaced", .exported = true },
        .{ .line = "export function $dollar_1(", .name = "$dollar_1", .exported = true },
        // A constant that is not a function: the build names it, and
        // the sidecar refuses it when it loads the handlers.
        .{ .line = "export const handle = 5;", .name = "handle", .exported = true },
        .{ .line = "function save(ctx) {", .name = "save", .exported = false },
        .{ .line = "async function deliver() {", .name = "deliver", .exported = false },
        .{ .line = "const accept = (req) => {", .name = "accept", .exported = false },
    });
    for ([_][]const u8{
        "",
        "export default function (req) {",
        "export default function save(req) {",
        "export let save = () => {",
        "export var save = () => {",
        "export function* save() {",
        "export function *save() {",
        "export class Save {",
        "export { save };",
        "export function",
        "export function\r",
        "export function save",
        "export function save {",
        "export function 1save() {",
        "export async const save = () => {",
        "export const save;",
        "@decorated export function save() {",
        "/** The handle. */ export function save() {",
        "import { save } from \"./save.ts\";",
        "exportfunction save() {",
        "pub fn save() void {",
    }) |line| {
        try std.testing.expectError(error.NotAFunction, function_declared(line, ts_adapter));
    }
}

test "function_declared: a Zig function is `pub fn name(`" {
    try test_function_declared(zig_adapter, &.{
        .{ .line = "pub fn route(ctx: t.Context) ?t.Message {", .name = "route", .exported = true },
        .{ .line = "pub fn handle(ctx: Context) void {", .name = "handle", .exported = true },
        .{ .line = "fn render(ctx: Context) []const u8 {", .name = "render", .exported = false },
    });
    for ([_][]const u8{
        "pub const handle = other.handle;",
        "pub inline fn handle() void {",
        "export fn handle() void {",
        "pub async fn handle() void {",
        "pub fn",
        "pub fn handle",
        "export function handle() {",
    }) |line| {
        try std.testing.expectError(error.NotAFunction, function_declared(line, zig_adapter));
    }
}

/// `scan_file_content` and then `function_bind` on one file, as `scan`
/// runs them: what `function_bind` reports goes to `report`, and its
/// count is the result's `errors`.
fn test_bind(content: []const u8, path: []const u8, report: *std.ArrayList(u8)) !TestScan {
    var result = try test_scan_path(content, path);
    errdefer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    const files = [_]FileRecord{.{ .path = path, .content = content }};
    result.errors = try function_bind(report.writer(), result.annotations.items, &files);
    return result;
}

const TestBound = struct { phase: Phase, line: u32, function_line: u32, name: []const u8 };

fn test_bound_expect(annotations: []const Annotation, expected: []const TestBound) !void {
    try std.testing.expectEqual(expected.len, annotations.len);
    for (annotations, expected) |ann, bound| {
        try std.testing.expectEqual(bound.phase, ann.phase);
        try std.testing.expectEqual(bound.line, ann.line);
        try std.testing.expectEqual(bound.function_line, ann.function_line);
        try std.testing.expectEqualStrings(bound.name, ann.function_name);
        try std.testing.expectEqual(bound.name.len > 0, ann.has_body);
    }
}

test "function_bind: the name under the annotation, past its directives and blank lines" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    var ts = try test_bind(
        \\// [route] .save_note
        \\// match GET /notes
        \\// query q
        \\
        \\export function accept(req: RouteRequest): RouteResult | null {
        \\  return { id: "", body: {} };
        \\}
        \\
        \\// [prefetch] .save_note
        \\
        \\export const reads = (msg: PrefetchMessage, db: PrefetchDb) => ({});
        \\
        \\// [handle] .save_note
        \\export function save(ctx: HandleContext, db: WriteDb): string {
        \\  return "ok";
        \\}
        \\
        \\// [render] .save_note
        \\export function page(ctx: RenderContext): string {
        \\  return "";
        \\}
        \\
        \\// [worker] .deliver_note
        \\// timeout 2m
        \\
        \\export async function deliver(input: unknown) {
        \\  return input;
        \\}
    , "t.ts", &report);
    defer free_test_scan(&ts.annotations);

    try std.testing.expectEqual(@as(u32, 0), ts.errors);
    try test_bound_expect(ts.annotations.items, &.{
        .{ .phase = .translate, .line = 1, .function_line = 5, .name = "accept" },
        .{ .phase = .prefetch, .line = 9, .function_line = 11, .name = "reads" },
        .{ .phase = .execute, .line = 13, .function_line = 14, .name = "save" },
        .{ .phase = .render, .line = 18, .function_line = 19, .name = "page" },
        .{ .phase = .worker, .line = 23, .function_line = 26, .name = "deliver" },
    });

    // In Zig, and a skipped handle, which binds none.
    var zig = try test_bind(
        \\const t = @import("../prelude.zig");
        \\
        \\// [route] .get_note
        \\// match GET /notes/:id
        \\pub fn route(ctx: t.Context) ?t.Message {
        \\    return null;
        \\}
        \\
        \\// [prefetch] .get_note
        \\
        \\pub fn prefetch(msg: t.Message) t.Prefetch {
        \\    return .{};
        \\}
        \\
        \\// [handle] .get_note
        \\
        \\// [render] .get_note
        \\pub fn render(ctx: t.Context) []const u8 {
        \\    return "";
        \\}
    , "test.zig", &report);
    defer free_test_scan(&zig.annotations);

    try std.testing.expectEqual(@as(u32, 0), zig.errors);
    try test_bound_expect(zig.annotations.items, &.{
        .{ .phase = .translate, .line = 3, .function_line = 5, .name = "route" },
        .{ .phase = .prefetch, .line = 9, .function_line = 11, .name = "prefetch" },
        .{ .phase = .execute, .line = 15, .function_line = 0, .name = "" },
        .{ .phase = .render, .line = 17, .function_line = 18, .name = "render" },
    });
    try std.testing.expectEqualStrings("", report.items);
}

test "function_bind: two operations in one TypeScript file, each phase its own function" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    var result = try test_bind(
        \\// [route] .pair_first
        \\// match POST /pair/first
        \\export function first_accept(req: RouteRequest): RouteResult | null { return null; }
        \\// [prefetch] .pair_first
        \\export function first_reads() { return {}; }
        \\// [handle] .pair_first
        \\export function first_save(): string { return "ok"; }
        \\// [render] .pair_first
        \\export function first_page(): string { return "first"; }
        \\
        \\// [route] .pair_second
        \\// match POST /pair/second
        \\export function second_accept(req: RouteRequest): RouteResult | null { return null; }
        \\// [prefetch] .pair_second
        \\export function second_reads() { return {}; }
        \\// [handle] .pair_second
        \\export function second_save(): string { return "ok"; }
        \\// [render] .pair_second
        \\export function second_page(): string { return "second"; }
    , "t.ts", &report);
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqualStrings("", report.items);
    const expected = [_]struct { operation: []const u8, name: []const u8 }{
        .{ .operation = "pair_first", .name = "first_accept" },
        .{ .operation = "pair_first", .name = "first_reads" },
        .{ .operation = "pair_first", .name = "first_save" },
        .{ .operation = "pair_first", .name = "first_page" },
        .{ .operation = "pair_second", .name = "second_accept" },
        .{ .operation = "pair_second", .name = "second_reads" },
        .{ .operation = "pair_second", .name = "second_save" },
        .{ .operation = "pair_second", .name = "second_page" },
    };
    try std.testing.expectEqual(@as(usize, expected.len), result.annotations.items.len);
    for (result.annotations.items, expected) |ann, bound| {
        try std.testing.expectEqualStrings(bound.operation, ann.operation);
        try std.testing.expectEqualStrings(bound.name, ann.function_name);
    }
}

/// What `function_bind` says of one file, which it refuses once.
fn test_bind_refused(content: []const u8, path: []const u8, expected: []const u8) !void {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    var result = try test_bind(content, path, &report);
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 1), result.errors);
    try std.testing.expectEqualStrings(expected, report.items);
}

test "function_bind: code it cannot name, a function not exported, each says what to write" {
    const unnamed_ts = "error: t.ts:1: [handle] .save_note is above code that is not a " ++
        "function the build can name. Write the function on the first line under the " ++
        "annotation and its directives, as `export function name(`, " ++
        "`export async function name(` or `export const name =`\n";
    try test_bind_refused(
        \\// [handle] .save_note
        \\export default function (ctx: HandleContext): string {
        \\  return "ok";
        \\}
    , "t.ts", unnamed_ts);

    const unnamed_zig = "error: test.zig:1: [route] .get_note is above code that is not a " ++
        "function the build can name. Write the function on the first line under the " ++
        "annotation and its directives, as `pub fn name(`\n";
    try test_bind_refused(
        \\// [route] .get_note
        \\// match GET /notes/:id
        \\pub const route = other.route;
    , "test.zig", unnamed_zig);

    const unexported_ts = "error: t.ts:1: [render] .save_note is above `page`, which is not " ++
        "exported: the build imports the function by its name. Write `export` before it\n";
    try test_bind_refused(
        \\// [render] .save_note
        \\function page(ctx: RenderContext): string {
        \\  return "";
        \\}
    , "t.ts", unexported_ts);

    const unexported_zig = "error: test.zig:1: [handle] .get_note is above `handle`, which " ++
        "is not exported: the build imports the function by its name. Write `pub` before it\n";
    try test_bind_refused(
        \\// [handle] .get_note
        \\fn handle(ctx: Context) void {}
    , "test.zig", unexported_zig);
}

test "function_bind: a skipped handle, then a comment, then code is refused" {
    const refused = "error: t.ts:3: [handle] .save_note is followed by a comment and then " ++
        "code: the build cannot tell whether that code is its function. Write the function " ++
        "directly under the annotation and its directives, or, to skip the handle, write the " ++
        "operation's next annotation under it\n";
    try test_bind_refused(
        \\// [prefetch] .save_note
        \\export function prefetch() { return {}; }
        \\// [handle] .save_note
        \\// saves the note
        \\
        \\export function handle(): string { return "ok"; }
    , "t.ts", refused);

    // Followed by the operation's next annotation, by a comment and
    // then an annotation, or by the end of the file: skipped.
    const render = "// [render] .list_notes\nexport function page() {}\n";
    for ([_][]const u8{
        "// [handle] .list_notes\n" ++ render,
        "// [handle] .list_notes\n// nothing to write\n\n" ++ render,
        "// [handle] .list_notes\n",
        "// [handle] .list_notes\n// nothing to write\n\n",
    }) |content| {
        var report = std.ArrayList(u8).init(std.testing.allocator);
        defer report.deinit();

        var result = try test_bind(content, "t.ts", &report);
        defer free_test_scan(&result.annotations);

        try std.testing.expectEqual(@as(u32, 0), result.errors);
        try std.testing.expectEqualStrings("", report.items);
        const handle = result.annotations.items[0];
        try std.testing.expectEqual(Phase.execute, handle.phase);
        try std.testing.expect(!handle.has_body);
        try std.testing.expectEqualStrings("", handle.function_name);
    }
}

test "duplicate_check: a phase of an operation twice, in one file or in two" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    // One operation's phases in two files, each once.
    try std.testing.expectEqual(@as(u32, 0), try duplicate_check(report.writer(), &.{
        test_phase(.translate, "save_note", "src/a.ts", 1),
        test_phase(.execute, "save_note", "src/b.ts", 4),
        test_phase(.execute, "list_notes", "src/a.ts", 9),
    }));
    try std.testing.expectEqualStrings("", report.items);

    try std.testing.expectEqual(@as(u32, 1), try duplicate_check(report.writer(), &.{
        test_phase(.execute, "save_note", "src/a.ts", 3),
        test_phase(.render, "save_note", "src/a.ts", 9),
        test_phase(.execute, "save_note", "src/a.ts", 14),
    }));
    try std.testing.expectEqualStrings("error: duplicate handler for [handle] .save_note\n" ++
        "  --> src/a.ts:3\n  --> src/a.ts:14\n", report.items);

    report.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u32, 1), try duplicate_check(report.writer(), &.{
        test_phase(.render, "save_note", "src/a.ts", 9),
        test_phase(.render, "save_note", "src/b.ts", 2),
    }));
    try std.testing.expectEqualStrings("error: duplicate handler for [render] .save_note\n" ++
        "  --> src/a.ts:9\n  --> src/b.ts:2\n", report.items);
}

test "native_binding_check: a Zig handler file holds one operation" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    try std.testing.expectEqual(@as(u32, 1), try native_binding_check(report.writer(), &.{
        test_phase(.translate, "get_note", "handlers/notes.zig", 1),
        test_phase(.execute, "get_note", "handlers/notes.zig", 5),
        test_phase(.translate, "list_notes", "handlers/notes.zig", 10),
        test_phase(.execute, "list_notes", "handlers/notes.zig", 14),
        test_phase(.translate, "save_note", "handlers/save_note.zig", 1),
        test_phase(.execute, "save_note", "handlers/save_note.zig", 5),
        // A TypeScript file may hold two.
        test_phase(.translate, "pair_first", "src/pair.ts", 1),
        test_phase(.translate, "pair_second", "src/pair.ts", 9),
    }));
    try std.testing.expectEqualStrings("error: handlers/notes.zig:10: [route] .list_notes " ++
        "shares handlers/notes.zig with .get_note: a Zig handler file holds one operation, " ++
        "because its phases are called by their names in that file. Move .list_notes to a " ++
        "file of its own\n", report.items);
}

test "emit_manifest_function: the bound name after has_body, nothing for a skipped handle" {
    var buf: [128]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);

    var bound = test_phase(.execute, "save_note", "src/save_note.ts", 3);
    bound.function_line = 4;
    bound.function_name = "save";
    try emit_manifest_function(stream.writer(), bound);
    try std.testing.expectEqualStrings(", \"function\": \"save\"", stream.getWritten());

    stream.reset();
    var skipped = test_phase(.execute, "list_notes", "src/list_notes.ts", 3);
    skipped.has_body = false;
    try emit_manifest_function(stream.writer(), skipped);
    try std.testing.expectEqualStrings("", stream.getWritten());
}
