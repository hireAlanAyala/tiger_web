//! The annotation scanner's tests (`annotation_scanner.zig`, and the
//! checks of a body it keeps in `annotation_body_checks.zig`), in a file
//! of their own as `state_machine_test.zig` and `wal_test.zig` are: the
//! scanner and its tests together passed the 256 KiB a file may have
//! (tidy, "tidy no large blobs"). What the tests name of the scanner is
//! named here once, through its imports.

const std = @import("std");
const annotation_emit = @import("annotation_emit.zig");
const compile_facts_scan = @import("compile_facts_scan.zig");
const scanner = @import("annotation_scanner.zig");
const body_checks = @import("annotation_body_checks.zig");
const annotation_binding = @import("annotation_binding.zig");
const annotation_code = @import("annotation_code.zig");
const assert = std.debug.assert;
const Phase = scanner.Phase;
const PrefetchQuery = scanner.PrefetchQuery;
const FileRecord = scanner.FileRecord;
const CodeRecord = scanner.CodeRecord;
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
const handle_checks = @import("annotation_handle_checks.zig");
const extract_statuses_from_body = scanner.extract_statuses_from_body;
const extract_statuses_from_handle = scanner.extract_statuses_from_handle;
const scan_file_content = scanner.scan_file_content;
const SqlStringIterator = scanner.SqlStringIterator;
const body_uses_identifier = body_checks.body_uses_identifier;
const worker_declared = scanner.worker_declared;
const PrimitiveCallIterator = body_checks.PrimitiveCallIterator;
const worker_uses_check = body_checks.worker_uses_check;
const handle_may_write = body_checks.handle_may_write;
const sql_starts_with_select = scanner.sql_starts_with_select;
const sql_starts_with_write = scanner.sql_starts_with_write;
const RouteTrace = scanner.RouteTrace;
const server_queries = scanner.server_queries;
const route_trace_ts = scanner.route_trace_ts;
const route_request_name = scanner.route_request_name;
const pattern_path_params = scanner.pattern_path_params;
const prefetch_plan = scanner.prefetch_plan;
const declaration_async = body_checks.declaration_async;
const synchronous_kind = body_checks.synchronous_kind;
const NondeterminismIterator = body_checks.NondeterminismIterator;
const nondeterminism_check = body_checks.nondeterminism_check;
const prefetch_declared_max = body_checks.prefetch_declared_max;
const PrefetchMode = body_checks.PrefetchMode;
const PrefetchContractError = body_checks.PrefetchContractError;
fn prefetch_declared(
    header: []const u8,
    body: []const u8,
    line_comment: []const u8,
) body_checks.PrefetchContractError!body_checks.PrefetchDeclared {
    var refused: body_checks.PrefetchRefused = .{};
    return body_checks.prefetch_declared(header, body, line_comment, &refused);
}
const has_name = scanner.has_name;
const OperationEntry = scanner.OperationEntry;
const OperationValue = scanner.OperationValue;
const registry_value_max = scanner.registry_value_max;
const registry_parse = scanner.registry_parse;
const registry_assign = scanner.registry_assign;
const registry_derive_mutations = scanner.registry_derive_mutations;
const statuses_framework = annotation_emit.statuses_framework;
const statuses_collect = annotation_emit.statuses_collect;
const emit_is_worker = annotation_emit.emit_is_worker;
const emit_manifest_queries = annotation_emit.emit_manifest_queries;
const emit_routes_section = annotation_emit.emit_routes_section;
const handler_bindings_collect = annotation_emit.handler_bindings_collect;
const emit_handlers = annotation_emit.emit_handlers;
const parse_timeout_directive = scanner.parse_timeout_directive;
const timeout_directive_take = scanner.timeout_directive_take;
const PendingTimeout = scanner.PendingTimeout;
const emit_worker_timeouts_section = annotation_emit.emit_worker_timeouts_section;
const emit_manifest_worker = annotation_emit.emit_manifest_worker;
const WorkerTarget = scanner.WorkerTarget;
const parse_every_directive = scanner.parse_every_directive;
const every_directive_take = scanner.every_directive_take;
const PendingEvery = scanner.PendingEvery;
const cron_check = scanner.cron_check;
const cron_prefetch_check = scanner.cron_prefetch_check;
const emit_cron_intervals_section = annotation_emit.emit_cron_intervals_section;
const emit_manifest_cron = annotation_emit.emit_manifest_cron;
const parse_live_directive = scanner.parse_live_directive;
const live_check = scanner.live_check;
const route_body_returned_check = scanner.route_body_returned_check;
const operations_check = scanner.operations_check;
const emit_live_section = annotation_emit.emit_live_section;
const emit_prefetch_keys_section = annotation_emit.emit_prefetch_keys_section;
const function_declared = scanner.function_declared;
const duplicate_check = scanner.duplicate_check;
const emit_manifest_function = annotation_emit.emit_manifest_function;
const protocol = @import("dte/protocol.zig");
const build_diagnostic = @import("build_diagnostic.zig");
const Diagnostics = build_diagnostic.List;
const Expected = build_diagnostic.Expected;
const Kind = build_diagnostic.Kind;
const DirectiveContext = scanner.DirectiveContext;
const Span = build_diagnostic.Span;
const expect_errors = build_diagnostic.expect_errors;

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

// An empty pattern, and one without its leading slash, are refused
// where the pattern is read (`parse_match_directive`): the pattern's
// check is given neither.
test "pattern: an empty one is not read as a pattern" {
    try std.testing.expect(parse_match_directive("// match GET ", "//") == null);
    try std.testing.expect(parse_match_directive("// match GET", "//") == null);
}

test "pattern: one with no leading slash is not read as a pattern" {
    try std.testing.expect(parse_match_directive("// match GET products", "//") == null);
}

test "pattern: rejects trailing slash" {
    try std.testing.expectEqual(
        @as(?Kind, .route_pattern_trailing_slash),
        validate_route_pattern("/products/"),
    );
}

test "pattern: rejects the paths of the server's own files" {
    const reserved: ?Kind = .route_pattern_reserved;
    for ([_][]const u8{ "/assets/:name", "/assets/css/app.css", "/engine-x", "/engine-/:a" }) |p| {
        try std.testing.expectEqual(reserved, validate_route_pattern(p));
    }
    // Beside them: a path that no file's address begins.
    for ([_][]const u8{ "/assets", "/asset/:id", "/engine", "/x/assets/:id", "/Assets/a" }) |p| {
        try std.testing.expectEqual(@as(?Kind, null), validate_route_pattern(p));
    }
}

test "pattern: rejects double slash" {
    try std.testing.expectEqual(
        @as(?Kind, .route_pattern_empty_segment),
        validate_route_pattern("/products//list"),
    );
}

test "pattern: rejects empty param name" {
    try std.testing.expectEqual(
        @as(?Kind, .route_parameter_name_empty),
        validate_route_pattern("/products/:"),
    );
}

test "pattern: rejects invalid param characters" {
    try std.testing.expectEqual(
        @as(?Kind, .route_parameter_name_invalid),
        validate_route_pattern("/products/:id-name"),
    );
    try std.testing.expectEqual(
        @as(?Kind, .route_parameter_name_invalid),
        validate_route_pattern("/products/:id.format"),
    );
}

test "pattern: accepts underscore in param" {
    try std.testing.expect(validate_route_pattern("/products/:product_id") == null);
}

test "match: PUT, and PATCH, which the server does not serve" {
    const put = parse_match_directive("// match PUT /products/:id", "//");
    try std.testing.expect(put != null);
    try std.testing.expectEqual(put.?.method, .put);

    const patch = parse_match_directive("// match PATCH /products/:id", "//");
    try std.testing.expect(patch == null);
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
    try std.testing.expect(result.annotations.items[0].binding == .function);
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

    try result.expect(&.{.{
        .kind = .comment_under_annotation,
        .path = "test.zig",
        .line = 2,
        .column = 1,
        .operation = "get_product",
    }});
}

test "scan: match directive without annotation is error" {
    var result = try test_scan(
        \\// match GET /products/:id
        \\pub fn route() void {}
    );
    defer free_test_scan(&result.annotations);

    try result.expect(&.{
        .{ .kind = .match_without_route, .path = "test.zig", .line = 1, .column = 1 },
    });
}

test "scan: duplicate match directive is error" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// match GET /products/:id
        \\// match POST /products
        \\pub fn route() void {}
    );
    defer free_test_scan(&result.annotations);

    try result.expect(&.{.{
        .kind = .match_repeated,
        .path = "test.zig",
        .line = 3,
        .column = 1,
        .operation = "get_product",
    }});
}

test "scan: invalid route pattern is error" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// match GET /products//list
        \\pub fn route() void {}
    );
    defer free_test_scan(&result.annotations);

    // At the pattern.
    try result.expect(&.{.{
        .kind = .route_pattern_empty_segment,
        .path = "test.zig",
        .line = 2,
        .column = 14,
        .operation = "get_product",
    }});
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
    try result.expect(&.{.{
        .kind = .annotation_without_function,
        .path = "test.zig",
        .line = 1,
        .column = 4,
        .operation = "get_product",
    }});
}

test "scan: route with match at EOF does not leak" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// match GET /products/:id
    );
    defer free_test_scan(&result.annotations);

    // No function follows: refused, and registered as refused, so that
    // the operation is not also said to lack a route. The duped pattern
    // is the annotation's, freed with it (std.testing.allocator catches
    // leaks).
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expect(result.annotations.items[0].binding == .refused);
    try std.testing.expect(result.annotations.items[0].route_match != null);
}

// --- body_uses_identifier: a name read as code ---

/// Whether the body of the first function at or after line 1 reads
/// `worker_failed` as code (`body_uses_identifier`).
fn test_handle_reads_worker_failed(content: []const u8) bool {
    const body = test_function(content, 1).body.text(content);
    assert(body.len > 0);
    return body_uses_identifier(body, "worker_failed", "//");
}

test "body_uses_identifier: read as code is accepted" {
    try std.testing.expect(test_handle_reads_worker_failed(
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  if (ctx.worker_failed) {
        \\    db.execute("UPDATE orders SET payment_status = 'failed' WHERE id = ?", [ctx.id], { rows: 1 });
        \\    return "failed";
        \\  }
        \\  return "ok";
        \\}
    ));
    // Negated, destructured, after a string and a comment on the same line.
    try std.testing.expect(test_handle_reads_worker_failed("export function handle(ctx) {" ++
        " const s = \"it's fine\"; /* note */ if (!ctx.worker_failed) return \"ok\"; }"));
    try std.testing.expect(test_handle_reads_worker_failed(
        "export function handle(ctx) { const { worker_failed } = ctx;" ++
            " return worker_failed ? 1 : 0; }",
    ));
    try std.testing.expect(test_handle_reads_worker_failed(
        "pub fn handle(ctx: Ctx) Status { return if (ctx.worker_failed) .failed else .ok; }",
    ));
}

test "body_uses_identifier: mention in a comment is rejected" {
    try std.testing.expect(!test_handle_reads_worker_failed(
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  // TODO: check ctx.worker_failed
        \\  db.execute("UPDATE orders SET payment_status = 'paid' WHERE id = ?", [ctx.id], { rows: 1 });
        \\  return "ok";
        \\}
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "export function handle(ctx) { /* ctx.worker_failed\n is handled elsewhere */" ++
            " return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "export function handle(ctx) { return \"ok\"; // worker_failed\n}",
    ));
}

test "body_uses_identifier: longer identifier is rejected" {
    try std.testing.expect(!test_handle_reads_worker_failed(
        "export function handle(ctx) { const worker_failed_count = 0; return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "export function handle(ctx) { if (ctx.is_worker_failed) return \"failed\";" ++
            " return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "export function handle(ctx) { if (ctx.$worker_failed) return \"failed\"; return \"ok\"; }",
    ));
}

test "body_uses_identifier: mention in a string literal is rejected" {
    try std.testing.expect(!test_handle_reads_worker_failed(
        "export function handle(ctx) { log(\"worker_failed\"); return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "export function handle(ctx) { log('ctx.worker_failed \\' still'); return \"ok\"; }",
    ));
    try std.testing.expect(!test_handle_reads_worker_failed(
        "export function handle(ctx) { log(`worker_failed\nworker_failed`); return \"ok\"; }",
    ));
    // A Zig multiline string line.
    try std.testing.expect(!test_handle_reads_worker_failed(
        "pub fn handle(ctx: Ctx) Status {\n    const sql =\n" ++
            "        \\\\UPDATE t SET worker_failed = 1\n    ;\n    return .ok;\n}",
    ));
}

test "body_uses_identifier: an unclosed quote does not hide the rest of the body" {
    try std.testing.expect(test_handle_reads_worker_failed(
        "export function handle(ctx) {\n  const re = /\"/;\n" ++
            "  if (ctx.worker_failed) return \"failed\";\n}",
    ));
}

// --- function body ---

/// The function declared on the first line at or after `line` that is
/// code (past an annotation and its directives), as the annotation over
/// it binds it: in Zig where the content has `pub fn`, else TypeScript.
fn test_function(content: []const u8, line: u32) annotation_binding.Function {
    const adapter = if (std.mem.indexOf(u8, content, "pub fn") != null) zig_adapter else ts_adapter;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var line_number: u32 = 0;
    var line_start: usize = 0;
    while (lines.next()) |text| {
        line_number += 1;
        const offset = line_start;
        line_start += text.len + 1;
        const code = std.mem.trimLeft(u8, text, " \t");
        if (line_number < line or code.len == 0 or is_comment(text, "//")) continue;
        const start: u32 = @intCast(offset + text.len - code.len);
        return switch (annotation_binding.declaration_parse(content, start, line_number, adapter)) {
            .function => |function| function,
            .refused => unreachable,
        };
    }
    unreachable;
}

/// The statuses the first function of `content`, a TypeScript
/// `[handle]`, returns, as the build reads them
/// (`annotation_handle_checks.zig`); none of its returns is refused.
fn test_ts_statuses(content: []const u8) !StatusSet {
    const function = test_function(content, 1);
    var code = try handle_checks.handle_read(std.testing.allocator, content, function, "//");
    defer code.deinit();

    var diagnostics: Diagnostics = .{};
    const statuses = handle_checks.handle_statuses(
        &diagnostics,
        test_annotation(.execute, "t"),
        content,
        &code,
    );
    try std.testing.expectEqual(@as(u32, 0), diagnostics.errors_total);
    return statuses;
}

/// The body of the first function of `content`, as every check reads it.
fn test_body(content: []const u8) []const u8 {
    return test_function(content, 1).body.text(content);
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
        \\  db.execute("UPDATE t SET a = 1 WHERE id = ?1", [id], { rows: 1 });
        \\  return { status: "ok" };
        \\}
    );
    try std.testing.expect(std.mem.startsWith(u8, returned, "\n  db.execute("));

    // A promise of an object, and an arrow function.
    const promised = test_body(
        \\// [prefetch] .a
        \\export const prefetch = async (ctx: Message, db: Db): Promise<{ a: number }> => {
        \\  return { a: 1 };
        \\};
    );
    try std.testing.expect(std.mem.startsWith(u8, promised, "\n  return { a: 1 };"));

    // An arrow whose body is the object it returns: the body is the
    // expression, to its `;`. It was read as a type, and the body search
    // ran on into the next function. A prefetch's checks read the
    // literal's inside, as they did (`prefetch_reading`).
    const expression_content =
        \\// [prefetch] .a
        \\export const prefetch = (ctx: Message, db: Db) => ({ a: db.query("SELECT 1", []) });
        \\
        \\// [handle] .a
        \\export function handle(ctx, db) { return "ok"; }
    ;
    const expression = test_function(expression_content, 1);
    try std.testing.expectEqualStrings(
        "({ a: db.query(\"SELECT 1\", []) })",
        expression.body.text(expression_content),
    );
    const reading = annotation_binding.prefetch_reading(expression, expression_content);
    try std.testing.expect(reading.literal);
    try std.testing.expectEqualStrings(" a: db.query(\"SELECT 1\", []) }", reading.body);
    try std.testing.expect(std.mem.endsWith(u8, reading.header, "=> ("));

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
    // Above the annotation (between it and the function is refused,
    // `file_scan`).
    const before = test_body(
        \\// Runs (later) when { the worker } has ended.
        \\// [handle] .a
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
        \\  db.execute("UPDATE t SET doc = '{' WHERE id = ?1", [ctx.id], { rows: 1 });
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
    const body = test_function(content, 1).body.text(content);
    assert(body.len > 0);
    var calls = PrimitiveCallIterator{
        .tokens = .{ .body = body, .line_comment = "//" },
        .word = body_checks.primitive_worker,
    };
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
        \\  db.execute("INSERT INTO orders (id) VALUES (?1)", [ctx.id], {});
        \\  worker.charge_payment(ctx.id, { amount: 5 });
        \\  if (ctx.data.email) worker.send_order_email (ctx.id, { email: ctx.data.email });
        \\  return "ok";
        \\}
    , &buffer));
    // A comment that ends in a full stop leaves the next line's call a
    // call: the dot before the word is read in the code, not the text.
    try std.testing.expectEqualStrings("charge_payment", test_worker_calls(
        \\export function handle(ctx: HandleContext, db: WriteDb, worker: Workers): string {
        \\  // The order is placed, so it is charged.
        \\  worker.charge_payment(ctx.id, { amount: 5 });
        \\  return "ok";
        \\}
    , &buffer));
    // The same worker twice is two dispatches.
    try std.testing.expectEqualStrings("a,a", test_worker_calls(
        "export function handle(ctx, db, worker) { worker.a(ctx.id, {}); worker.a(ctx.id, {});" ++
            " return \"ok\"; }",
        &buffer,
    ));
}

test "worker calls: what is not a call of the worker argument is not one" {
    var buffer: [256]u8 = undefined;
    // A comment, a string, a template literal.
    try std.testing.expectEqualStrings("", test_worker_calls(
        \\export function handle(ctx: HandleContext, db: WriteDb, worker: Workers): string {
        \\  // worker.charge_payment(ctx.id, {}) once payments exist
        \\  const note = "worker.send_order_email(id, {})";
        \\  /* worker.process_image(ctx.id, {}) */
        \\  return "ok";
        \\}
    , &buffer));
    // A field of something else, a longer name, a property that is not
    // called, the argument on its own.
    try std.testing.expectEqualStrings("", test_worker_calls(
        "export function handle(ctx, db, worker) { ctx.worker.a(1); my_worker.b(1);" ++
            " workers.c(1);" ++
            " const f = worker.d; helper(worker); return \"ok\"; }",
        &buffer,
    ));
    // A field of something else with a comment between its dot and its
    // name.
    try std.testing.expectEqualStrings("", test_worker_calls(
        "export function handle(ctx, db, worker) { ctx. /* its worker */ worker.a(1, {});" ++
            " ctx.\n  // its worker\n  worker.b(1, {}); return \"ok\"; }",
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
            .file_index = 0,
            .span = test_span,
            .binding = test_bound,
        },
        .{
            .phase = .execute,
            .operation = "create_order",
            .file = "b.ts",
            .line = 1,
            .file_index = 1,
            .span = test_span,
            .binding = test_bound,
        },
    };
    try std.testing.expect(worker_declared(&annotations, "charge_payment"));
    // An operation that is not a worker.
    try std.testing.expect(!worker_declared(&annotations, "create_order"));
    try std.testing.expect(!worker_declared(&annotations, "charge"));
}

/// `worker_uses_check` refuses exactly `expected` in one file, `path`,
/// which scans with no error.
fn test_worker_uses(path: []const u8, content: []const u8, expected: []const Expected) !void {
    var annotations = std.ArrayList(Annotation).init(std.testing.allocator);
    defer free_test_scan(&annotations);

    var scanned: Diagnostics = .{};
    const allocator = std.testing.allocator;
    _ = try scan_file_content(allocator, &scanned, 0, content, "//", path, &annotations);
    const files = [_]FileRecord{.{ .path = path, .content = content }};
    try expect_errors(&files, &scanned, &.{});

    var diagnostics: Diagnostics = .{};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const code = try annotation_code.code_read(arena.allocator(), path, content);
    worker_uses_check(&diagnostics, 0, code, annotations.items);
    try expect_errors(&files, &diagnostics, expected);
}

test "worker uses: the import and a call in a handle are what is allowed" {
    try test_worker_uses("file.ts",
        \\import type { HandleContext, WriteDb } from "kissly";
        \\import {
        \\  worker,
        \\} from "kissly";
        \\
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  // worker is not code here, and "worker" is not either.
        \\  if (ctx.outcome !== "returned") return "failed";
        \\  worker.charge_payment(ctx.id, { amount: 5 });
        \\  worker.send_order_email (ctx.id, {});
        \\  return `<p>the worker.charge_payment is on its way</p>`;
        \\}
    , &.{});
}

test "worker uses: a helper cannot dispatch, in any of the ways it could be written" {
    // A helper that dispatches, called from the handle: the indirect
    // call. Refused where the helper names `worker`, under no annotation.
    try test_worker_uses("file.ts",
        \\import { worker } from "kissly";
        \\
        \\function charge(id: string) {
        \\  worker.charge_payment(id, {});
        \\}
        \\
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext): string {
        \\  charge(ctx.id);
        \\  return "ok";
        \\}
    , &.{
        .{ .kind = .worker_used_outside_handle, .path = "file.ts", .line = 4, .column = 3 },
    });
    // The handle hands `worker` to a helper, stores it, picks the name
    // at run time, or spreads it into something else.
    try test_worker_uses("file.ts",
        \\import { worker } from "kissly";
        \\
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext): string {
        \\  helper(worker, ctx.id);
        \\  const dispatch = worker;
        \\  worker[ctx.data.name](ctx.id);
        \\  helper({ ...worker });
        \\  return "ok";
        \\}
    , &.{
        .{
            .kind = .worker_not_called,
            .path = "file.ts",
            .line = 5,
            .column = 10,
            .operation = "create_order",
        },
        .{
            .kind = .worker_not_called,
            .path = "file.ts",
            .line = 6,
            .column = 20,
            .operation = "create_order",
        },
        .{
            .kind = .worker_not_called,
            .path = "file.ts",
            .line = 7,
            .column = 3,
            .operation = "create_order",
        },
        .{
            .kind = .worker_not_called,
            .path = "file.ts",
            .line = 8,
            .column = 15,
            .operation = "create_order",
        },
    });
    // Another phase, and a file with no handler in it at all.
    try test_worker_uses("file.ts",
        \\import { worker } from "kissly";
        \\
        \\// [render] .create_order
        \\export function render(ctx: RenderContext): string {
        \\  worker.charge_payment(ctx.id, {});
        \\  return "";
        \\}
    , &.{.{
        .kind = .worker_used_outside_handle,
        .path = "file.ts",
        .line = 5,
        .column = 3,
        .operation = "create_order",
    }});
    try test_worker_uses("file.ts",
        \\import { worker } from "kissly";
        \\export const charge = (id: string) => worker.charge_payment(id, {});
    , &.{
        .{ .kind = .worker_used_outside_handle, .path = "file.ts", .line = 2, .column = 39 },
    });
}

test "worker uses: a handle refused already is not refused again for its worker" {
    const allocator = std.testing.allocator;
    var annotations = std.ArrayList(Annotation).init(allocator);
    defer free_test_scan(&annotations);

    const content =
        \\import { worker } from "kissly";
        \\// [handle] .create_order
        \\function handle(ctx: HandleContext): string {
        \\  worker.charge_payment(ctx.id, {});
        \\  return "ok";
        \\}
    ;
    const path = "file.ts";
    var diagnostics: Diagnostics = .{};
    _ = try scan_file_content(allocator, &diagnostics, 0, content, "//", path, &annotations);
    worker_uses_check(&diagnostics, 0, .{ .path = path, .code = content }, annotations.items);
    try std.testing.expectEqual(1, diagnostics.errors_slice().len);
    try std.testing.expectEqual(.function_not_exported, diagnostics.errors_slice()[0].kind);
}

test "worker uses: the name cannot be given to anything else" {
    try test_worker_uses("file.ts",
        \\import { worker as jobs } from "kissly";
    , &.{.{ .kind = .worker_not_called, .path = "file.ts", .line = 1, .column = 10 }});
    try test_worker_uses("file.ts",
        \\import type { HandleContext } from "kissly";
        \\import { esc, worker as w } from "kissly";
    , &.{.{ .kind = .worker_not_called, .path = "file.ts", .line = 2, .column = 15 }});
    try test_worker_uses("file.ts",
        \\import { jobs as worker } from "kissly";
    , &.{.{ .kind = .worker_not_called, .path = "file.ts", .line = 1, .column = 18 }});
    // Another module's `worker`: the name is the SDK's.
    try test_worker_uses("file.ts",
        \\import { worker } from "./jobs.ts";
        \\import { jobs as worker } from "./jobs.ts";
    , &.{
        .{
            .kind = .name_imported_from_other_module,
            .path = "file.ts",
            .line = 1,
            .column = 10,
        },
        .{
            .kind = .name_imported_from_other_module,
            .path = "file.ts",
            .line = 2,
            .column = 18,
        },
    });
    // The old form: `worker` as a parameter of handle.
    try test_worker_uses("file.ts",
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext, db: WriteDb, worker: Workers): string {
        \\  return "ok";
        \\}
    , &.{.{
        .kind = .worker_used_outside_handle,
        .path = "file.ts",
        .line = 2,
        .column = 57,
        .operation = "create_order",
    }});
}

test "worker uses: a member is a field of something else, not the SDK's" {
    // What the framework hands a failure operation names the worker
    // that failed: `failure.worker`. The SDK's `worker` is never a
    // member, because its module is imported only by name
    // (`sdk_imports_check`).
    try test_worker_uses("file.ts",
        \\import type { HandleContext, WorkerFailure } from "kissly";
        \\
        \\// [handle] .charge_failed
        \\export function handle(ctx: HandleContext): string {
        \\  const failure = ctx.data as WorkerFailure;
        \\  if (failure.worker !== "charge_payment") return "ignored";
        \\  if (ctx.data?.worker === undefined) return "ignored";
        \\  const named = ctx.data
        \\    .worker;
        \\  return `<p>${failure.worker.charge(1)}</p>` ? "ok" : named;
        \\}
        \\
        \\function describe(failure: WorkerFailure): string {
        \\  return failure.worker;
        \\}
    , &.{});
}

test "worker uses: a call inside a template literal is refused, not missed" {
    try test_worker_uses("file.ts",
        \\import { worker } from "kissly";
        \\
        \\// [handle] .create_order
        \\export function handle(ctx: HandleContext): string {
        \\  const note = `it's ${worker.charge_payment(ctx.id, {})}`;
        \\  return "ok";
        \\}
    , &.{.{
        // At the template literal the build does not read.
        .kind = .worker_call_in_template,
        .path = "file.ts",
        .line = 5,
        .column = 16,
        .operation = "create_order",
    }});
}

test "worker uses: a Zig handler binds the name and calls it in its handle" {
    try test_worker_uses("file.zig",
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
    , &.{});
}

test "worker uses: in a Zig file too, only a handle dispatches, and only by that name" {
    try test_worker_uses("file.zig",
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
    , &.{
        .{ .kind = .worker_used_outside_handle, .path = "file.zig", .line = 3, .column = 17 },
        .{ .kind = .worker_used_outside_handle, .path = "file.zig", .line = 6, .column = 5 },
        .{
            .kind = .worker_not_called,
            .path = "file.zig",
            .line = 13,
            .column = 15,
            .operation = "create_order",
        },
        .{
            .kind = .worker_not_called,
            .path = "file.zig",
            .line = 14,
            .column = 7,
            .operation = "create_order",
        },
    });
}

// --- scan_file_content tests ---

const TestScan = struct {
    annotations: std.ArrayList(Annotation),
    errors: u32,
    diagnostics: Diagnostics,
    files: [1]FileRecord,

    /// The scan refused exactly `expected`.
    fn expect(result: *const TestScan, expected: []const Expected) !void {
        try expect_errors(&result.files, &result.diagnostics, expected);
        try std.testing.expectEqual(result.diagnostics.errors_total, result.errors);
    }

    /// The file as the text checks have it: none here holds a regular
    /// expression.
    fn code(result: *const TestScan) CodeRecord {
        return .{ .path = result.files[0].path, .code = result.files[0].content };
    }

    /// The scan refused one thing, in its file, under the annotation of
    /// operation `a`.
    fn expect_one(result: *const TestScan, error_at: TestScanError) !void {
        try result.expect(&.{.{
            .kind = error_at.kind,
            .path = result.files[0].path,
            .line = error_at.line,
            .column = error_at.column,
            .operation = "a",
        }});
    }
};

const TestScanError = struct { kind: Kind, line: u32, column: u32 };

/// `content` scanned as `test.zig`, the scan's one file.
fn test_scan(content: []const u8) !TestScan {
    return test_scan_path(content, "test.zig");
}

/// `content` scanned as `path`, the scan's one file.
fn test_scan_path(content: []const u8, path: []const u8) !TestScan {
    var result: TestScan = .{
        .annotations = std.ArrayList(Annotation).init(std.testing.allocator),
        .errors = 0,
        .diagnostics = .{},
        .files = .{.{ .path = path, .content = content }},
    };
    result.errors = try scan_file_content(
        std.testing.allocator,
        &result.diagnostics,
        0,
        content,
        "//",
        path,
        &result.annotations,
    );
    return result;
}

fn free_test_scan(result: *std.ArrayList(Annotation)) void {
    for (result.items) |ann| {
        std.testing.allocator.free(ann.operation);
        std.testing.allocator.free(ann.file);
        if (ann.failed) |failed| std.testing.allocator.free(failed);
        if (ann.route_match) |rm| rm.deinit(std.testing.allocator);
    }
    result.deinit();
}

// --- One mistake, one error ---

/// `content` scanned as `src/t.ts`, then checked as a build checks it
/// across operations (`operations_check`, `live_check`): the scan
/// refused exactly `expected`, and nothing follows from it.
fn test_scan_one_error(content: []const u8, expected: TestScanError, operation: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var result = try test_scan_path(content, "src/t.ts");
    defer free_test_scan(&result.annotations);

    _ = try operations_check(
        arena.allocator(),
        &result.diagnostics,
        result.annotations.items,
        &.{result.code()},
    );
    live_check(&result.diagnostics, result.annotations.items);
    try expect_errors(&result.files, &result.diagnostics, &.{.{
        .kind = expected.kind,
        .path = "src/t.ts",
        .line = expected.line,
        .column = expected.column,
        .operation = operation,
    }});
    try std.testing.expectEqual(@as(u32, 1), result.diagnostics.errors_total);
}

const test_item_phases =
    \\
    \\// [prefetch] .create_item
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .create_item
    \\export function handle() { return "ok"; }
    \\
    \\// [render] .create_item
    \\export function render() { return ""; }
    \\
;

/// The worker's function, which names the action of its one end, and
/// that action's phases.
const test_charge_phases =
    "export async function charge(ctx) { action.charged(ctx.id, {}); }\n\n" ++
    test_charged_phases;
const test_charged_phases =
    \\// [prefetch] .charged
    \\export function charged_rows() { return {}; }
    \\
    \\// [handle] .charged
    \\export function charged_handle() { return "ok"; }
    \\
    \\
;
/// The phases of what runs when the worker fails.
const test_failed_phases =
    \\// [prefetch] .charge_failed
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .charge_failed
    \\export function handle() { return "ok"; }
    \\
;

test "scan: a mistyped directive is one error, its annotation still the action's phase" {
    // A mistyped `// match`: the [route] is still the operation's, so
    // it is not also said to have none.
    try test_scan_one_error(
        "// [route] .create_item\n// mtach POST /\nexport function route() { return null; }\n" ++
            test_item_phases,
        .{ .kind = .comment_under_annotation, .line = 2, .column = 1 },
        "create_item",
    );
    // A live route whose `// match` is mistyped is not also said to have
    // none.
    try test_scan_one_error(
        "// [route] .create_item\n// mtach GET /items\n// live\n" ++
            "export function route() { return null; }\n" ++ test_item_phases,
        .{ .kind = .comment_under_annotation, .line = 2, .column = 1 },
        "create_item",
    );
    // A `// match` the build cannot read, under a live route.
    try test_scan_one_error(
        "// [route] .create_item\n// match FETCH /items\n// live\n" ++
            "export function route() { return null; }\n" ++ test_item_phases,
        .{ .kind = .route_method_unknown, .line = 2, .column = 10 },
        "create_item",
    );
    // A mistyped `// timeout`: the worker is not also said to have none.
    try test_scan_one_error(
        "// [worker] .charge\n// tiemout 30s\n// failed .charge_failed\n" ++
            test_charge_phases ++ test_failed_phases,
        .{ .kind = .comment_under_annotation, .line = 2, .column = 1 },
        "charge",
    );
    // A `// failed` that names nothing: the operation it meant is not
    // said to be a request with no route and no render.
    try test_scan_one_error(
        "// [worker] .charge\n// timeout 30s\n// failed charge_failed\n" ++
            test_charge_phases ++ test_failed_phases,
        .{ .kind = .worker_failed_names_nothing, .line = 3, .column = 11 },
        "charge",
    );
    // A worker that names no action: the one it forgot is not said to
    // be a request with no route.
    try test_scan_one_error(
        "// [worker] .charge\n// timeout 30s\n// failed .charge_failed\n" ++
            "export async function charge(ctx) {}\n\n" ++
            test_charged_phases ++ test_failed_phases,
        .{ .kind = .worker_names_no_action, .line = 1, .column = 4 },
        "charge",
    );
    // A mistyped `// failed`, the same.
    try test_scan_one_error(
        "// [worker] .charge\n// timeout 30s\n// fialed .charge_failed\n" ++
            test_charge_phases ++ test_failed_phases,
        .{ .kind = .comment_under_annotation, .line = 3, .column = 1 },
        "charge",
    );
    // A mistyped `// every`: the cron is not also said to have none.
    try test_scan_one_error(
        "// [cron] .purge\n// evry 1m\n\n// [prefetch] .purge\n" ++
            "export function prefetch() { return {}; }\n\n// [handle] .purge\n" ++
            "export function handle() { return \"ok\"; }\n",
        .{ .kind = .comment_under_annotation, .line = 2, .column = 1 },
        "purge",
    );
}

test "scan: a refused declaration is one error, its annotation still the action's phase" {
    // Not exported: the [route] is still the operation's.
    try test_scan_one_error(
        "// [route] .create_item\n// match POST /items\nfunction route() { return null; }\n" ++
            test_item_phases,
        .{ .kind = .function_not_exported, .line = 3, .column = 10 },
        "create_item",
    );
    // Nothing under it but the next annotation.
    try test_scan_one_error(
        "// [route] .create_item\n// match POST /items\n" ++ test_item_phases,
        .{ .kind = .annotation_without_function, .line = 1, .column = 4 },
        "create_item",
    );
    // A [render] refused: the [handle]'s statuses are not checked
    // against a body it does not have, and the operation has its render.
    try test_scan_one_error(
        "// [route] .create_item\n// match POST /items\n" ++
            "export function route() { return null; }\n" ++
            "// [prefetch] .create_item\nexport function prefetch() { return {}; }\n" ++
            "// [handle] .create_item\nexport function handle() { return \"ok\"; }\n" ++
            "// [render] .create_item\nexport default function () { return \"\"; }\n",
        .{ .kind = .function_default_export, .line = 9, .column = 8 },
        "create_item",
    );
    // A [worker] refused: what it names is still checked by its
    // `// failed`, so its failure operation is not a request.
    try test_scan_one_error(
        "// [worker] .charge\n// timeout 30s\n// failed .charge_failed\n" ++
            "async function charge(ctx) {}\n" ++ test_failed_phases,
        .{ .kind = .function_not_exported, .line = 4, .column = 16 },
        "charge",
    );
}

test "scan: annotation followed by code" {
    var result = try test_scan("// [route] .create_product\npub fn route() void {}\n");
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expectEqual(Phase.translate, result.annotations.items[0].phase);
    try std.testing.expect(result.annotations.items[0].binding == .function);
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
    try std.testing.expect(result.annotations.items[0].binding == .skipped);
    // Second: render, with body.
    try std.testing.expectEqual(Phase.render, result.annotations.items[1].phase);
    try std.testing.expect(result.annotations.items[1].binding == .function);
}

test "scan: bodyless handle at EOF" {
    var result = try test_scan("// [handle] .get_product\n");
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expectEqual(Phase.execute, result.annotations.items[0].phase);
    try std.testing.expect(result.annotations.items[0].binding == .skipped);
}

test "scan: non-handle without body followed by annotation is error" {
    var result = try test_scan(
        \\// [route] .get_product
        \\// [prefetch] .get_product
        \\pub fn prefetch() void {}
    );
    defer free_test_scan(&result.annotations);

    // Route without body is an error, registered as refused; prefetch
    // with body succeeds.
    try result.expect(&.{.{
        .kind = .annotation_without_function,
        .path = "test.zig",
        .line = 1,
        .column = 4,
        .operation = "get_product",
    }});
    try std.testing.expectEqual(@as(usize, 2), result.annotations.items.len);
    try std.testing.expectEqual(Phase.translate, result.annotations.items[0].phase);
    try std.testing.expect(result.annotations.items[0].binding == .refused);
    try std.testing.expectEqual(Phase.prefetch, result.annotations.items[1].phase);
    try std.testing.expect(result.annotations.items[1].binding == .function);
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
    try std.testing.expect(result.annotations.items[0].binding == .function);
    try std.testing.expectEqual(Phase.prefetch, result.annotations.items[1].phase);
    try std.testing.expect(result.annotations.items[1].binding == .function);
    try std.testing.expectEqual(Phase.execute, result.annotations.items[2].phase);
    try std.testing.expect(result.annotations.items[2].binding == .skipped);
    try std.testing.expectEqual(Phase.render, result.annotations.items[3].phase);
    try std.testing.expect(result.annotations.items[3].binding == .function);
}

test "scan: handle with body is mutation" {
    var result = try test_scan(
        \\// [handle] .create_product
        \\pub fn handle() void {}
    );
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
    try std.testing.expect(result.annotations.items[0].binding == .function);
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
    const ss = extract_statuses_from_handle(test_body(content), zig_status_patterns);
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
    const ss = extract_statuses_from_handle(test_body(content), zig_status_patterns);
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
    const ss = extract_statuses_from_handle(test_body(content), zig_status_patterns);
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
    const ss = extract_statuses_from_handle(test_body(content), zig_status_patterns);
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
    const ss = extract_statuses_from_handle(test_body(content), zig_status_patterns);
    try std.testing.expectEqual(@as(u8, 1), ss.len);
    try std.testing.expect(has_name(&ss, "ok"));
}

test "status: TypeScript pattern" {
    const content =
        \\// [handle] .get_product
        \\export function handle(ctx) {
        \\    if (!ctx.prefetched.product)
        \\        return { status: "not_found" };
        \\    return { status: "ok" };
        \\}
    ;
    const ss = try test_ts_statuses(content);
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
    const ss = try test_ts_statuses(content);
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
    const ss_lines = try test_ts_statuses(content_lines);
    try std.testing.expectEqual(@as(u8, 2), ss_lines.len);
    try std.testing.expect(has_name(&ss_lines, "failed"));
}

test "status: no body (no brace) still returns ok" {
    // A skipped handle: no body to read.
    const ss = extract_statuses_from_handle("", zig_status_patterns);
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
    const ss = extract_statuses_from_body(test_body(content), zig_adapter.render_patterns);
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
    const ss = extract_statuses_from_body(test_body(content), zig_adapter.render_patterns);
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
            test_function(content, start_line).body.text(content),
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
        for (0..declared.len) |status_index| {
            const status = declared.get(status_index);
            if (!has_name(&extracted, status)) {
                std.debug.panic(
                    "handler {s}: declared status '{s}' not found by scanner extraction",
                    .{ entry.basename, status },
                );
            }
        }

        // Every extracted status must be in the declared set.
        for (0..extracted.len) |status_index| {
            const status = extracted.get(status_index);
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

    // Must have checked all 23 handlers.
    try std.testing.expectEqual(@as(u32, 23), checked);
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
    const ss = extract_statuses_from_body(test_body(content), zig_adapter.render_patterns);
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
        \\export function prefetch(ctx) {
        \\  return {
        \\    product: { sql: "SELECT id, name FROM products WHERE id = ?1", params: [ctx.id], mode: "one" },
        \\  };
        \\}
    ;
    var iter = SqlStringIterator.init(content, test_function(content, 1).body, '"');
    const sql1 = iter.next();
    try std.testing.expect(sql1 != null);
    try std.testing.expect(sql_starts_with_select(sql1.?));
    try std.testing.expect(iter.next() == null); // "one" is not SQL
}

test "sql: SqlStringIterator extracts SQL from TS handle" {
    const content =
        \\export function handle(ctx, db) {
        \\  db.execute("INSERT INTO products VALUES (?1, ?2)", [ctx.id, ctx.name], {});
        \\  return "ok";
        \\}
    ;
    var iter = SqlStringIterator.init(content, test_function(content, 1).body, '"');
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
    var iter = SqlStringIterator.init(content, test_function(content, 1).body, '"');
    // "ok", "<div>Done</div>", "<div>Error</div>" — none are SQL.
    try std.testing.expect(iter.next() == null);
}

test "sql: a literal that goes on with another is not judged by its first word" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const head = "// [handle] .a\npub fn handle(ctx: C, db: *t.Db) t.HandleResult {\n" ++
        "    db.execute(";
    const tail = ", .{}, .{});\n    return .{ .status = .ok };\n}\n";
    const cases = [_]struct { []const u8, ?scanner.Kind }{
        .{ "\"INSERT INTO a (id) \" ++ \"SELECT id FROM b\"", null },
        .{ "\"INSERT INTO a (id) \" ++\n        \"SELECT id FROM b\"", null },
        .{ "insert ++ // http://why\n        // and more\n        \"SELECT id FROM b\"", null },
        // The first says what it is.
        .{ "\"SELECT id \" ++ \"FROM b\"", .handle_sql_not_write },
        // Another argument goes on with nothing.
        .{ "\"INSERT INTO a VALUES (1)\", \"SELECT 1\"", .handle_sql_not_write },
        // The framework's tables are named in any part.
        .{
            "\"INSERT INTO a (id) \" ++ \"SELECT 1 FROM framework_log\"",
            .sql_names_reserved_table,
        },
    };
    for (cases) |case| {
        const sql, const expected = case;
        errdefer std.debug.print("{s}\n", .{sql});
        const content = try std.mem.concat(arena, u8, &.{ head, sql, tail });
        var diagnostics: build_diagnostic.List = .{};
        var annotations = std.ArrayList(Annotation).init(arena);
        _ = try scanner.file_scan(arena, &diagnostics, 0, content, "src/a.zig", &annotations);
        scanner.sql_strings_check(&diagnostics, annotations.items[0], content, '"');
        try std.testing.expectEqual(@intFromBool(expected != null), diagnostics.errors_total);
        if (expected) |kind| try std.testing.expectEqual(kind, diagnostics.errors[0].kind);
    }
}

test "sql: SqlStringIterator scoped to function body" {
    // Two functions — SQL in the second must not be found when scanning the first.
    const content =
        \\export function prefetch(ctx) {
        \\  return { x: { sql: "SELECT 1", params: [], mode: "one" } };
        \\}
        \\export function handle(ctx, db) {
        \\  db.execute("INSERT INTO t VALUES (?1)", [1], {});
        \\  return "ok";
        \\}
    ;
    // Scan from line 1 (prefetch) — should only find SELECT.
    var iter1 = SqlStringIterator.init(content, test_function(content, 1).body, '"');
    const sql1 = iter1.next();
    try std.testing.expect(sql1 != null);
    try std.testing.expect(sql_starts_with_select(sql1.?));
    try std.testing.expect(iter1.next() == null); // INSERT is in the next function

    // Scan from line 4 (handle) — should only find INSERT.
    var iter2 = SqlStringIterator.init(content, test_function(content, 4).body, '"');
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

test "sql: braces inside strings don't break body scoping" {
    const content =
        \\export function prefetch(ctx) {
        \\  return { x: { sql: "SELECT json_col FROM t WHERE data = '{}'", params: [], mode: "one" } };
        \\}
        \\export function handle(ctx, db) {
        \\  db.execute("INSERT INTO t VALUES (?1)", [1], {});
        \\  return "ok";
        \\}
    ;
    // Prefetch body should contain the SELECT but not the INSERT.
    var iter = SqlStringIterator.init(content, test_function(content, 1).body, '"');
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
    var iter = SqlStringIterator.init(content, test_function(content, 1).body, '"');
    // No SQL string literals found, and none needed: a Zig handler's
    // SQL is its project's constants.
    try std.testing.expect(iter.next() == null);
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
        "{ \"root\": 0, \"__proto__\": 1 }", // no key of a JavaScript object
    };
    for (invalid) |content| {
        try std.testing.expectError(error.RegistryInvalid, test_registry_parse(content));
    }
}

fn test_annotation(phase: Phase, operation: []const u8) Annotation {
    return .{
        .phase = phase,
        .operation = operation,
        .file = "t.ts",
        .line = 1,
        .file_index = 0,
        .span = test_span,
        .binding = test_bound,
    };
}

/// What a worker names, where no diagnostic is read from.
fn test_target(worker: []const u8, operation: []const u8, failure: bool) WorkerTarget {
    return .{ .worker = worker, .operation = operation, .failure = failure, .site = test_span };
}

/// The text of a test's annotation that no diagnostic is read from: the
/// first byte of any file.
const test_span: Span = .{ .start = 0, .end = 1 };

/// A function bound under a test's annotation that no check reads: its
/// spans are empty, at the start of any file.
const test_bound: annotation_binding.Binding = .{ .function = .{
    .name = "f",
    .line = 2,
    .declaration = .{ .start = 0, .end = 0 },
    .header = .{ .start = 0, .end = 0 },
    .body = .{ .start = 0, .end = 0 },
    .body_kind = .block,
} };

/// `registry_assign`, which refuses nothing: an operation it refuses is
/// `test_registry_assign_refused`'s.
fn test_registry_assign(
    registry: *std.ArrayList(OperationEntry),
    annotations: []const Annotation,
) !u32 {
    var diagnostics: Diagnostics = .{};
    const added = try registry_assign(
        registry.allocator,
        &diagnostics,
        registry,
        annotations,
        std.io.null_writer,
    );
    try std.testing.expectEqual(@as(u32, 0), diagnostics.errors_total);
    return added;
}

test "registry: new actions are numbered by name, not by scan order" {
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

test "registry: an action that cannot be one is refused at its annotation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var registry = std.ArrayList(OperationEntry).init(arena.allocator());
    try registry.appendSlice(&.{
        .{ .name = "root", .value = 0 },
        // The last number but one, given to an action since deleted.
        .{ .name = "gone", .value = registry_value_max - 1 },
    });
    const annotations = [_]Annotation{test_annotation(.execute, "the_last")};
    try std.testing.expectEqual(@as(u32, 1), try test_registry_assign(&registry, &annotations));
    try std.testing.expectEqual(@as(u32, registry_value_max), registry.items[2].value);

    // An action past the last number, and a name that is not an
    // operation's, by the rule it breaks.
    const long = "a" ** (build_diagnostic.operation_name_size_max + 1);
    for ([_]struct { name: []const u8, kind: Kind }{
        .{ .name = "one_more", .kind = .actions_too_many },
        .{ .name = "BadName", .kind = .action_name_uppercase },
        .{ .name = "1st_order", .kind = .action_name_starts_with_digit },
        .{ .name = long, .kind = .action_name_too_long },
        .{ .name = "__proto__", .kind = .action_name_reserved },
        .{ .name = "from_string", .kind = .action_name_reserved },
        .{ .name = "is_worker", .kind = .action_name_reserved },
        .{ .name = "is_mutation", .kind = .action_name_reserved },
        // Of two rules, the first: its length, then its first digit.
        .{ .name = "1" ++ long, .kind = .action_name_too_long },
        .{ .name = "1St", .kind = .action_name_starts_with_digit },
    }) |case| {
        const content = try std.fmt.allocPrint(arena.allocator(), "// [handle] .{s}\n", .{
            case.name,
        });
        const files = [_]FileRecord{.{ .path = "t.ts", .content = content }};
        var bad_name = [_]Annotation{test_annotation(.execute, case.name)};
        bad_name[0].span = Span.of(content, content[3 .. content.len - 1]);
        var diagnostics: Diagnostics = .{};
        try std.testing.expectError(error.RegistryInvalid, registry_assign(
            registry.allocator,
            &diagnostics,
            &registry,
            &bad_name,
            std.io.null_writer,
        ));
        try expect_errors(&files, &diagnostics, &.{.{
            .kind = case.kind,
            .path = "t.ts",
            .line = 1,
            .column = 4,
            .operation = case.name,
        }});
    }
    try std.testing.expectEqual(@as(?Kind, null), scanner.operation_name_kind("place_order"));
}

// --- Which operations write ---

fn test_handle_may_write(content: []const u8, line_comment: []const u8) bool {
    const function = test_function(content, 1);
    const body = function.body.text(content);
    assert(body.len > 0);
    return handle_may_write(function.header.text(content), body, line_comment);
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
        \\export function handle(ctx) {
        \\  // db.execute("DELETE FROM items", [], {}) was here; worker too; revoke
        \\  const dbname = "db"; const coworker = `worker`; const revoked = "revoke";
        \\  return dbname + coworker + revoked;
        \\}
    , "//"));
}

test "handle_may_write: naming db or worker is a write" {
    try std.testing.expect(test_handle_may_write(
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  db.execute("INSERT INTO items (id) VALUES (?1)", [ctx.id], {});
        \\  return "ok";
        \\}
    , "//"));
    // Passed to a helper: the scanner cannot see what the helper does.
    try std.testing.expect(test_handle_may_write(
        "export function handle(ctx, db) { save(db, ctx); return \"ok\"; }",
        "//",
    ));
    // Dispatch only, no SQL.
    try std.testing.expect(test_handle_may_write(
        "export function handle(ctx, db, worker) { worker.send_email(ctx.id, {}); return \"ok\"; }",
        "//",
    ));
    // A revoke, and no SQL: it writes the framework's table.
    try std.testing.expect(test_handle_may_write(
        "export function handle(ctx) { return { status: \"ok\", session: { revoke: ctx.user } }; }",
        "//",
    ));
    try std.testing.expect(test_handle_may_write(
        "export function handle(ctx) { return { session: { signIn: ctx.user, revoke: true } }; }",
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

test "handle_may_write: the db is what the handle calls it" {
    try std.testing.expect(test_handle_may_write(
        "pub fn handle(ctx: Context, storage: *t.Db) R { storage.execute(sql, .{}); return .{}; }",
        "//",
    ));
    try std.testing.expect(test_handle_may_write(
        "pub fn handle(ctx: &HandleCtx<Data, Rows>, writes: &mut WriteDb) -> Status {\n" ++
            "    writes.execute(SQL, params![1]);\n    Status::Ok\n}",
        "//",
    ));
    try std.testing.expect(test_handle_may_write(
        "pub fn handle(ctx: &HandleCtx<Data, Rows>, mut out: Db) -> Status { save(out); }",
        "//",
    ));
    // Not used, or discarded: a read, under any name.
    for ([_][]const u8{
        "pub fn handle(ctx: Context, _: *t.Db) R { _ = ctx.random.id(\"\"); return .{}; }",
        "pub fn handle(ctx: Context, storage: *t.Db) R { _ = storage; return .{}; }",
        "pub fn handle(ctx: &HandleCtx<Data, Rows>, _db: &mut WriteDb) -> Status { Status::Ok }",
    }) |content| try std.testing.expect(!test_handle_may_write(content, "//"));
}

test "registry_derive_mutations: root, body-less, worker, submitted and unscanned actions" {
    var registry = [_]OperationEntry{
        .{ .name = "root", .value = 0 },
        .{ .name = "list_items", .value = 1 },
        .{ .name = "create_item", .value = 2 },
        .{ .name = "page", .value = 3 },
        .{ .name = "send_email", .value = 4 },
        .{ .name = "gone", .value = 5 },
        .{ .name = "email_sent", .value = 6 },
    };
    const files = [_]CodeRecord{
        .{ .path = "list.ts", .code = "export function handle(_ctx) { return \"ok\"; }" },
        .{
            .path = "create.ts",
            .code = "export function handle(ctx, db) { db.execute(\"X\", [], {}); }",
        },
        // A submitted operation that happens not to write.
        .{ .path = "sent.ts", .code = "export function handle(ctx) { return \"ok\"; }" },
    };
    var annotations = [_]Annotation{
        test_annotation(.execute, "list_items"),
        test_annotation(.execute, "create_item"),
        test_annotation(.execute, "page"),
        test_annotation(.worker, "send_email"),
        test_annotation(.execute, "email_sent"),
    };
    annotations[0].file = "list.ts";
    annotations[0].binding = .{ .function = test_function(files[0].code, 1) };
    annotations[1].file = "create.ts";
    annotations[1].binding = .{ .function = test_function(files[1].code, 1) };
    annotations[2].binding = .skipped;
    annotations[3].file = "email.ts";
    annotations[4].file = "sent.ts";
    annotations[4].binding = .{ .function = test_function(files[2].code, 1) };
    const targets = [_]WorkerTarget{
        .{
            .worker = "send_email",
            .operation = "email_sent",
            .failure = false,
            .site = test_span,
        },
    };

    var reads: [annotations.len]compile_facts_scan.Read = undefined;
    for (&annotations, &reads) |ann, *read| {
        const handle = ann.phase == .execute;
        read.* = .{
            .may_write = handle and
                scanner.operation_may_write(&annotations, &files, ann.operation),
            .asynchronous = false,
            .context_type = null,
        };
    }
    registry_derive_mutations(&registry, &annotations, &reads, &targets);
    try std.testing.expect(!registry[0].mutation); // root
    try std.testing.expect(!registry[1].mutation); // cannot write
    try std.testing.expect(registry[2].mutation); // writes
    try std.testing.expect(!registry[3].mutation); // [handle] with no body
    try std.testing.expect(registry[4].mutation); // worker
    try std.testing.expect(registry[5].mutation); // no handler scanned
    try std.testing.expect(registry[6].mutation); // submitted, whatever it writes

    // A worker is an operation with a [worker] phase in this scan. One
    // with no handler scanned is not known to be one. A submitted one is
    // one a worker names.
    for (registry, 0..) |entry, index| {
        try std.testing.expectEqual(index == 4, entry.worker);
        try std.testing.expectEqual(index == 6, entry.submitted);
    }
}

/// The binding fixture's files (`dte/testdata/binding/`), read
/// as the build reads a project's: `split` across four files under free
/// names, and `pair_a` and `pair_b` in one, `pair_b`'s `[handle]` with
/// no function under it and a decoy `handle` under no annotation.
const test_binding_directory = "src/dte/testdata/binding";
const test_binding_sources = [_]struct { path: []const u8, content: []const u8 }{
    .{
        .path = test_binding_directory ++ "/prelude.zig",
        .content = @embedFile("dte/testdata/binding/prelude.zig"),
    },
    .{
        .path = test_binding_directory ++ "/split_route.zig",
        .content = @embedFile("dte/testdata/binding/split_route.zig"),
    },
    .{
        .path = test_binding_directory ++ "/split_prefetch.zig",
        .content = @embedFile("dte/testdata/binding/split_prefetch.zig"),
    },
    .{
        .path = test_binding_directory ++ "/split_handle.zig",
        .content = @embedFile("dte/testdata/binding/split_handle.zig"),
    },
    .{
        .path = test_binding_directory ++ "/split_render.zig",
        .content = @embedFile("dte/testdata/binding/split_render.zig"),
    },
    .{
        .path = test_binding_directory ++ "/pair.zig",
        .content = @embedFile("dte/testdata/binding/pair.zig"),
    },
};

test "handlers table: what the scanner writes is the fixture's table" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var diagnostics: Diagnostics = .{};
    var files: [test_binding_sources.len]FileRecord = undefined;
    var annotations = std.ArrayList(Annotation).init(arena);
    for (test_binding_sources, &files, 0..) |source, *file, index| {
        file.* = .{ .path = source.path, .content = source.content };
        const errors = try scanner.file_scan(
            arena,
            &diagnostics,
            @intCast(index),
            source.content,
            source.path,
            &annotations,
        );
        try std.testing.expectEqual(@as(u32, 0), errors);
    }
    try expect_errors(&files, &diagnostics, &.{});
    try std.testing.expectEqual(@as(usize, 12), annotations.items.len);

    // As `prelude.zig`'s `Operation`: `root` runs in the sidecar.
    const registry = [_]OperationEntry{
        .{ .name = "root", .value = 0, .mutation = false },
        .{ .name = "split", .value = 1 },
        .{ .name = "pair_a", .value = 2 },
        .{ .name = "pair_b", .value = 3 },
    };
    // The table is written into the fixture's directory, so its imports
    // are the files' names.
    const bindings = try handler_bindings_collect(
        arena,
        annotations.items,
        &registry,
        &.{},
        test_binding_directory,
    );
    try std.testing.expectEqual(@as(usize, 3), bindings.len);
    try std.testing.expect(bindings[2].handle == null);

    var table = std.ArrayList(u8).init(arena);
    try emit_handlers(table.writer(), bindings);
    try std.testing.expectEqualStrings(
        @embedFile("dte/testdata/binding/handlers.zig"),
        table.items,
    );

    // A project with no native handlers: an empty table, which
    // compiles, and every operation runs in the sidecar.
    table.clearRetainingCapacity();
    try emit_handlers(table.writer(), &.{});
    try std.testing.expect(std.mem.endsWith(u8, table.items, "pub const handlers = struct {};\n"));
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
        \\    /// The operation is a worker: it has a [worker] phase, and is run
        \\    /// for a dispatch. A request never runs it. An operation with no
        \\    /// handler in the scan is not known to be one.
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
        \\  db.execute("DELETE FROM items WHERE id = ?1", [ctx.id], { rows: 1 });
        \\  return "archived";
        \\}
    ;
    const statuses = try test_ts_statuses(content);
    // `ok` is always present: every handler can return it.
    try std.testing.expectEqual(@as(u8, 4), statuses.len);
    try std.testing.expect(has_name(&statuses, "ok"));
    try std.testing.expect(has_name(&statuses, "failed"));
    try std.testing.expect(has_name(&statuses, "not_found"));
    try std.testing.expect(has_name(&statuses, "archived"));
}

test "statuses_collect: `ok` first, the rest by name, each once" {
    const op_statuses = [_]OperationStatuses{
        .{ .operation = "get_item", .statuses = &.{ "ok", "not_found" } },
        .{
            .operation = "archive_item",
            .statuses = &.{ "archived", "not_found" },
        },
    };
    var diagnostics: Diagnostics = .{};
    var statuses = try statuses_collect(
        std.testing.allocator,
        &diagnostics,
        &.{},
        &op_statuses,
    );
    defer statuses.deinit();

    try std.testing.expectEqual(@as(u32, 0), diagnostics.errors_total);

    const expected = [_][]const u8{ "ok", "archived", "not_found" };
    try std.testing.expectEqual(expected.len, statuses.items.len);
    for (expected, statuses.items) |name_expected, name| {
        try std.testing.expectEqualStrings(name_expected, name);
    }

    // No handlers at all: `ok` still exists.
    var none = try statuses_collect(std.testing.allocator, &diagnostics, &.{}, &.{});
    defer none.deinit();

    try std.testing.expectEqual(@as(u32, 0), diagnostics.errors_total);

    try std.testing.expectEqual(statuses_framework.len, none.items.len);
}

test "statuses_collect: a status that cannot be an enum field is an error, at its name" {
    const content =
        \\// [handle] .get_item
        \\export function handle(ctx, db) {
        \\  return "1st_try";
        \\  return "2nd_try";
        \\}
        \\
    ;
    const files = [_]FileRecord{.{ .path = "t.ts", .content = content }};
    var handle = test_annotation(.execute, "get_item");
    handle.span = Span.of(content, content[3..std.mem.indexOfScalar(u8, content, '\n').?]);
    handle.binding = .{ .function = test_function(content, 2) };
    const read = try test_ts_statuses(content);
    const read_owned = try read.owned(std.testing.allocator);
    defer std.testing.allocator.free(read_owned);

    const op_statuses = [_]OperationStatuses{.{
        .operation = "get_item",
        .statuses = read_owned,
    }};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const codes = [_]CodeRecord{.{ .path = "t.ts", .code = content }};
    var diagnostics: Diagnostics = .{};
    var statuses = try statuses_collect(
        std.testing.allocator,
        &diagnostics,
        &.{handle},
        try compile_facts_scan.statuses_place(arena.allocator(), &.{handle}, &codes, &op_statuses),
    );
    defer statuses.deinit();

    // Refused at the status's name in the [handle], under its annotation.
    try expect_errors(&files, &diagnostics, &.{ .{
        .kind = .status_name_invalid,
        .path = "t.ts",
        .line = 3,
        .column = 11,
        .operation = "get_item",
    }, .{
        .kind = .status_name_invalid,
        .path = "t.ts",
        .line = 4,
        .column = 11,
        .operation = "get_item",
    } });
}

test "statuses_collect: the status past the limit is an error, at its name" {
    // Statuses `s0` .. `s253`, each returned by a handle of its own: a
    // status is a byte numbered from 1, so 253 with the framework's two
    // is the most, and the 254th passes it.
    const statuses_max = protocol.statuses_max;
    const count = statuses_max - statuses_framework.len + 1;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    var files: [count]FileRecord = undefined;
    var codes: [count]CodeRecord = undefined;
    var annotations: [count]Annotation = undefined;
    var op_statuses: [count]OperationStatuses = undefined;
    for (0..count) |index| {
        const operation = try std.fmt.allocPrint(allocator, "op{d}", .{index});
        const content = try std.fmt.allocPrint(
            allocator,
            "// [handle] .{s}\nexport function handle(ctx, db) {{\n  return \"s{d}\";\n}}\n",
            .{ operation, index },
        );
        const path = try std.fmt.allocPrint(allocator, "s{d}.ts", .{index});
        files[index] = .{ .path = path, .content = content };
        codes[index] = .{ .path = path, .code = content };
        var handle = test_annotation(.execute, operation);
        handle.file = files[index].path;
        handle.file_index = @intCast(index);
        handle.span = Span.of(content, content[3..std.mem.indexOfScalar(u8, content, '\n').?]);
        handle.binding = .{ .function = test_function(content, 2) };
        annotations[index] = handle;
        op_statuses[index] = .{
            .operation = operation,
            .statuses = try (try test_ts_statuses(content)).owned(allocator),
        };
    }
    var diagnostics: Diagnostics = .{};
    var statuses = try statuses_collect(
        std.testing.allocator,
        &diagnostics,
        &annotations,
        try compile_facts_scan.statuses_place(allocator, &annotations, &codes, &op_statuses),
    );
    defer statuses.deinit();

    const last = std.fmt.comptimePrint("s{d}.ts", .{count - 1});
    try expect_errors(&files, &diagnostics, &.{.{
        .kind = .statuses_too_many,
        .path = last,
        .line = 3,
        .column = 11,
        .operation = std.fmt.comptimePrint("op{d}", .{count - 1}),
    }});
}

// --- Route table ---

test "routes: a TypeScript handler's route is in the table, with no handler module" {
    var list_items = test_annotation(.translate, "list_items");
    list_items.file = "src/list_items.ts";
    list_items.route_match = .{
        .method = .get,
        .pattern = "/items",
        .query_params = &.{},
        .span = test_span,
    };
    var get_item = test_annotation(.translate, "get_item");
    get_item.file = "src/handlers/get_item.zig";
    get_item.route_match = .{
        .method = .get,
        .pattern = "/items/:id",
        .query_params = &.{},
        .span = test_span,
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

test "manifest: a sidecar action's queries list each parameter's source" {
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
) @typeInfo(@TypeOf(prefetch_plan)).@"fn".return_type.? {
    const hints: [max_annotation_param_hints]?ParamHint = .{null} ** max_annotation_param_hints;
    return prefetch_plan(allocator, body, literal_body, "//", hints, 0);
}

test "prefetch_plan: a query with no SQL literal is two trips, not no queries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // The SQL is a template literal: no string literal to extract.
    const templated =
        \\{
        \\  const ids = ctx.data.items.map(it => it.product_id);
        \\  return { products: db.queryAll(`SELECT id FROM products WHERE id IN (${ids})`, [...ids]) };
        \\}
    ;
    const plan_templated =
        try test_plan(arena.allocator(), templated, false);
    try std.testing.expect(plan_templated == .two_trips);

    // Asks for nothing: one trip, no queries.
    const nothing = "{ return {}; }";
    const plan_nothing = try test_plan(arena.allocator(), nothing, false);
    try std.testing.expectEqual(@as(usize, 0), plan_nothing.one_trip.len);

    // A literal with parameters the scanner knows: one trip.
    const literal =
        \\{
        \\  const product = db.query("SELECT id FROM products WHERE id = ?1", [ctx.id]);
        \\  return { product };
        \\}
    ;
    const plan_literal = try test_plan(arena.allocator(), literal, false);
    try std.testing.expectEqual(@as(usize, 1), plan_literal.one_trip.len);
    try std.testing.expect(plan_literal.one_trip[0].params[0].source == .id);

    // A literal with a parameter it does not know: two trips.
    const computed =
        \\{
        \\  const rows = db.queryAll("SELECT id FROM products WHERE name LIKE ?1", [q]);
        \\  return { rows };
        \\}
    ;
    try std.testing.expect(try test_plan(arena.allocator(), computed, false) ==
        .two_trips);

    // An arrow that is the object it returns: the same, one trip.
    const arrow = " product: db.query(\"SELECT id FROM products WHERE id = ?1\", [ctx.id]) }";
    const plan_arrow = try test_plan(arena.allocator(), arrow, true);
    try std.testing.expectEqual(@as(usize, 1), plan_arrow.one_trip.len);
    try std.testing.expectEqualStrings("product", plan_arrow.one_trip[0].key);
    try std.testing.expect(plan_arrow.one_trip[0].params[0].source == .id);
}

test "prefetch_plan: ctx.now as it is runs in one trip; arithmetic on it takes two" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // The operation's time, given as it is: the server writes it.
    const as_is =
        \\{
        \\  return { due: db.queryAll("SELECT id FROM jobs WHERE send_at <= ?1", [ctx.now]) };
        \\}
    ;
    const plan = try test_plan(arena.allocator(), as_is, false);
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
        \\    old: db.queryAll("SELECT id FROM jobs WHERE send_at <= ?1", [ctx.now - 86_400_000]),
        \\  };
        \\}
    ;
    try std.testing.expect(try test_plan(arena.allocator(), computed, false) ==
        .two_trips);
}

test "prefetch_plan: ctx.visitor and ctx.user as they are run in one trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Who is asking, given as it is: the server writes both.
    const as_is =
        \\{
        \\  return {
        \\    seen: db.query("SELECT 1 FROM visits WHERE visitor = ?1", [ctx.visitor]),
        \\    account: db.query("SELECT email FROM users WHERE user_id = ?1", [ctx.user]),
        \\  };
        \\}
    ;
    const plan = try test_plan(arena.allocator(), as_is, false);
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
        \\  return { account: db.query("SELECT 1 FROM users WHERE user_id = ?1", [ctx.user + ""]) };
        \\}
    ;
    try std.testing.expect(try test_plan(arena.allocator(), computed, false) ==
        .two_trips);
}

test "prefetch_plan: two trips says why" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const hints: [max_annotation_param_hints]?ParamHint = .{null} ** max_annotation_param_hints;
    const TwoTrips = scanner.TwoTrips;
    const Case = struct { body: []const u8, reason: TwoTrips };
    const cases = [_]Case{
        .{ .reason = .loop, .body = 
        \\{
        \\  const rows = {};
        \\  for (const id of ctx.data.ids) rows[id] = db.query("SELECT id FROM t WHERE id = ?1", [id]);
        \\  return rows;
        \\}
        },
        .{ .reason = .sql_built, .body = 
        \\{ return { rows: db.queryAll(`SELECT id FROM t WHERE id IN (${ctx.data.ids})`, []) }; }
        },
        .{ .reason = .sql_built, .body = 
        \\{
        \\  const sql = "SELECT id FROM t WHERE kind = ?1";
        \\  return { rows: db.queryAll(names[ctx.data.kind], ["users"]) };
        \\}
        },
        .{ .reason = .queries_many, .body = 
        \\{
        \\  return {
        \\    a: db.query("SELECT 1", []), b: db.query("SELECT 2", []), c: db.query("SELECT 3", []),
        \\    d: db.query("SELECT 4", []), e: db.query("SELECT 5", []),
        \\  };
        \\}
        },
        .{ .reason = .parameter, .body = 
        \\{ return { rows: db.queryAll("SELECT id FROM t WHERE name = ?1", [pattern]) }; }
        },
        .{ .reason = .returned_object, .body = 
        \\{
        \\  const rows = db.queryAll("SELECT id FROM t WHERE id = ?1", [ctx.id]);
        \\  return rows;
        \\}
        },
    };
    for (cases) |case| {
        const plan = try prefetch_plan(
            arena.allocator(),
            case.body,
            false,
            "//",
            hints,
            0,
        );
        try std.testing.expect(plan == .two_trips);
        try std.testing.expectEqual(case.reason, plan.two_trips);
    }
    // Every reason says something of its own.
    for (std.enums.values(TwoTrips), 0..) |a, index| {
        try std.testing.expect(scanner.two_trips_reason(a).len > 0);
        for (std.enums.values(TwoTrips)[index + 1 ..]) |b| {
            const other = scanner.two_trips_reason(b);
            try std.testing.expect(!std.mem.eql(u8, scanner.two_trips_reason(a), other));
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
        \\  // db.query("SELECT secret FROM keys", []),
        \\  return {
        \\    // The order, if it is the visitor's.
        \\    order: db.query("SELECT id FROM orders WHERE id = ?1 AND visitor = ?2",
        \\      [ctx.id, // its id
        \\      /* who asks */ ctx.visitor]),
        \\    /* and its lines, return { x } */ lines: db.queryAll(
        \\      "SELECT id FROM lines WHERE order_id = ?1", [ctx.id]), // all of them
        \\  }; // done, for now
        \\}
    ;
    const plan = try test_plan(arena.allocator(), commented, false);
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
        \\      [ctx.id,
        \\      ctx.visitor]),
        \\    lines: db.queryAll("SELECT id FROM lines WHERE order_id = ?1", [ctx.id]),
        \\  };
        \\}
    ;
    const plan_plain = try test_plan(arena.allocator(), plain, false);
    try std.testing.expectEqual(plan.one_trip.len, plan_plain.one_trip.len);
    for (plan.one_trip, plan_plain.one_trip) |a, b| {
        try std.testing.expectEqualStrings(a.sql, b.sql);
        try std.testing.expectEqualStrings(a.key, b.key);
        try std.testing.expectEqual(a.params.len, b.params.len);
    }

    // A comment opener inside a string is text, and a real loop is
    // still a loop.
    const in_string =
        \\{ return { page: db.query("SELECT id FROM pages WHERE url = 'http://x' AND id = ?1", [ctx.id]) }; }
    ;
    const plan_string = try test_plan(arena.allocator(), in_string, false);
    try std.testing.expectEqualStrings(
        "SELECT id FROM pages WHERE url = 'http://x' AND id = ?1",
        plan_string.one_trip[0].sql,
    );
    const looped =
        \\{
        \\  // one query per id
        \\  for (const id of ctx.data.ids) db.query("SELECT id FROM t WHERE id = ?1", [id]);
        \\  return {};
        \\}
    ;
    const plan_looped = try test_plan(arena.allocator(), looped, false);
    try std.testing.expectEqual(scanner.TwoTrips.loop, plan_looped.two_trips);
}

test "two_trips_report: a line for each routed action of two trips, by name" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    var search = test_phase(.prefetch, "search", "h/search.ts", 14);
    search.two_trips = .parameter;
    var create = test_phase(.prefetch, "create_order", "h/create_order.ts", 47);
    create.two_trips = .sql_built;
    // Submitted by a worker: nobody waits for its rows.
    var submitted = test_phase(.prefetch, "order_charged", "h/charge.ts", 9);
    submitted.two_trips = .loop;
    var cron = test_phase(.prefetch, "purge_codes", "h/purge.ts", 9);
    cron.two_trips = .parameter;
    const annotations = [_]Annotation{
        test_phase(.prefetch, "get_order", "h/get_order.ts", 3),
        search,
        test_phase(.translate, "search", "h/search.ts", 5),
        create,
        test_phase(.translate, "create_order", "h/create_order.ts", 40),
        submitted,
        cron,
        test_phase(.prefetch, "native", "h/native.zig", 1),
    };
    try scanner.two_trips_report(std.testing.allocator, report.writer(), &annotations);
    try std.testing.expectEqualStrings(
        "note: nothing to correct: the rows of these are read a little slower, after " ++
            "the handlers are asked which\n" ++
            "  .create_order  " ++ comptime scanner.two_trips_reason(.sql_built) ++
            " (h/create_order.ts:47)\n" ++
            "  .search        " ++ scanner.two_trips_reason(.parameter) ++ " (h/search.ts:14)\n",
        report.items,
    );

    // All one trip: nothing.
    report.clearRetainingCapacity();
    try scanner.two_trips_report(std.testing.allocator, report.writer(), annotations[0..1]);
    try std.testing.expectEqualStrings("", report.items);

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
    var diagnostics: Diagnostics = .{};
    const errors = try scan_file_content(arena, &diagnostics, 0,
        \\// [route] .get_item
        \\// match GET /items/:id
        \\// live
        \\export function route(req) { return { id: req.params.id }; }
        \\// [prefetch] .get_item
        \\export function prefetch(ctx, db) { return {}; }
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
        \\// failed .charge_failed
        \\export async function charge(ctx) { action.charged(ctx.id, {}); }
        \\// [worker] .refund
        \\// timeout 1m
        \\// failed .charge_failed
        \\export async function refund(ctx) {
        \\  action.refunded(ctx.id, {});
        \\  action.charged(ctx.id, {});
        \\}
        \\// [prefetch] .charge_failed
        \\export function prefetch(ctx, db) { return {}; }
        \\// [handle] .charge_failed
        \\export function handle(ctx, db) { return "ok"; }
        \\// [prefetch] .charged
        \\export function prefetch(ctx, db) { return {}; }
        \\// [handle] .charged
        \\export function handle(ctx, db) { return "ok"; }
        \\// [prefetch] .refunded
        \\export function prefetch(ctx, db) { return {}; }
        \\// [handle] .refunded
        \\export function handle(ctx, db) { return "ok"; }
        \\// [cron] .purge
        \\// every 1m
        \\// [prefetch] .purge
        \\export function prefetch(ctx, db) { return {}; }
        \\// [handle] .purge
        \\export function handle(ctx, db) { return "ok"; }
        \\
    , "//", "h/items.ts", &annotations);
    try std.testing.expectEqual(@as(u32, 0), errors);
    // As `worker_targets` reads them: each worker's failure, then the
    // operations its body names, in the order it names them.
    const targets = [_]WorkerTarget{
        test_target("charge", "charge_failed", true),
        test_target("charge", "charged", false),
        test_target("refund", "charge_failed", true),
        test_target("refund", "refunded", false),
        test_target("refund", "charged", false),
    };

    // A query with each number of parameters the server takes, and one
    // of each kind.
    const ServerParam = scanner.ServerParam;
    const one = [_]ServerParam{.path_id};
    const two = [_]ServerParam{ .visitor, .user };
    const every = [_]ServerParam{
        .path_id,
        .{ .path_param = "slug" },
        .{ .body_field = .{ .field = "name", .absent = .null_value } },
        .no_id,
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
    // A native request, its `[handle]` with no function under it.
    try annotations.append(test_phase(.translate, "native", "h/native.zig", 1));
    try annotations.append(test_phase(.prefetch, "native", "h/native.zig", 4));
    var native_handle = test_phase(.execute, "native", "h/native.zig", 9);
    native_handle.binding = .skipped;
    try annotations.append(native_handle);
    try annotations.append(test_phase(.render, "native", "h/native.zig", 10));

    const registry = [_]OperationEntry{
        .{ .name = "root", .value = 0, .mutation = false },
        .{ .name = "get_item", .value = 1, .mutation = false },
        .{ .name = "search", .value = 2, .mutation = false },
        .{ .name = "charge", .value = 3, .worker = true },
        .{ .name = "purge", .value = 5 },
        .{ .name = "native", .value = 6 },
        .{ .name = "tagged", .value = 7 },
        .{ .name = "charge_failed", .value = 8, .submitted = true },
        .{ .name = "charged", .value = 9, .submitted = true },
        .{ .name = "refund", .value = 10, .worker = true },
        .{ .name = "refunded", .value = 11, .submitted = true },
    };
    const statuses = [_][]const u8{ "ok", "not_found" };
    for ([_]?u32{ null, 8_192 }) |body_max| {
        const text = try annotation_emit.project_zig_text(
            arena,
            annotations.items,
            &registry,
            &targets,
            &statuses,
            body_max,
            "framework",
        );
        // The worker tables: each worker's failure, and what its body
        // names in value order, as `zig fmt` spaces none, one and two.
        for ([_][]const u8{
            "pub const worker_failures = [12]?Operation{\n",
            "    .charge_failed, // .charge\n",
            "    .charge_failed, // .refund\n",
            "    null, // not a worker: .charged\n",
            "    null, // unused value 4\n",
            "pub const worker_operations = [12][]const Operation{\n",
            "    &.{.charged}, // .charge\n",
            "    &.{ .charged, .refunded }, // .refund\n",
            "    &.{}, // not a worker: .purge\n",
            "    &.{}, // unused value 4\n",
            "    10000, // .charge\n",
            "    60000, // .refund\n",
        }) |line| {
            try std.testing.expect(std.mem.indexOf(u8, text, line) != null);
        }
        // The lists this test is for are in it.
        try std.testing.expect(std.mem.indexOf(u8, text, ".params = &.{ .{ .source = .visitor") !=
            null);
        try std.testing.expect(std.mem.indexOf(u8, text, ".query_params = &.{ \"q\", \"page\" }") !=
            null);
        try std.testing.expect(std.mem.indexOf(u8, text, "pub const handle = null;\n") != null);

        const source = try arena.dupeZ(u8, text);
        var tree = try std.zig.Ast.parse(arena, source, .zig);
        defer tree.deinit(arena);

        try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
        const formatted = try tree.render(arena);
        try std.testing.expectEqualStrings(formatted, text);

        // And the file as written: the text, then the build's digest.
        const digest_one = try project_file_fmt_expect(arena, text, 0x1);
        try std.testing.expect(std.mem.endsWith(
            u8,
            digest_one,
            "\npub const build_digest: u128 = 0x00000000000000000000000000000001;\n",
        ));
        _ = try project_file_fmt_expect(arena, text, 0x0123456789abcdef0123456789abcdef);
        const packs = annotation_emit.pack_text(true, true);
        const packs_text = try std.mem.concat(arena, u8, &.{ text, packs });
        _ = try project_file_fmt_expect(arena, packs_text, 0x1);
    }
}

test "project_zig_text: what a project does with files is said only where it is so" {
    const packs = "\npub const uses_pack = true;\n";
    const deletes = "\npub const uses_pack_delete = true;\n";
    try std.testing.expectEqualStrings("", annotation_emit.pack_text(false, false));
    const shows = annotation_emit.pack_text(true, false);
    try std.testing.expect(std.mem.indexOf(u8, shows, packs) != null);
    try std.testing.expect(std.mem.indexOf(u8, shows, deletes) == null);
    const both = annotation_emit.pack_text(true, true);
    try std.testing.expect(std.mem.indexOf(u8, both, packs) != null);
    try std.testing.expect(std.mem.indexOf(u8, both, deletes) != null);
}

/// The project file as the scanner writes it, `text` and then the
/// digest, checked to be as `zig fmt` writes it; returned.
fn project_file_fmt_expect(
    arena: std.mem.Allocator,
    text: []const u8,
    digest: u128,
) ![]const u8 {
    var project_file = std.ArrayList(u8).init(arena);
    try project_file.appendSlice(text);
    try annotation_emit.project_zig_digest_write(project_file.writer(), digest);

    const source = try arena.dupeZ(u8, project_file.items);
    var tree = try std.zig.Ast.parse(arena, source, .zig);
    defer tree.deinit(arena);

    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
    const formatted = try tree.render(arena);
    try std.testing.expectEqualStrings(formatted, project_file.items);
    return project_file.items;
}

test "build_digest: its vectors, and each text is framed by its length" {
    // Computed apart from the scanner: SHA-256 in Node, framed as the
    // scanner frames it.
    try std.testing.expectEqual(
        @as(u128, 0xcff7ff522ecf0a8ffe8ca5172b7a24a9),
        annotation_emit.build_digest("project", "{\nmanifest"),
    );
    const digest = annotation_emit.build_digest("project", "{\nmanifest");
    // Another split of other bytes.
    try std.testing.expect(digest != annotation_emit.build_digest("projectm", "{\nanifest"));
    // The same bytes in all, split elsewhere: each text's length is
    // hashed with it, so the digest differs.
    const split_after = annotation_emit.build_digest("project{\n", "{\nmanifest");
    const split_before = annotation_emit.build_digest("project", "{\n{\nmanifest");
    try std.testing.expect(split_after != split_before);
    // The two texts in the other order.
    const forward = annotation_emit.build_digest("{\na", "{\nb");
    const backward = annotation_emit.build_digest("{\nb", "{\na");
    try std.testing.expect(forward != backward);
}

test "build digest: a function or a file renamed changes the manifest and not the project text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const registry = [_]OperationEntry{
        .{ .name = "root", .value = 0, .mutation = false },
        .{ .name = "get_item", .value = 1, .mutation = false },
    };
    const statuses = [_][]const u8{"ok"};
    const sources = [_][]const u8{
        "export function route(req) { return { id: req.params.id }; }\n",
        "export function accept(req) { return { id: req.params.id }; }\n",
        "export function route(req) { return { id: req.params.id }; }\n",
    };
    const paths = [sources.len][]const u8{ "h/items.ts", "h/items.ts", "h/a/shop.ts" };
    var project_texts: [sources.len][]const u8 = undefined;
    var manifests: [sources.len][]const u8 = undefined;
    for (
        sources,
        paths,
        &project_texts,
        &manifests,
    ) |route_source, path, *project_text, *manifest| {
        var annotations = std.ArrayList(Annotation).init(arena);
        const content = try std.mem.concat(arena, u8, &.{
            "// [route] .get_item\n// match GET /items/:id\n",
            route_source,
            "// [prefetch] .get_item\nexport function prefetch(ctx, db) { return {}; }\n",
            "// [handle] .get_item\nexport function handle(ctx) { return \"ok\"; }\n",
            "// [render] .get_item\nexport function render(ctx) { return \"\"; }\n",
        });
        var diagnostics: Diagnostics = .{};
        const errors = try scan_file_content(
            arena,
            &diagnostics,
            0,
            content,
            "//",
            path,
            &annotations,
        );
        try std.testing.expectEqual(@as(u32, 0), errors);
        project_text.* = try annotation_emit.project_zig_text(
            arena,
            annotations.items,
            &registry,
            &.{},
            &statuses,
            null,
            "framework",
        );
        manifest.* = try annotation_emit.manifest_text(arena, annotations.items, &.{}, &.{}, null);
    }
    try std.testing.expectEqualStrings(project_texts[0], project_texts[1]);
    try std.testing.expectEqualStrings(project_texts[0], project_texts[2]);
    try std.testing.expect(!std.mem.eql(u8, manifests[0], manifests[1]));
    try std.testing.expect(!std.mem.eql(u8, manifests[0], manifests[2]));
    try std.testing.expect(std.mem.indexOf(u8, manifests[1], "\"function\": \"accept\"") != null);
    const digest_route = annotation_emit.build_digest(project_texts[0], manifests[0]);
    const digest_accept = annotation_emit.build_digest(project_texts[1], manifests[1]);
    try std.testing.expect(digest_route != digest_accept);
    const digest_other = annotation_emit.build_digest(project_texts[2], manifests[2]);
    try std.testing.expect(digest_route != digest_other);

    // The manifest as written: the digest on the second line, the
    // manifest hashed once that line is taken out.
    const manifest_file = try annotation_emit.manifest_file_text(
        arena,
        manifests[1],
        digest_accept,
    );
    try std.testing.expect(std.mem.startsWith(u8, manifest_file, "{\n  \"build_digest\": \""));
    const digest_line_end = std.mem.indexOfScalarPos(u8, manifest_file, 2, '\n').? + 1;
    const manifest_hashed = try std.mem.concat(arena, u8, &.{
        manifest_file[0..2],
        manifest_file[digest_line_end..],
    });
    try std.testing.expectEqualStrings(manifests[1], manifest_hashed);
}

// --- Following `route` ---

fn test_route_trace(arena: std.mem.Allocator, body: []const u8, pattern: []const u8) RouteTrace {
    return route_trace_ts(arena, body, "req", pattern_path_params(arena, pattern), &.{});
}

fn test_route_trace_query(arena: std.mem.Allocator, body: []const u8) RouteTrace {
    return route_trace_ts(arena, body, "req", &.{"id"}, &.{ "q", "id", "toString" });
}

test "route trace: the shapes the example app's routes take" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const expectEqualStrings = std.testing.expectEqualStrings;
    const expect = std.testing.expect;

    // The id is the path's; no data returned.
    const by_path = test_route_trace(arena,
        \\  return { id: req.params.id };
    , "/products/:id");
    try expectEqualStrings("id", by_path.id.path_param);
    try expect(by_path.body.fields.len == 0);

    // Nothing returned: no id, and no data: `ctx.data` is `{}`,
    // never the request's body, so no field of it is the request's.
    const nothing = test_route_trace(arena, "  return {};", "/products");
    try expect(nothing.id == .no_id);
    try expect(nothing.body.fields.len == 0);
    try expect(nothing.field("name") == .unknown);

    try expect(test_route_trace(arena, "  return { id: null };", "/products").id == .no_id);

    // The id is in the body, null when absent; a guard returns null.
    const by_body = test_route_trace(arena,
        \\  const parsed = JSON.parse(req.body || "{}");
        \\  const name = String(parsed.name || "");
        \\  if (name.length === 0) return null;
        \\  const id = parsed.id ?? null;
        \\  return {
        \\    id,
        \\    data: {
        \\      id, name,
        \\      price_cents: Number(parsed.price_cents ?? 0),
        \\    },
        \\  };
    , "/products");
    try expectEqualStrings("id", by_body.id.body_field.field);
    try expect(by_body.id.body_field.absent == .null_value);
    try expectEqualStrings("name", by_body.field("name").body_field.field);
    try expect(by_body.field("name").body_field.absent == .empty);
    // Number(...) is not followed, and a field `route` did not return
    // is not guessed at.
    try expect(by_body.field("price_cents") == .unknown);
    try expect(by_body.field("description") == .unknown);

    // A body field that is another path parameter, and no id.
    const by_sub = test_route_trace(arena,
        \\  return { data: { target_id: req.params.sub_id, quantity } };
    , "/products/:id/transfer-inventory/:sub_id");
    try expect(by_sub.id == .no_id);
    try expectEqualStrings("sub_id", by_sub.field("target_id").path_param);
    try expect(by_sub.field("quantity") == .unknown);

    // `body`, the key's name before `data`, is not read as it.
    const old_key = test_route_trace(arena,
        \\  return { id: req.params.id, body: { target_id: req.params.id } };
    , "/products/:id");
    try expect(old_key.body.fields.len == 0);
    try expect(old_key.field("target_id") == .unknown);
}

test "route trace: a body parsed in a try, its catch turning the request away" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const settled = test_route_trace(arena,
        \\  let parsed;
        \\  try { parsed = JSON.parse(req.body || "{}"); } catch { return null; }
        \\  if (parsed === null || typeof parsed !== "object") return null;
        \\  const id = parsed.id ?? null;
        \\  return { id, data: { id, name: String(parsed.name || "") } };
    , "/products");
    try std.testing.expectEqualStrings("id", settled.id.body_field.field);
    try std.testing.expectEqualStrings("name", settled.field("name").body_field.field);

    // Given twice, or a field of something else: not followed.
    const twice = test_route_trace(arena,
        \\  let parsed;
        \\  try { parsed = JSON.parse(req.body); } catch { parsed = {}; }
        \\  return { id: parsed.id ?? null };
    , "/products");
    try std.testing.expect(twice.id == .unknown);
    const member = test_route_trace(arena,
        \\  let parsed;
        \\  req.parsed = JSON.parse(req.body);
        \\  return { id: parsed.id ?? null };
    , "/products");
    try std.testing.expect(member.id == .unknown);
}

test "route trace: a shape that is not followed is unknown, never guessed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const expect = std.testing.expect;

    // Two object returns: which one applies depends on the request.
    const two = test_route_trace(arena,
        \\  if (req.params.id) return { id: req.params.id };
        \\  return { id: null };
    , "/products/:id");
    try expect(two.id == .unknown);
    try expect(two.body == .unknown);

    // The result is built elsewhere.
    try expect(test_route_trace(arena, "  return build(req);", "/products").id == .unknown);

    // A spread could carry an id.
    try expect(test_route_trace(arena, "  return { ...base };", "/products").id == .unknown);

    // A name the route does not declare is neither a path nor a query
    // parameter.
    const query = test_route_trace(arena,
        \\  const q = req.params.q || "";
        \\  return { data: { query: q } };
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
        \\  return { id: req.params.id, data: parsed };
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

test "route trace: a declared query parameter, as it is or with ?? or || and a string" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const expect = std.testing.expect;
    const expectEqualStrings = std.testing.expectEqualStrings;

    const trace = test_route_trace_query(arena,
        \\  const given = req.params.q ?? 'none';
        \\  return { data: {
        \\    plain: req.params.q,
        \\    given,
        \\    filled: String(req.params.q || "a \x62"),
        \\    other: req.params.q || "",
        \\  } };
    );
    const plain = trace.field("plain").query_param;
    try expectEqualStrings("q", plain.name);
    try expect(plain.absent == .null_value);
    const given = trace.field("given").query_param;
    try expect(given.absent == .fallback);
    try expectEqualStrings("none", given.fallback);
    // The fallback decoded as JavaScript reads it.
    const filled = trace.field("filled").query_param;
    try expect(filled.absent == .fallback_or_empty);
    try expectEqualStrings("a b", filled.fallback);
    try expectEqualStrings("", trace.field("other").query_param.fallback);

    // `?? null`: NULL when it is absent, a query parameter or a field
    // of the body.
    const nulled = test_route_trace_query(arena,
        \\  const parsed = JSON.parse(req.body || "{}");
        \\  return { data: { q: req.params.q ?? null, note: parsed.note ?? null } };
    );
    try expect(nulled.field("q").query_param.absent == .null_value);
    try expectEqualStrings("q", nulled.field("q").query_param.name);
    try expect(nulled.field("note").body_field.absent == .null_value);
    try expectEqualStrings("note", nulled.field("note").body_field.field);

    // Not followed: a fallback that is not one string, a template with
    // a substitution, a name of a path parameter too, a name every
    // object has, String() with no fallback, a fallback stacked on a
    // const.
    const not_followed = test_route_trace_query(arena,
        \\  const q = req.params.q || "";
        \\  return { data: {
        \\    number: req.params.q || 0,
        \\    joined: req.params.q ?? "a" + "b",
        \\    template: req.params.q ?? `${x}`,
        \\    id: req.params.id,
        \\    member: req.params.toString,
        \\    stringified: String(req.params.q),
        \\    stacked: q ?? "x",
        \\    string_of_null: String(req.params.q ?? null),
        \\    empty_is_null: req.params.q || null,
        \\  } };
    );
    for ([_][]const u8{
        "number",      "joined",  "template",       "id",            "member",
        "stringified", "stacked", "string_of_null", "empty_is_null",
    }) |name| {
        errdefer std.debug.print("field {s}\n", .{name});
        try expect(not_followed.field(name) == .unknown);
    }

    // A query parameter is no id: the server does not read one from it.
    const queries = [_]PrefetchQuery{.{
        .sql = "SELECT 1",
        .mode = .query,
        .params = &.{.{ .source = .id, .field = "", .int_val = 0 }},
        .key = "a",
    }};
    const as_id = test_route_trace_query(arena, "  return { id: req.params.q };");
    try expect(as_id.id == .query_param);
    try expect(server_queries(arena, &queries, &as_id) == null);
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
    const header = test_function(source, 1).header.text(source);
    try std.testing.expectEqualStrings("_request", route_request_name(header).?);
    try std.testing.expect(route_request_name("export function route() ") == null);
    // An arrow's parameter list, its parentheses written.
    const arrow = "export const route = (req) => ";
    try std.testing.expectEqualStrings("req", route_request_name(arrow).?);
    try std.testing.expect(route_request_name("export const route = req => ") == null);
}

// --- What a sidecar handler's prefetch may be ---

const test_prefetch_header = "export function prefetch(ctx: PrefetchContext, db: PrefetchDb) ";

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
        \\  return { order: db.query("SELECT id, total FROM orders WHERE id = ?1", [ctx.id]) };
    ));
    const three = "source:query target:query all:query_all ";
    try std.testing.expectEqualStrings(three, try test_prefetch_keys(
        \\  const like = `%${ctx.data.q}%`; // db.query( in a comment is no query
        \\  return {
        \\    source: db.query("SELECT a, b FROM t WHERE x IN (?1, ?2)", [ctx.id, like]),
        \\    /* target: the other one */
        \\    target: db.query("SELECT ')' FROM t", []),
        \\    all: db.queryAll("SELECT id FROM t LIMIT ?1", [50]),
        \\  };
    ));
    // Held in a name first, returned by that name or another.
    try std.testing.expectEqualStrings("first:query rest:query_all ", try test_prefetch_keys(
        \\  const first = db.query("SELECT 1", []);
        \\  const rows = db.queryAll("SELECT 2", []);
        \\  return { first, rest: rows };
    ));
    try std.testing.expectEqualStrings("a:query b:query ", try test_prefetch_keys(
        \\  const a = db.query("SELECT 1", []);
        \\  return ({ a, b: db.query("SELECT 2", []) });
    ));
    // Nothing to read.
    try std.testing.expectEqualStrings("", try test_prefetch_keys("  return {};"));
    try std.testing.expectEqualStrings("", try test_prefetch_keys(""));
}

test "prefetch_declared: an arrow that is the object it returns" {
    const header = "export const prefetch = (ctx: PrefetchContext, db: PrefetchDb) => (";
    const declared = try prefetch_declared(header,
        \\ order: db.query("SELECT id FROM orders WHERE id = ?1", [ctx.id]),
        \\  items: db.queryAll("SELECT id FROM items", []) }
    , "//");
    try std.testing.expectEqual(@as(u8, 2), declared.count);
    try std.testing.expectEqualStrings("order", declared.keys[0].key);
    try std.testing.expectEqual(PrefetchMode.query_all, declared.keys[1].mode);
    // Nothing to read.
    try std.testing.expectEqual(@as(u8, 0), (try prefetch_declared(header, " }", "//")).count);
    // The same rules: a value that is not a query, and a query not returned.
    try std.testing.expectError(error.ValueNotAQuery, prefetch_declared(
        header,
        " a: db.query(\"SELECT 1\", []), b: 7 }",
        "//",
    ));
    try std.testing.expectError(error.Async, prefetch_declared(
        "export const prefetch = async (ctx, db) => (",
        " a: db.query(\"SELECT 1\", []) }",
        "//",
    ));
}

test "prefetch parameters: `ctx` then `db`, or fewer; any other name is refused" {
    const named = [_][]const u8{
        "export function prefetch(ctx: PrefetchContext, db: PrefetchDb) ",
        "export function prefetch(ctx, db): Record<string, PrefetchQuery> ",
        "export const prefetch = (ctx: PrefetchContext, db: PrefetchDb) => (",
        "export const prefetch = async (ctx, db) => (",
        "export function prefetch(\n  ctx: PrefetchContext,\n  db: PrefetchDb,\n) ",
        "export function prefetch(ctx: Record<string, unknown>, db) ",
        "export function prefetch(ctx: { id: string, now: number }, db: PrefetchDb) ",
        "export function prefetch(ctx: (a: number, b: number) => void, db) ",
        "export function prefetch(ctx) ",
        "export function prefetch() ",
        "export const prefetch = ctx => (",
        "export const prefetch = async ctx => (",
    };
    for (named) |header| {
        try std.testing.expect(body_checks.prefetch_parameter_misnamed(header) == null);
    }

    // The old names, another name, an underscore, a pattern, a rest, a
    // third parameter and the two swapped: the place is the parameter.
    const function = "export function prefetch";
    try test_misnamed(function ++ "(msg: Message, db: PrefetchDb) ", "msg: Message");
    try test_misnamed(function ++ "(_msg, _db) ", "_msg");
    try test_misnamed(function ++ "(ctx, _db) ", "_db");
    try test_misnamed(function ++ "(context, db) ", "context");
    try test_misnamed(function ++ "({ id }: PrefetchContext, db) ", "{ id }: PrefetchContext");
    try test_misnamed(function ++ "(ctx, ...rest) ", "...rest");
    try test_misnamed(function ++ "(ctx, db, extra) ", "extra");
    try test_misnamed(function ++ "(db, ctx) ", "db");
    try test_misnamed(function ++ "(ctx: Record<string, unknown>, d) ", "d");
    try test_misnamed(function ++ "(, db) ", ",");
    try test_misnamed("export const prefetch = (msg, db) => (", "msg");
    try test_misnamed("export const prefetch = msg => (", "msg");
}

fn test_misnamed(header: []const u8, at: []const u8) !void {
    const span = body_checks.prefetch_parameter_misnamed(header) orelse return error.NotRefused;
    try std.testing.expectEqualStrings(at, header[span.start..span.end]);
}

test "prefetch_declared: async, and every other way to wait, is refused" {
    const body = "  return { a: db.query(\"SELECT 1\", []) };";
    try std.testing.expectError(error.Async, prefetch_declared(
        "export async function prefetch(ctx: PrefetchContext, db: PrefetchDb) ",
        body,
        "//",
    ));
    try std.testing.expectError(error.Async, prefetch_declared(
        "export const prefetch = async (ctx: PrefetchContext, db: PrefetchDb) => ",
        body,
        "//",
    ));
    try std.testing.expectError(error.Async, prefetch_declared(
        "export function prefetch(ctx: Msg, db: Db): Promise<unknown> ",
        body,
        "//",
    ));
    // The word in a comment above the function is not the keyword.
    _ = try prefetch_declared("// not async\nexport function prefetch(ctx, db) ", body, "//");

    try std.testing.expectError(error.Waits, test_prefetch_keys(
        \\  const a = await db.query("SELECT 1", []);
        \\  return { a };
    ));
    try std.testing.expectError(error.Waits, test_prefetch_keys(
        \\  const load = async () => db.query("SELECT 1", []);
        \\  return { a: load() };
    ));
    try std.testing.expectError(error.Waits, test_prefetch_keys(
        "  return Promise.resolve({ a: db.query(\"SELECT 1\", []) });",
    ));
    try std.testing.expectError(error.Waits, test_prefetch_keys(
        "  return helper(db).then((rows) => ({ rows }));",
    ));
    // Said in a comment or a string, it is not done.
    try std.testing.expectEqualStrings("a:query ", try test_prefetch_keys(
        \\  // no await here: the server reads it
        \\  return { a: db.query("SELECT 'await', 'then' FROM t", []) };
    ));
}

test "prefetch_declared: an arrow's header ends at its `=>`" {
    // A prefetch that is an arrow whose body is an expression, not the
    // object it returns. Its header ends at the `=>`, not in the next
    // function, an async worker.
    const content =
        \\// [prefetch] .charge
        \\export const prefetch = (ctx: PrefetchContext, db: PrefetchDb) => none;
        \\
        \\// [worker] .charge
        \\export async function charge(ctx: WorkerContext): Promise<unknown> {
        \\  return {};
        \\}
    ;
    const bound = test_function(content, 1);
    const header = bound.header.text(content);
    const declared = try prefetch_declared(header, bound.body.text(content), "//");
    try std.testing.expectEqual(@as(u8, 0), declared.count);
    try std.testing.expectEqualStrings(
        "export const prefetch = (ctx: PrefetchContext, db: PrefetchDb) => ",
        header,
    );
    try std.testing.expectEqualStrings("none", bound.body.text(content));
}

test "prefetch_queries_named: the server's names are the sidecar's, in the order of the calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // As `return { b, a }` reads: the names in the order returned.
    const queries = [_]PrefetchQuery{
        .{ .sql = "SELECT 1", .mode = .query, .key = "b", .params = &.{} },
        .{ .sql = "SELECT 2", .mode = .query_all, .key = "a", .params = &.{} },
    };
    const keys = [_]body_checks.PrefetchKey{
        .{ .key = "a", .mode = .query },
        .{ .key = "b", .mode = .query_all },
    };
    const named = (try body_checks.prefetch_queries_named(arena.allocator(), &queries, &keys)).?;
    try std.testing.expectEqualStrings("a", named[0].key);
    try std.testing.expectEqualStrings("SELECT 1", named[0].sql);
    try std.testing.expectEqualStrings("b", named[1].key);
    try std.testing.expectEqualStrings("SELECT 2", named[1].sql);

    // The two did not read the same: another kind, number or name.
    for ([_][]const body_checks.PrefetchKey{
        &.{ keys[1], keys[0] },
        keys[0..1],
        &.{ keys[0], .{ .key = "c", .mode = .query_all } },
    }) |other| {
        const read = try body_checks.prefetch_queries_named(arena.allocator(), &queries, other);
        try std.testing.expectEqual(null, read);
    }
}

test "prefetch_declared: what is returned is the queries, each once" {
    // In the order they are made, whatever order they are returned in.
    try std.testing.expectEqualStrings("target:query source:query_all ", try test_prefetch_keys(
        \\  const target = db.query("SELECT 2", []);
        \\  const source = db.queryAll("SELECT 1", []);
        \\  return { source, target };
    ));
    try std.testing.expectEqualStrings("a:query b:query ", try test_prefetch_keys(
        \\  const a = db.query("SELECT 1", []);
        \\  return { b: db.query("SELECT 2", []), a };
    ));
    try std.testing.expectError(error.QueryReturnedTwice, test_prefetch_keys(
        \\  const a = db.query("SELECT 1", []);
        \\  return { a, again: a };
    ));
    try std.testing.expectError(error.QueryNotReturned, test_prefetch_keys(
        \\  const a = db.query("SELECT 1", []);
        \\  const unused = db.query("SELECT 2", []);
        \\  return { a };
    ));
    try std.testing.expectError(error.ValueNotAQuery, test_prefetch_keys(
        "  return { a: db.query(\"SELECT 1\", []), limit: 50 };",
    ));
    try std.testing.expectError(error.ValueNotAQuery, test_prefetch_keys(
        \\  const rest = { limit: 50 };
        \\  return { a: db.query("SELECT 1", []), ...rest };
    ));
    try std.testing.expectError(error.ValueNotAQuery, test_prefetch_keys(
        "  return { a: other.query(\"SELECT 1\"), b: db.query(\"SELECT 2\", []) };",
    ));
    try std.testing.expectError(error.ReturnsNoLiteral, test_prefetch_keys(
        \\  const queries = {};
        \\  queries.a = db.query("SELECT 1", []);
        \\  return queries;
    ));
    try std.testing.expectError(error.ReturnsNoLiteral, test_prefetch_keys(
        "  db.query(\"SELECT 1\", []);",
    ));
    try std.testing.expectError(error.ReturnsMore, test_prefetch_keys(
        \\  if (!ctx.id) return {};
        \\  return { a: db.query("SELECT 1", []) };
    ));

    var many = std.ArrayList(u8).init(std.testing.allocator);
    defer many.deinit();

    try many.appendSlice("  return {");
    for (0..prefetch_declared_max) |index| {
        try many.writer().print(" k{d}: db.query(\"SELECT 1\", []),", .{index});
    }
    const length_at_limit = many.items.len;
    try many.appendSlice(" };");
    const declared = try prefetch_declared(test_prefetch_header, many.items, "//");
    try std.testing.expectEqual(@as(u8, prefetch_declared_max), declared.count);
    many.shrinkRetainingCapacity(length_at_limit);
    try many.appendSlice(" one_more: db.query(\"SELECT 1\", []), };");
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

    // An arrow whose body is an expression: its header ends at the
    // `=>`, not in the next function, an async worker.
    const content =
        \\// [render] .charge
        \\export const render = (ctx: RenderContext) => "";
        \\
        \\// [worker] .charge
        \\export async function charge(ctx: WorkerContext, db: ReadDb): Promise<unknown> {
        \\  return {};
        \\}
    ;
    const bound = test_function(content, 1).header.text(content);
    try std.testing.expect(std.mem.indexOf(u8, bound, "async function charge") == null);
    try std.testing.expect(!declaration_async(bound, "//"));
}

test "synchronous_kind: one kind per phase, each saying what to do instead" {
    try std.testing.expectEqual(build_diagnostic.Kind.route_async, synchronous_kind(.translate));
    try std.testing.expectEqual(build_diagnostic.Kind.handle_async, synchronous_kind(.execute));
    try std.testing.expectEqual(build_diagnostic.Kind.render_async, synchronous_kind(.render));
    for ([_]Phase{ .translate, .execute, .render }) |phase| {
        const text = build_diagnostic.text_of(synchronous_kind(phase));
        try std.testing.expectEqualStrings("async", text.label);
        try std.testing.expect(std.mem.indexOf(u8, text.help, "remove `async`") != null);
    }
    const handle = build_diagnostic.text_of(synchronous_kind(.execute));
    try std.testing.expect(std.mem.indexOf(u8, handle.help, "belongs in a [worker]") != null);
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

/// `nondeterminism_check` refuses exactly `expected` in one TypeScript
/// file, `file.ts`, which scans with no error.
fn test_nondeterminism_check(content: []const u8, expected: []const Expected) !void {
    var annotations = std.ArrayList(Annotation).init(std.testing.allocator);
    defer free_test_scan(&annotations);

    var scanned: Diagnostics = .{};
    _ = try scan_file_content(
        std.testing.allocator,
        &scanned,
        0,
        content,
        "//",
        "file.ts",
        &annotations,
    );
    const files = [_]FileRecord{.{ .path = "file.ts", .content = content }};
    const code: CodeRecord = .{ .path = "file.ts", .code = content };
    try expect_errors(&files, &scanned, &.{});

    var diagnostics: Diagnostics = .{};
    nondeterminism_check(&diagnostics, 0, code, annotations.items);
    try expect_errors(&files, &diagnostics, expected);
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
        "const q = prefetch(ctx);",
        "const o = fetchOrder(1); const f = refetch(2); const s = mySetTimeout(f);",
        "const o = order.fetch(1); const p = api . fetch(2);",
        "const d = new Date(ctx.now); const e = new Date(row.created_at * 1000);",
        "const u = Date.UTC(2026, 1, 1); const p = Date.parse(text); let d: Date;",
        "const then = 1; const x = order.await; const r = obj.random();",
        "// Date.now(), Math.random(), fetch(url), await x, p.then(f)",
        "/* setTimeout(f, 10) and new Promise(r) */",
        "const a = \"fetch(url) await Date.now()\"; const b = 'setTimeout(f)';",
        "db.query(\"SELECT fetch(x), random() FROM t WHERE then = ?1\", [ctx.id]);",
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

test "nondeterminism: refused in a handle and a render, at what it calls" {
    try test_nondeterminism_check(
        \\// [route] .a
        \\export function route(req) {
        \\  return { id: crypto.randomUUID() };
        \\}
        \\// [prefetch] .a
        \\export function prefetch(ctx) {
        \\  setTimeout(f, 1);
        \\  return { a: db.query("SELECT 1 WHERE x = ?1", [ctx.id]) };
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
    , &.{
        .{
            .kind = .randomness_unseeded,
            .path = "file.ts",
            .line = 3,
            .column = 16,
            .operation = "a",
        },
        .{ .kind = .handler_waits, .path = "file.ts", .line = 7, .column = 3, .operation = "a" },
        .{
            .kind = .randomness_unseeded,
            .path = "file.ts",
            .line = 12,
            .column = 7,
            .operation = "a",
        },
        .{ .kind = .clock_read, .path = "file.ts", .line = 17, .column = 16, .operation = "a" },
        .{
            .kind = .outside_reached,
            .path = "file.ts",
            .line = 17,
            .column = 36,
            .operation = "a",
        },
    });

    // Each form, in a handle and in a render: one error, at the form.
    const forms = [_]struct { code: []const u8, kind: build_diagnostic.Kind, column: u32 = 13 }{
        .{ .code = "await x", .kind = .handler_waits },
        .{ .code = "Date.now()", .kind = .clock_read },
        .{ .code = "new Date()", .kind = .clock_read },
        .{ .code = "Date()", .kind = .clock_read },
        .{ .code = "performance.now()", .kind = .clock_read },
        .{ .code = "Math.random()", .kind = .randomness_unseeded },
        .{ .code = "crypto.randomUUID()", .kind = .randomness_unseeded },
        .{ .code = "fetch(u)", .kind = .outside_reached },
        .{ .code = "crypto.getRandomValues(b)", .kind = .randomness_unseeded },
        .{ .code = "setTimeout(f)", .kind = .handler_waits },
        .{ .code = "setInterval(f)", .kind = .handler_waits },
        .{ .code = "setImmediate(f)", .kind = .handler_waits },
        .{ .code = "queueMicrotask(f)", .kind = .handler_waits },
        .{ .code = "p.then(f)", .kind = .handler_waits, .column = 15 },
        .{ .code = "new Promise(f)", .kind = .handler_waits },
    };
    for (forms) |form| {
        for ([_][]const u8{ "handle(ctx, db)", "render(ctx)" }) |function| {
            var content: [256]u8 = undefined;
            const phase = function[0..std.mem.indexOfScalar(u8, function, '(').?];
            const source = try std.fmt.bufPrint(
                &content,
                "// [{s}] .a\nexport function {s} {{\n  const x = {s};\n  return \"ok\";\n}}\n",
                .{ phase, function, form.code },
            );
            try test_nondeterminism_check(source, &.{.{
                .kind = form.kind,
                .path = "file.ts",
                .line = 3,
                .column = form.column,
                .operation = "a",
            }});
        }
    }
}

test "nondeterminism: a prefetch's waits are its contract's, a worker's are its own" {
    // `await` in a prefetch: `prefetch_declared` refuses it, with its
    // own kind; this check says nothing more.
    try test_nondeterminism_check(
        \\// [prefetch] .a
        \\export function prefetch(ctx) {
        \\  const p = new Promise(f); p.then(g);
        \\  return { a: await db.query("SELECT 1 WHERE x = ?1", [ctx.id]) };
        \\}
    , &.{});
    try test_nondeterminism_check(
        \\// [worker] .charge
        \\// timeout 30s
        \\// failed .charge_failed
        \\export async function charge(ctx, db) {
        \\  const row = await db.query("SELECT 1 WHERE x = ?1", [ctx.id]);
        \\  await new Promise((resolve) => setTimeout(resolve, 10));
        \\  const answer = await fetch(`https://example.com/${ctx.id}?t=${Date.now()}`);
        \\  return answer.json().then((x) => x);
        \\}
    , &.{});
}

test "nondeterminism: every handler of the example passes, its workers included" {
    const allocator = std.testing.allocator;
    var dir = try std.fs.cwd().openDir("examples/ecommerce-ts/src", .{ .iterate = true });
    defer dir.close();

    var files: u32 = 0;
    var workers_waiting: u32 = 0;
    var iterator = dir.iterate();
    while (try iterator.next()) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".ts")) continue;
        const content = try dir.readFileAlloc(allocator, entry.name, 1024 * 1024);
        defer allocator.free(content);

        try test_nondeterminism_check(content, &.{});
        files += 1;
        if (std.mem.indexOf(u8, content, "// [worker]") != null and
            std.mem.indexOf(u8, content, "await new Promise") != null)
        {
            workers_waiting += 1;
        }
    }
    try std.testing.expect(files >= 26);
    // The three workers wait: their exemption is what lets them pass.
    try std.testing.expectEqual(@as(u32, 3), workers_waiting);
}

test "function header: from the declaration to the body, types and all" {
    const content =
        \\// [route] .get_thing
        \\export function route(req: Req): Result | null { return {}; }
        \\
        \\// [prefetch] .get_thing
        \\export async function prefetch(ctx: { id: string }, db: Db): Promise<{ a: number }> {
        \\  return {};
        \\}
    ;
    const header = test_function(content, 4).header.text(content);
    try std.testing.expect(std.mem.startsWith(u8, header, "export async function prefetch"));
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

/// What the walk gives a directive's take: `line` under the annotation
/// `[phase] .operation`, the file's first line, both written into
/// `buffer`, the file's content.
fn test_directive_context(
    buffer: []u8,
    phase: Phase,
    operation: []const u8,
    line: []const u8,
) DirectiveContext {
    const content = std.fmt.bufPrint(buffer, "// [{s}] .{s}\n{s}\n", .{
        user_phase_name(phase),
        operation,
        line,
    }) catch unreachable;
    const annotation_end = std.mem.indexOfScalar(u8, content, '\n').?;
    return .{
        .file = 0,
        .content = content,
        .line = content[annotation_end + 1 .. content.len - 1],
        .phase = phase,
        .annotation = .{ .start = 3, .end = @intCast(annotation_end) },
    };
}

/// A timeout directive's take, under `[phase] .process_image`. Returns
/// the file's content, `src/process_image.ts`.
fn test_timeout_take(
    buffer: []u8,
    diagnostics: *Diagnostics,
    phase: Phase,
    line: []const u8,
    pending: *PendingTimeout,
) []const u8 {
    const context = test_directive_context(buffer, phase, "process_image", line);
    const directive = parse_timeout_directive(context.line, "//").?;
    timeout_directive_take(diagnostics, context, directive, pending);
    return context.content;
}

fn test_timeout_expect(content: []const u8, diagnostics: *const Diagnostics, kind: ?Kind) !void {
    const files = [_]FileRecord{.{ .path = "src/process_image.ts", .content = content }};
    const refused = kind orelse return expect_errors(&files, diagnostics, &.{});
    // A timeout that is not one is refused at its text; a directive
    // that cannot be there, at the whole comment.
    const at_text = switch (refused) {
        .worker_timeout_repeated => false,
        else => true,
    };
    try expect_errors(&files, diagnostics, &.{.{
        .kind = refused,
        .path = "src/process_image.ts",
        .line = 2,
        .column = if (at_text) "// timeout ".len + 1 else 1,
        .operation = "process_image",
    }});
}

test "timeout_kind: one kind per way a timeout is not one" {
    try std.testing.expectEqual(Kind.worker_timeout_not_a_duration, scanner.timeout_kind(
        error.NotADuration,
    ));
    try std.testing.expectEqual(Kind.worker_timeout_unit, scanner.timeout_kind(error.Unit));
    try std.testing.expectEqual(Kind.worker_timeout_zero, scanner.timeout_kind(error.Zero));
    try std.testing.expectEqual(Kind.worker_timeout_too_long, scanner.timeout_kind(error.OverMax));
}

test "timeout directive: the build refuses each, at what is wrong" {
    var buffer: [256]u8 = undefined;
    const cases = [_]struct { line: []const u8, kind: Kind }{
        .{ .line = "// timeout 2 m", .kind = .worker_timeout_not_a_duration },
        .{ .line = "// timeout 500ms", .kind = .worker_timeout_unit },
        .{ .line = "// timeout 0s", .kind = .worker_timeout_zero },
        .{ .line = "// timeout 1h", .kind = .worker_timeout_unit },
        .{ .line = "// timeout 20m", .kind = .worker_timeout_too_long },
    };
    for (cases) |case| {
        var pending: PendingTimeout = .{};
        var diagnostics: Diagnostics = .{};
        const content = test_timeout_take(&buffer, &diagnostics, .worker, case.line, &pending);
        try test_timeout_expect(content, &diagnostics, case.kind);
        try std.testing.expect(pending.timeout_ms == null);
    }

    // Given twice: the second is refused, also after a first refused.
    var pending: PendingTimeout = .{};
    var diagnostics: Diagnostics = .{};
    var content = test_timeout_take(&buffer, &diagnostics, .worker, "// timeout 2m", &pending);
    try test_timeout_expect(content, &diagnostics, null);
    try std.testing.expectEqual(@as(?u32, 120_000), pending.timeout_ms);
    content = test_timeout_take(&buffer, &diagnostics, .worker, "// timeout 5m", &pending);
    try test_timeout_expect(content, &diagnostics, .worker_timeout_repeated);
    try std.testing.expectEqual(@as(?u32, 120_000), pending.timeout_ms);

    pending = .{};
    diagnostics = .{};
    content = test_timeout_take(&buffer, &diagnostics, .worker, "// timeout soon", &pending);
    try test_timeout_expect(content, &diagnostics, .worker_timeout_not_a_duration);
    diagnostics = .{};
    content = test_timeout_take(&buffer, &diagnostics, .worker, "// timeout 2m", &pending);
    try test_timeout_expect(content, &diagnostics, .worker_timeout_repeated);
}

test "scan: a worker's timeout is read, once, and only after [worker]" {
    {
        var result = try test_scan_ts(
            \\// [worker] .process_image
            \\// timeout 2m
            \\// failed .image_failed
            \\export async function process_image() {}
            \\
            \\// [worker] .charge_payment
            \\// failed .payment_failed
            \\// timeout 30s
            \\export async function charge_payment() {}
        );
        defer free_test_scan(&result.annotations);

        try std.testing.expectEqual(@as(u32, 0), result.errors);
        try std.testing.expectEqual(@as(usize, 2), result.annotations.items.len);
        const timed = result.annotations.items[0];
        try std.testing.expectEqual(@as(?u32, 120_000), timed.timeout_ms);
        try std.testing.expectEqual(@as(u32, 120_000), scanner.worker_timeout_ms(timed));
        // Its own, not the previous worker's; in either order.
        const other = result.annotations.items[1];
        try std.testing.expectEqual(@as(u32, 30_000), scanner.worker_timeout_ms(other));
    }
    // Each refused once: a timeout that is not one at its text, a
    // second at its comment, a missing one at the worker's annotation.
    // Under another annotation it is a comment, which none but its own
    // may have under it.
    const refused = [_]struct { content: []const u8, error_at: TestScanError }{
        .{
            .content = "// [worker] .a\n// timeout 2h\n// failed .b\n" ++
                "export async function a() {}\n",
            .error_at = .{ .kind = .worker_timeout_unit, .line = 2, .column = 12 },
        },
        .{
            .content = "// [worker] .a\n// timeout 0s\n// failed .b\n" ++
                "export async function a() {}\n",
            .error_at = .{ .kind = .worker_timeout_zero, .line = 2, .column = 12 },
        },
        .{
            .content = "// [worker] .a\n// timeout 11m\n// failed .b\n" ++
                "export async function a() {}\n",
            .error_at = .{ .kind = .worker_timeout_too_long, .line = 2, .column = 12 },
        },
        .{
            .content = "// [worker] .a\n// timeout 30\n// failed .b\n" ++
                "export async function a() {}\n",
            .error_at = .{ .kind = .worker_timeout_not_a_duration, .line = 2, .column = 12 },
        },
        .{
            .content = "// [worker] .a\n// timeout 1m\n// timeout 2m\n// failed .b\n" ++
                "export async function a() {}\n",
            .error_at = .{ .kind = .worker_timeout_repeated, .line = 3, .column = 1 },
        },
        // None: there is no default.
        .{
            .content = "// [worker] .a\n// failed .b\nexport async function a() {}\n",
            .error_at = .{ .kind = .worker_timeout_missing, .line = 1, .column = 4 },
        },
        .{
            .content = "// [handle] .a\n// timeout 1m\nexport function handle() {}\n",
            .error_at = .{ .kind = .comment_under_annotation, .line = 2, .column = 1 },
        },
        .{
            .content = "// [route] .a\n// match GET /a\n// timeout 1m\n" ++
                "export function route() {}\n",
            .error_at = .{ .kind = .comment_under_annotation, .line = 3, .column = 1 },
        },
    };
    for (refused) |case| {
        var result = try test_scan_ts(case.content);
        defer free_test_scan(&result.annotations);

        try result.expect_one(case.error_at);
    }
}

test "emit_worker_timeouts_section: every worker's timeout, its directive's" {
    var timed = test_annotation(.worker, "process_image");
    timed.timeout_ms = 120_000;
    timed.failed = "image_failed";
    var charge = test_annotation(.worker, "charge_payment");
    charge.timeout_ms = 30_000;
    charge.failed = "payment_failed";
    const annotations = [_]Annotation{
        timed,
        charge,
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
        \\/// for a run of it to answer. Its `// timeout` directive's. Indexed
        \\/// by operation value. Null: not a worker.
        \\pub const worker_timeouts_ms = [5]?u32{
        \\    null, // not a worker: .root
        \\    null, // not a worker: .create_item
        \\    30000, // .charge_payment
        \\    null, // unused value 3
        \\    120000, // .process_image
        \\};
        \\
    , stream.getWritten());

    // And each worker's manifest entry says the same, with its failure
    // operation and the operations its body names, in its order.
    const targets = [_]WorkerTarget{
        test_target("process_image", "image_failed", true),
        test_target("process_image", "image_ready", false),
        test_target("charge_payment", "payment_failed", true),
        test_target("process_image", "image_tagged", false),
    };
    stream.reset();
    try emit_manifest_worker(stream.writer(), timed, &targets);
    try std.testing.expectEqualStrings(", \"timeout_ms\": 120000, \"failed\": \"image_failed\", " ++
        "\"operations\": [\"image_ready\", \"image_tagged\"]", stream.getWritten());
    stream.reset();
    try emit_manifest_worker(stream.writer(), charge, &targets);
    try std.testing.expectEqualStrings(", \"timeout_ms\": 30000, \"failed\": " ++
        "\"payment_failed\", \"operations\": []", stream.getWritten());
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
        const directive = parse_every_directive(case.line, "//").?;
        try std.testing.expectEqual(case.every_ms, try directive.every_ms);
    }

    // Not a directive: another word, or not a comment.
    try std.testing.expect(parse_every_directive("// everything runs", "//") == null);
    try std.testing.expect(parse_every_directive("// every_ms 5", "//") == null);
    try std.testing.expect(parse_every_directive("// runs every 1m", "//") == null);
    try std.testing.expect(parse_every_directive("every 1m", "//") == null);
    // A sentence that begins with "every" is the directive, and refused
    // (under any annotation but a [cron] it is a comment, refused there:
    // `file_scan`).
    const sentence = parse_every_directive("// every item is read", "//").?;
    try std.testing.expectError(error.NotADuration, sentence.every_ms);
    // Any language's comment.
    const hash = parse_every_directive("# every 2m", "#").?;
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
        const directive = parse_every_directive(case.line, "//").?;
        try std.testing.expectError(case.err, directive.every_ms);
    }
}

/// An every directive's take, under `[phase] .purge`. Returns the
/// file's content, `src/purge.ts`.
fn test_every_take(
    buffer: []u8,
    diagnostics: *Diagnostics,
    phase: Phase,
    line: []const u8,
    pending: *PendingEvery,
) []const u8 {
    const context = test_directive_context(buffer, phase, "purge", line);
    const directive = parse_every_directive(context.line, "//").?;
    every_directive_take(diagnostics, context, directive, pending);
    return context.content;
}

fn test_every_expect(content: []const u8, diagnostics: *const Diagnostics, kind: ?Kind) !void {
    const files = [_]FileRecord{.{ .path = "src/purge.ts", .content = content }};
    const refused = kind orelse return expect_errors(&files, diagnostics, &.{});
    // An interval that is not one is refused at its text; a directive
    // that cannot be there, at the whole comment.
    const at_text = switch (refused) {
        .cron_every_repeated => false,
        else => true,
    };
    try expect_errors(&files, diagnostics, &.{.{
        .kind = refused,
        .path = "src/purge.ts",
        .line = 2,
        .column = if (at_text) "// every ".len + 1 else 1,
        .operation = "purge",
    }});
}

test "every directive: the build refuses each, at what is wrong" {
    var buffer: [256]u8 = undefined;
    const cases = [_]struct { line: []const u8, kind: Kind }{
        .{ .line = "// every 2 m", .kind = .cron_every_not_a_duration },
        .{ .line = "// every 2d", .kind = .cron_every_unit },
        .{ .line = "// every 0s", .kind = .cron_every_zero },
        .{ .line = "// every 48h", .kind = .cron_every_too_long },
    };
    for (cases) |case| {
        var pending: PendingEvery = .{};
        var diagnostics: Diagnostics = .{};
        const content = test_every_take(&buffer, &diagnostics, .cron, case.line, &pending);
        try test_every_expect(content, &diagnostics, case.kind);
        // Seen, so that the cron is not also said to have none.
        try std.testing.expect(pending.seen);
        try std.testing.expect(pending.every_ms == null);
    }

    // Given twice: the second is refused, and the first is kept.
    var pending: PendingEvery = .{};
    var diagnostics: Diagnostics = .{};
    var content = test_every_take(&buffer, &diagnostics, .cron, "// every 1m", &pending);
    try test_every_expect(content, &diagnostics, null);
    try std.testing.expectEqual(@as(?u32, 60_000), pending.every_ms);
    content = test_every_take(&buffer, &diagnostics, .cron, "// every 5m", &pending);
    try test_every_expect(content, &diagnostics, .cron_every_repeated);
    try std.testing.expectEqual(@as(?u32, 60_000), pending.every_ms);
}

fn test_scan_ts(content: []const u8) !TestScan {
    return test_scan_path(content, "t.ts");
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
            \\// every item is read here
            \\// [handle] .purge
            \\export function handle() { return "ok"; }
        );
        defer free_test_scan(&result.annotations);

        try std.testing.expectEqual(@as(u32, 0), result.errors);
        try std.testing.expectEqual(@as(usize, 3), result.annotations.items.len);
        const cron = result.annotations.items[0];
        try std.testing.expectEqual(Phase.cron, cron.phase);
        try std.testing.expectEqual(@as(?u32, 60_000), cron.every_ms);
        try std.testing.expect(cron.binding == .none);
        // Only the cron has an interval.
        try std.testing.expectEqual(@as(?u32, null), result.annotations.items[1].every_ms);
        try std.testing.expectEqual(@as(?u32, null), result.annotations.items[2].every_ms);
    }
    const refused = [_]struct { content: []const u8, error_at: TestScanError }{
        // No `every`: at the cron's annotation.
        .{
            .content = "// [cron] .a\n// [prefetch] .a\nexport function prefetch() {}\n",
            .error_at = .{ .kind = .cron_every_missing, .line = 1, .column = 4 },
        },
        // A refused `every`, at its text, and a second one, at its comment.
        .{
            .content = "// [cron] .a\n// every 2d\n// [prefetch] .a\n" ++
                "export function prefetch() {}\n",
            .error_at = .{ .kind = .cron_every_unit, .line = 2, .column = 10 },
        },
        .{
            .content = "// [cron] .a\n// every 1m\n// every 2m\n// [prefetch] .a\n" ++
                "export function prefetch() {}\n",
            .error_at = .{ .kind = .cron_every_repeated, .line = 3, .column = 1 },
        },
        // An `every` on another phase: a comment, which it cannot have.
        .{
            .content = "// [handle] .a\n// every 1m\nexport function handle() {}\n",
            .error_at = .{ .kind = .comment_under_annotation, .line = 2, .column = 1 },
        },
        .{
            .content = "// [worker] .a\n// every 1m\nexport async function a() {}\n",
            .error_at = .{ .kind = .comment_under_annotation, .line = 2, .column = 1 },
        },
        // A [cron] followed by a second, mistyped.
        .{
            .content = "// [cron] .a\n// every 1m\n// evrey 2m\n\n",
            .error_at = .{ .kind = .comment_under_annotation, .line = 3, .column = 1 },
        },
    };
    for (refused) |case| {
        var result = try test_scan_ts(case.content);
        defer free_test_scan(&result.annotations);

        try result.expect_one(case.error_at);
    }
    // A [cron] followed by code (the file's own) or by the end of the
    // file: it annotates no function.
    const accepted = [_][]const u8{
        "// [cron] .a\n// every 1m\nexport function a() {}\n",
        "// [cron] .a\n// every 1m\n",
    };
    for (accepted) |content| {
        var result = try test_scan_ts(content);
        defer free_test_scan(&result.annotations);

        try std.testing.expectEqual(@as(u32, 0), result.errors);
        try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
        try std.testing.expect(result.annotations.items[0].binding == .none);
    }
}

fn test_cron(operation: []const u8, file: []const u8) Annotation {
    return .{
        .phase = .cron,
        .operation = operation,
        .file = file,
        .line = 1,
        .file_index = 0,
        .span = test_span,
        .binding = .none,
        .every_ms = 60_000,
    };
}

fn test_phase(phase: Phase, operation: []const u8, file: []const u8, line: u32) Annotation {
    return .{
        .phase = phase,
        .operation = operation,
        .file = file,
        .line = line,
        .file_index = 0,
        .span = test_span,
        .binding = test_bound,
    };
}

/// The annotation `[phase] .operation` on `line` of `files[file]`, its
/// text where the walk reads it: what a diagnostic about it is at.
fn test_annotation_on(
    files: []const FileRecord,
    file: u16,
    phase: Phase,
    operation: []const u8,
    line: u32,
) Annotation {
    const content = files[file].content;
    var start: usize = 0;
    for (1..line) |_| start = std.mem.indexOfScalarPos(u8, content, start, '\n').? + 1;
    const end = std.mem.indexOfScalarPos(u8, content, start, '\n') orelse content.len;
    const found = parse_annotation(content[start..end], "//").?;
    assert(found.phase == phase);
    assert(std.mem.eql(u8, found.operation, operation));
    const open = std.mem.indexOfScalarPos(u8, content, start, '[').?;
    var annotation = if (phase == .cron)
        test_cron(operation, files[file].path)
    else
        test_phase(phase, operation, files[file].path, line);
    annotation.line = line;
    annotation.file_index = file;
    annotation.span = .{ .start = @intCast(open), .end = @intCast(end) };
    return annotation;
}

/// The diagnostic's second place is in `path`, at `line` and `column`.
fn test_expect_related(
    files: []const FileRecord,
    diagnostic: build_diagnostic.Diagnostic,
    path: []const u8,
    line: u32,
    column: u32,
) !void {
    const related = diagnostic.related.?;
    try std.testing.expectEqualStrings(path, files[related.file].path);
    const at = build_diagnostic.location(files[related.file].content, related.span.start);
    try std.testing.expectEqual(line, at.line);
    try std.testing.expectEqual(column, at.column);
}

test "cron_check: a cron and its phases in its file, in TypeScript, at most crons_max" {
    // What a cron is.
    {
        const files = [_]FileRecord{.{
            .path = "src/purge.ts",
            .content = "// [cron] .purge\n// [prefetch] .purge\n// [handle] .purge\n",
        }};
        var diagnostics: Diagnostics = .{};
        cron_check(&diagnostics, &.{
            test_annotation_on(&files, 0, .cron, "purge", 1),
            test_annotation_on(&files, 0, .prefetch, "purge", 2),
            test_annotation_on(&files, 0, .execute, "purge", 3),
        });
        try expect_errors(&files, &diagnostics, &.{});
    }
    // A phase in another file: refused there, pointing at the cron.
    {
        const files = [_]FileRecord{
            .{ .path = "src/purge.ts", .content = "// [cron] .purge\n// [prefetch] .purge\n" },
            .{ .path = "src/other.ts", .content = "\n// [handle] .purge\n" },
        };
        var diagnostics: Diagnostics = .{};
        cron_check(&diagnostics, &.{
            test_annotation_on(&files, 0, .cron, "purge", 1),
            test_annotation_on(&files, 0, .prefetch, "purge", 2),
            test_annotation_on(&files, 1, .execute, "purge", 2),
        });
        try expect_errors(&files, &diagnostics, &.{.{
            .kind = .cron_phase_in_other_file,
            .path = "src/other.ts",
            .line = 2,
            .column = 4,
            .operation = "purge",
        }});
        try test_expect_related(&files, diagnostics.errors_slice()[0], "src/purge.ts", 1, 4);
    }
    // A cron in Zig.
    {
        const files = [_]FileRecord{.{
            .path = "handlers/purge.zig",
            .content = "// [cron] .purge\n// [prefetch] .purge\n// [handle] .purge\n",
        }};
        var diagnostics: Diagnostics = .{};
        cron_check(&diagnostics, &.{
            test_annotation_on(&files, 0, .cron, "purge", 1),
            test_annotation_on(&files, 0, .prefetch, "purge", 2),
            test_annotation_on(&files, 0, .execute, "purge", 3),
        });
        try expect_errors(&files, &diagnostics, &.{.{
            .kind = .cron_in_zig,
            .path = "handlers/purge.zig",
            .line = 1,
            .column = 4,
            .operation = "purge",
        }});
    }

    // At most crons_max: one more is refused, once, at the first past
    // them.
    const names = [_][]const u8{
        "c0", "c1",  "c2",  "c3",  "c4",  "c5",  "c6",  "c7",  "c8",
        "c9", "c10", "c11", "c12", "c13", "c14", "c15", "c16",
    };
    comptime assert(names.len == protocol.crons_max + 1);
    var content = std.ArrayList(u8).init(std.testing.allocator);
    defer content.deinit();

    for (names) |name| {
        try content.writer().print("// [cron] .{s}\n// [prefetch] .{s}\n// [handle] .{s}\n", .{
            name, name, name,
        });
    }
    const files = [_]FileRecord{.{ .path = "src/c.ts", .content = content.items }};
    var annotations: [names.len * 3]Annotation = undefined;
    for (names, 0..) |name, index| {
        const line: u32 = @intCast(index * 3 + 1);
        annotations[index * 3 + 0] = test_annotation_on(&files, 0, .cron, name, line);
        annotations[index * 3 + 1] = test_annotation_on(&files, 0, .prefetch, name, line + 1);
        annotations[index * 3 + 2] = test_annotation_on(&files, 0, .execute, name, line + 2);
    }
    var diagnostics: Diagnostics = .{};
    cron_check(&diagnostics, annotations[0 .. protocol.crons_max * 3]);
    try expect_errors(&files, &diagnostics, &.{});
    cron_check(&diagnostics, &annotations);
    try expect_errors(&files, &diagnostics, &.{.{
        .kind = .crons_too_many,
        .path = "src/c.ts",
        .line = protocol.crons_max * 3 + 1,
        .column = 4,
        .operation = "c16",
    }});
}

fn test_query(sql: []const u8, params: anytype) PrefetchQuery {
    return .{ .sql = sql, .mode = .query_all, .params = params, .key = "rows" };
}

/// `cron_prefetch_check` of `.purge`'s cron and prefetch, in
/// `test_cron_prefetch_files`, refuses exactly `refused` at the prefetch.
fn test_cron_prefetch(annotations: []const Annotation, refused: bool) !void {
    var diagnostics: Diagnostics = .{};
    cron_prefetch_check(&diagnostics, annotations);
    const expected: []const Expected = &.{.{
        .kind = .cron_prefetch_needs_request,
        .path = "src/purge.ts",
        .line = 2,
        .column = 4,
        .operation = "purge",
    }};
    try expect_errors(&test_cron_prefetch_files, &diagnostics, if (refused) expected else &.{});
}

const test_cron_prefetch_files = [_]FileRecord{.{
    .path = "src/purge.ts",
    .content = "// [cron] .purge\n// [prefetch] .purge\n",
}};

test "cron_prefetch_check: a cron's queries take nothing that only a request has" {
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

    const files = &test_cron_prefetch_files;
    var prefetch = test_annotation_on(files, 0, .prefetch, "purge", 2);
    prefetch.prefetch_queries = &runnable;
    const cron = test_annotation_on(files, 0, .cron, "purge", 1);
    try test_cron_prefetch(&.{ cron, prefetch }, false);

    for ([_][]const ParamSpec{ &id_param, &field_param, &visitor_param, &user_param }) |params| {
        const refused = [_]PrefetchQuery{
            runnable[0],
            test_query("SELECT x FROM t WHERE x = ?1", params),
        };
        prefetch.prefetch_queries = &refused;
        try test_cron_prefetch(&.{ cron, prefetch }, true);
    }
    // Queries the build could not read (arithmetic on `ctx.now`, a
    // more of them than the server runs): the sidecar runs the prefetch,
    // as it does a request's.
    prefetch.prefetch_queries = &.{};
    for ([_]scanner.TwoTrips{ .parameter, .queries_many, .loop }) |reason| {
        prefetch.two_trips = reason;
        try test_cron_prefetch(&.{ cron, prefetch }, false);
    }

    // The same prefetch of an operation that is not a cron: not checked.
    try test_cron_prefetch(&.{prefetch}, false);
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

test "live directive: the word alone; any comment whose first word is `live` is one" {
    for ([_][]const u8{ "// live", "  //   live  ", "// live\r" }) |line| {
        const directive = parse_live_directive(line, "//").?;
        try std.testing.expectEqualStrings("", directive.text);
    }
    try std.testing.expectEqualStrings("5s", parse_live_directive("// live 5s", "//").?.text);
    try std.testing.expectEqualStrings(
        "updates here",
        parse_live_directive("// live updates here", "//").?.text,
    );
    // Another word, or no comment: not a directive.
    for ([_][]const u8{ "// lively", "// live_count", "// alive", "live", "# live" }) |line| {
        try std.testing.expect(parse_live_directive(line, "//") == null);
    }
}

/// A TypeScript file and a Zig file: the two language adapters.
const test_live_paths = [_][]const u8{ "t.ts", "test.zig" };

/// `content`, a TypeScript file's, as the file at `path` writes it: in
/// a Zig file each `export function name() {}` is `pub fn name() void {}`.
fn test_live_content(buffer: *[2][256]u8, content: []const u8, path: []const u8) []const u8 {
    if (!std.mem.endsWith(u8, path, ".zig")) return content;
    const replacements = [_][2][]const u8{
        .{ "export async function ", "pub fn " },
        .{ "export function ", "pub fn " },
        .{ "() {}", "() void {}" },
    };
    var text = content;
    for (replacements, 0..) |replacement, index| {
        const size = std.mem.replacementSize(u8, text, replacement[0], replacement[1]);
        const out = buffer[index % 2][0..size];
        _ = std.mem.replace(u8, text, replacement[0], replacement[1], out);
        text = out;
    }
    return text;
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
    var buffer: [2][256]u8 = undefined;
    for (test_live_paths) |path| {
        var result = try test_scan_path(test_live_content(&buffer, live_route, path), path);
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
        // A sentence that begins with "live" after another phase is a
        // comment.
        var result = try test_scan_ts("// [render] .a\n// live data is read\n" ++
            "export function render() {}\n");
        defer free_test_scan(&result.annotations);

        try std.testing.expectEqual(@as(u32, 0), result.errors);
        try std.testing.expectEqual(@as(usize, 1), result.annotations.items.len);
        try std.testing.expect(result.annotations.items[0].binding == .function);
    }
    const refused = [_]struct { content: []const u8, error_at: TestScanError }{
        // Twice, at the second; with text after it, at the text.
        .{
            .content = "// [route] .a\n// match GET /a\n// live\n// live\n" ++
                "export function route() {}\n",
            .error_at = .{ .kind = .live_repeated, .line = 4, .column = 1 },
        },
        .{
            .content = "// [route] .a\n// match GET /a\n// live 5s\nexport function route() {}\n",
            .error_at = .{ .kind = .live_takes_nothing, .line = 3, .column = 9 },
        },
        .{
            .content = "// [route] .a\n// match GET /a\n// live updates\n" ++
                "export function route() {}\n",
            .error_at = .{ .kind = .live_takes_nothing, .line = 3, .column = 9 },
        },
        // On another phase: a comment, which it cannot have.
        .{
            .content = "// [handle] .a\n// live\nexport function handle() {}\n",
            .error_at = .{ .kind = .comment_under_annotation, .line = 2, .column = 1 },
        },
        .{
            .content = "// [render] .a\n// live\nexport function render() {}\n",
            .error_at = .{ .kind = .comment_under_annotation, .line = 2, .column = 1 },
        },
        .{
            .content = "// [prefetch] .a\n// live\nexport function prefetch() {}\n",
            .error_at = .{ .kind = .comment_under_annotation, .line = 2, .column = 1 },
        },
        .{
            .content = "// [worker] .a\n// live\nexport async function a() {}\n",
            .error_at = .{ .kind = .comment_under_annotation, .line = 2, .column = 1 },
        },
        .{
            .content = "// [cron] .a\n// every 1m\n// live\n// [prefetch] .a\n" ++
                "export function prefetch() {}\n",
            .error_at = .{ .kind = .comment_under_annotation, .line = 3, .column = 1 },
        },
    };
    for (refused) |case| {
        for (test_live_paths) |path| {
            const content = test_live_content(&buffer, case.content, path);
            var result = try test_scan_path(content, path);
            defer free_test_scan(&result.annotations);

            try result.expect_one(case.error_at);
        }
    }
}

/// The file of `test_live_route`'s annotation, what `live_check`
/// refuses: `[route] .a` on its third line.
const test_live_route_files = [_]FileRecord{
    .{ .path = "src/a.ts", .content = "\n\n// [route] .a\n" },
};

fn test_live_route(operation: []const u8, comptime method: ?[]const u8) Annotation {
    var route = test_annotation_on(&test_live_route_files, 0, .translate, "a", 3);
    route.operation = operation;
    route.live = true;
    if (method) |name| {
        const parsed = parse_match_directive("// match " ++ name ++ " /a", "//").?;
        route.route_match = .{
            .method = parsed.method,
            .pattern = parsed.pattern,
            .span = test_span,
        };
    }
    return route;
}

test "route_body_returned_check: a route's `body` and `params` keys are refused, at the key" {
    const content =
        \\// [route] .a
        \\// match POST /a
        \\export function route(req: RouteRequest): RouteResult | null {
        \\  if (!req.body) return { body: {} };
        \\  const nested = () => ({ body: 1 }); // not a return
        \\  return { id: req.params.id, data: { body: req.body }, ...rest };
        \\}
        \\
        \\// [route] .b
        \\// match POST /b
        \\export function route_b(req: RouteRequest): RouteResult | null {
        \\  return { data: {}, params: {} };
        \\}
    ;
    var result = try test_scan_path(content, "src/t.ts");
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);

    route_body_returned_check(&result.diagnostics, result.annotations.items, &.{result.code()});
    // Only the returned object's own key: not a field of its `data`,
    // not an arrow's object, and not the other route's.
    // `params`, deleted, is refused the same way.
    try expect_errors(&result.files, &result.diagnostics, &.{ .{
        .kind = .route_returns_body,
        .path = "src/t.ts",
        .line = 4,
        .column = 27,
        .operation = "a",
    }, .{
        .kind = .route_params_returned,
        .path = "src/t.ts",
        .line = 12,
        .column = 22,
        .operation = "b",
    } });
}

test "route_body_returned_check: an id written as 32 zeros" {
    const content =
        \\// [route] .a
        \\// match POST /a
        \\export function route_a(req: RouteRequest): RouteResult | null {
        \\  return { id: "0".repeat(32), data: { zeros: "0".repeat(32) } };
        \\}
        \\
        \\// [route] .b
        \\// match POST /b
        \\export function route_b(req: RouteRequest): RouteResult | null {
        \\  const parsed = JSON.parse(req.body);
        \\  const id = String(parsed.id || "0".repeat(32));
        \\  return { id };
        \\}
        \\
        \\// [route] .c
        \\// match POST /c
        \\export function route_c(req: RouteRequest): RouteResult | null {
        \\  const id = JSON.parse(req.body).id ?? null;
        \\  return { id, data: { zeros: "0".repeat(32) } };
        \\}
    ;
    var result = try test_scan_path(content, "src/t.ts");
    defer free_test_scan(&result.annotations);

    try std.testing.expectEqual(@as(u32, 0), result.errors);
    route_body_returned_check(&result.diagnostics, result.annotations.items, &.{result.code()});
    // In the object, and in the `const` it names; not in the data.
    try expect_errors(&result.files, &result.diagnostics, &.{ .{
        .kind = .route_id_zeros,
        .path = "src/t.ts",
        .line = 4,
        .column = 12,
        .operation = "a",
    }, .{
        .kind = .route_id_zeros,
        .path = "src/t.ts",
        .line = 12,
        .column = 12,
        .operation = "b",
    } });
}

test "live_check: a GET route with a page, not a worker or a cron" {
    // That its [handle] only reads is `get_writes`'s to say.
    const read_file =
        \\// [handle] .a
        \\export function handle(ctx: HandleContext): string {
        \\  return "ok";
        \\}
    ;
    // Each file's [handle], bound as the walk binds it.
    var handle = test_phase(.execute, "a", "src/h.ts", 1);
    handle.binding = .{ .function = test_function(read_file, 1) };
    var handle_bodyless = handle;
    handle_bodyless.binding = .skipped;
    const render = test_phase(.render, "a", "src/a.ts", 20);
    const get = test_live_route("a", "GET");

    for ([_]Annotation{ handle, handle_bodyless }) |the_handle| {
        const annotations = [_]Annotation{ get, the_handle, render };
        var diagnostics: Diagnostics = .{};
        live_check(&diagnostics, &annotations);
        try expect_errors(&test_live_route_files, &diagnostics, &.{});
    }
    // A route that is not live is not checked.
    var post_not_live = test_live_route("a", "POST");
    post_not_live.live = false;
    var diagnostics: Diagnostics = .{};
    live_check(&diagnostics, &.{post_not_live});
    try expect_errors(&test_live_route_files, &diagnostics, &.{});

    // Each refused at the route's annotation.
    const cases = [_]struct {
        annotations: []const Annotation,
        kind: Kind,
    }{
        .{
            .annotations = &.{ test_live_route("a", "POST"), handle, render },
            .kind = .live_route_not_get,
        },
        .{
            .annotations = &.{ test_live_route("a", null), handle, render },
            .kind = .live_route_without_match,
        },
        .{
            .annotations = &.{ get, handle },
            .kind = .live_route_without_render,
        },
        .{
            .annotations = &.{ get, test_phase(.worker, "a", "src/a.ts", 9), handle, render },
            .kind = .live_route_is_worker,
        },
        .{
            .annotations = &.{ get, test_cron("a", "src/a.ts"), handle },
            .kind = .live_route_is_cron,
        },
    };
    for (cases) |case| {
        diagnostics = .{};
        live_check(&diagnostics, case.annotations);
        try expect_errors(&test_live_route_files, &diagnostics, &.{.{
            .kind = case.kind,
            .path = "src/a.ts",
            .line = 3,
            .column = 4,
            .operation = "a",
        }});
    }
}

test "emit_live_section: true for a live action, false for the rest" {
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

test "emit_prefetch_keys_section: each action's keys in order, empty for the rest" {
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
    try std.testing.expect(names_reserved("SELECT marker_op FROM framework_log"));
    try std.testing.expect(names_reserved("UPDATE FRAMEWORK_LOG SET marker_op = 1"));
    try std.testing.expect(names_reserved("DELETE FROM \"framework_other\""));
    try std.testing.expect(names_reserved("SELECT * FROM main.framework_log"));
    // Not a name: a value, and a word that only holds the prefix.
    try std.testing.expect(!names_reserved("SELECT id FROM shops WHERE name = 'framework_shop'"));
    try std.testing.expect(!names_reserved("SELECT id FROM my_framework_log"));
    try std.testing.expect(!names_reserved("SELECT 'it''s', name FROM framework"));
    try std.testing.expect(names_reserved("SELECT 'it''s' FROM framework_log"));
}

// --- The declaration under an annotation: `function_declared` ---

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

test "duplicate_check: a phase of an action twice, in one file or in two" {
    // One operation's phases in two files, each once.
    {
        const files = [_]FileRecord{
            .{
                .path = "src/a.ts",
                .content = "// [route] .save_note\n" ++ "\n" ** 7 ++ "// [handle] .list_notes\n",
            },
            .{ .path = "src/b.ts", .content = "\n\n\n// [handle] .save_note\n" },
        };
        var diagnostics: Diagnostics = .{};
        duplicate_check(&diagnostics, &.{
            test_annotation_on(&files, 0, .translate, "save_note", 1),
            test_annotation_on(&files, 1, .execute, "save_note", 4),
            test_annotation_on(&files, 0, .execute, "list_notes", 9),
        });
        try expect_errors(&files, &diagnostics, &.{});
    }
    // Twice in one file: the second refused, pointing at the first.
    {
        const files = [_]FileRecord{.{
            .path = "src/a.ts",
            .content = "\n\n// [handle] .save_note\n" ++ "\n" ** 5 ++ "// [render] .save_note\n" ++
                "\n" ** 4 ++ "// [handle] .save_note\n",
        }};
        var diagnostics: Diagnostics = .{};
        duplicate_check(&diagnostics, &.{
            test_annotation_on(&files, 0, .execute, "save_note", 3),
            test_annotation_on(&files, 0, .render, "save_note", 9),
            test_annotation_on(&files, 0, .execute, "save_note", 14),
        });
        try expect_errors(&files, &diagnostics, &.{.{
            .kind = .phase_repeated,
            .path = "src/a.ts",
            .line = 14,
            .column = 4,
            .operation = "save_note",
        }});
        try test_expect_related(&files, diagnostics.errors_slice()[0], "src/a.ts", 3, 4);
    }
    // Once in each of two files.
    {
        const files = [_]FileRecord{
            .{ .path = "src/a.ts", .content = "\n" ** 8 ++ "// [render] .save_note\n" },
            .{ .path = "src/b.ts", .content = "\n// [render] .save_note\n" },
        };
        var diagnostics: Diagnostics = .{};
        duplicate_check(&diagnostics, &.{
            test_annotation_on(&files, 0, .render, "save_note", 9),
            test_annotation_on(&files, 1, .render, "save_note", 2),
        });
        try expect_errors(&files, &diagnostics, &.{.{
            .kind = .phase_repeated,
            .path = "src/b.ts",
            .line = 2,
            .column = 4,
            .operation = "save_note",
        }});
        try test_expect_related(&files, diagnostics.errors_slice()[0], "src/a.ts", 9, 4);
    }
}

test "emit_manifest_function: the bound name after has_body, nothing for a skipped handle" {
    var buf: [128]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);

    const content = "// [handle] .save_note\nexport function save() { return \"ok\"; }\n";
    var bound = test_phase(.execute, "save_note", "src/save_note.ts", 1);
    bound.binding = .{ .function = test_function(content, 2) };
    try std.testing.expectEqualStrings("save", bound.binding.function.name);
    try emit_manifest_function(stream.writer(), bound);
    try std.testing.expectEqualStrings(", \"function\": \"save\"", stream.getWritten());

    stream.reset();
    var skipped = test_phase(.execute, "list_notes", "src/list_notes.ts", 3);
    skipped.binding = .skipped;
    try emit_manifest_function(stream.writer(), skipped);
    try std.testing.expectEqualStrings("", stream.getWritten());
}

/// An operation of `name` on `match`, its four phases: thirteen lines.
fn test_route_operation(comptime name: []const u8, comptime match: []const u8) []const u8 {
    return "// [route] ." ++ name ++ "\n// match " ++ match ++ "\n" ++
        "export function route_" ++ name ++ "() { return {}; }\n\n" ++
        "// [prefetch] ." ++ name ++ "\nexport function prefetch_" ++ name ++
        "() { return {}; }\n\n" ++
        "// [handle] ." ++ name ++ "\nexport function handle_" ++ name ++
        "() { return \"ok\"; }\n\n" ++
        "// [render] ." ++ name ++ "\nexport function render_" ++ name ++
        "() { return \"\"; }\n\n";
}

test "routes: two actions on one method and path are an error, at the second's match" {
    try test_scan_one_error(
        comptime test_route_operation("list_items", "GET /items") ++
            test_route_operation("search_items", "GET /items"),
        .{ .kind = .route_shared, .line = 15, .column = 1 },
        "search_items",
    );
}

test "routes: two patterns that match one address, and neither the closer, are an error" {
    try test_scan_one_error(
        comptime test_route_operation("print_report", "GET /reports/:year/print") ++
            test_route_operation("yearly_report", "GET /reports/yearly/:page"),
        .{ .kind = .route_ambiguous, .line = 15, .column = 1 },
        "yearly_report",
    );
    // The same addresses by another name of the parameter.
    try test_scan_one_error(
        comptime test_route_operation("get_item", "GET /items/:code") ++
            test_route_operation("show_item", "GET /items/:name"),
        .{ .kind = .route_shared, .line = 15, .column = 1 },
        "show_item",
    );
}

test "routes: the table is written with the winner of one address first" {
    const vectors = &@import("dte/route_table.zig").vector_routes;
    var annotations: [vectors.len]Annotation = undefined;
    // Backwards, so that the order is the build's own.
    for (vectors, 1..) |route, count| {
        var annotation = test_phase(.translate, route.action, "src/routes.ts", 1);
        annotation.route_match = .{
            .method = std.meta.stringToEnum(
                @FieldType(scanner.RouteMatch, "method"),
                @tagName(route.method),
            ).?,
            .pattern = route.pattern,
            .span = .{ .start = 0, .end = 0 },
        };
        annotations[vectors.len - count] = annotation;
    }
    var text = std.ArrayList(u8).init(std.testing.allocator);
    defer text.deinit();

    try emit_routes_section(std.testing.allocator, text.writer(), &annotations);
    var pos: usize = 0;
    for (vectors) |route| {
        var line: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&line, ".operation = .{s},", .{route.action});
        pos = std.mem.indexOfPos(u8, text.items, pos, name) orelse {
            std.debug.print("{s} is not after the one before it\n{s}\n", .{ name, text.items });
            return error.TestUnexpectedResult;
        };
    }
}

test "routes: another method, another path, or two patterns that differ are not refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const content = comptime test_route_operation("list_items", "GET /items") ++
        test_route_operation("create_item", "POST /items") ++
        test_route_operation("get_item", "GET /items/:id") ++
        test_route_operation("new_item", "GET /items/new");
    var result = try test_scan_path(content, "src/t.ts");
    defer free_test_scan(&result.annotations);

    _ = try operations_check(
        arena.allocator(),
        &result.diagnostics,
        result.annotations.items,
        &.{result.code()},
    );
    try expect_errors(&result.files, &result.diagnostics, &.{});
}

test "an action's phases in two languages are refused, at the second" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var annotations = [_]Annotation{
        test_annotation(.translate, "get_item"),
        test_annotation(.render, "get_item"),
    };
    annotations[0].file = "src/get_item.ts";
    annotations[1].file = "src/get_item.zig";
    annotations[1].file_index = 1;
    var diagnostics: Diagnostics = .{};
    _ = try operations_check(arena.allocator(), &diagnostics, &annotations, &.{
        .{ .path = "src/get_item.ts", .code = "" },
        .{ .path = "src/get_item.zig", .code = "" },
    });
    // What the two lack is said too: here only that this is.
    const said = for (diagnostics.errors_slice()) |*found| {
        if (found.kind == .action_in_two_languages) break found;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(1, said.file);
    try std.testing.expectEqual(0, said.related.?.file);
    try std.testing.expectEqualStrings("Zig", said.name.slice());
}
