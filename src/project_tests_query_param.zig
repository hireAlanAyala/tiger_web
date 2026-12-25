//! Project tests: a `// query` parameter that `route` passes on as it
//! is, or with `??` or `||` and a string, keeps the operation to one
//! round trip, and the page is the one two trips give, byte for byte.
//!
//! The server reads the parameter from the request's query as the
//! sidecar's `URLSearchParams` does (`framework/query_string.zig`). Here,
//! under `tiger-web dev` with the real sidecar, the example shop's
//! `list_products` and an echo of the parameter are each asked the same
//! queries as a copy whose `route` the build does not follow: `+`,
//! escapes, a `%` that is none, a name given twice, a value not UTF-8
//! once decoded. Each page is the same, and the call records show each
//! request of the one-trip operations took one CALL.
//!
//! In a file of its own (`project_tests.zig` is near the size past which
//! a file is split), imported by that file: it uses its helpers, and so
//! is in its binary.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const project_tests = @import("project_tests.zig");
const failure_record = @import("framework/failure_record.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;

/// A `// query` parameter passed on by `route` as it is, with `??` and
/// with `||` (one round trip: the server reads the query as the
/// sidecar does), and the same operation with the values made in a way
/// the build does not follow (two round trips). Their pages are to be
/// the same byte for byte, whatever the query.
const echo_query_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "tigerweb-node";
    \\import type { PrefetchContext, PrefetchDb } from "tigerweb-node";
    \\
    \\// [route] .echo_query
    \\// match GET /echo
    \\// query q
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  return {
    \\    data: {
    \\      given: req.params.q ?? 'none',
    \\      filled: req.params.q || "empty",
    \\      raw: req.params.q ?? null,
    \\    },
    \\  };
    \\}
    \\
    \\// [prefetch] .echo_query
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  const echo = db.query(
    \\    "SELECT ?1 AS given, ?2 AS filled, ?3 AS raw, length(?1) AS n",
    \\    ctx.data.given,
    \\    ctx.data.filled,
    \\    ctx.data.raw,
    \\  );
    \\  return { echo };
    \\}
    \\
    \\// [handle] .echo_query
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .echo_query
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  const echo = ctx.prefetched.echo as {
    \\    given: string; filled: string; raw: string | null; n: number;
    \\  };
    \\  page.html(`<p>given=${JSON.stringify(echo.given)} filled=${JSON.stringify(echo.filled)} ` +
    \\    `raw=${JSON.stringify(echo.raw)} n=${echo.n}</p>`);
    \\}
    \\
;

/// `echo_query` with its values made in a way the build does not
/// follow: two round trips, the same page.
const echo_query_twice_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "tigerweb-node";
    \\import type { PrefetchContext, PrefetchDb } from "tigerweb-node";
    \\
    \\// [route] .echo_query_twice
    \\// match GET /echo/twice
    \\// query q
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const given = [req.params.q ?? "none"].join("");
    \\  const filled = [req.params.q || "empty"].join("");
    \\  return { data: { given, filled, raw: req.params.q ?? null } };
    \\}
    \\
    \\// [prefetch] .echo_query_twice
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  const echo = db.query(
    \\    "SELECT ?1 AS given, ?2 AS filled, ?3 AS raw, length(?1) AS n",
    \\    ctx.data.given,
    \\    ctx.data.filled,
    \\    ctx.data.raw,
    \\  );
    \\  return { echo };
    \\}
    \\
    \\// [handle] .echo_query_twice
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .echo_query_twice
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  const echo = ctx.prefetched.echo as {
    \\    given: string; filled: string; raw: string | null; n: number;
    \\  };
    \\  page.html(`<p>given=${JSON.stringify(echo.given)} filled=${JSON.stringify(echo.filled)} ` +
    \\    `raw=${JSON.stringify(echo.raw)} n=${echo.n}</p>`);
    \\}
    \\
;

/// The query strings asked of each pair, as the bytes a client sends.
const queries = [_][]const u8{
    "",             "?",         "?q=",              "?q=a%20b",
    "?q=a+b",       "?q=%",      "?q=%zz%4",         "?q=first&q=second",
    "?q=&q=second", "?q=%ff%c3", "?q=%C3%A9t%C3%A9", "?x=1",
    "?%71=escaped", "?q=a=b&x",  "?&&q=amp&&",       "?q=a?b",
    "?q=Lamp",
};

test "example shop: a query parameter route passes on takes one trip, the page the same" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold_example(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = "src/echo_query.ts", .data = echo_query_source });
    try dir.writeFile(.{ .sub_path = "src/echo_query_twice.ts", .data = echo_query_twice_source });
    try dir.writeFile(.{
        .sub_path = "src/list_products_twice.ts",
        .data = try list_products_twice(shell, dir),
    });

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    // The build reads `req.params.q`, with `??` and `||`, as the
    // query's: one trip. The copies, built with `join`: two.
    const generated = try dir.readFileAlloc(
        shell.arena.allocator(),
        "tigerweb/project.generated.zig",
        1024 * 1024,
    );
    for ([_][]const u8{ "null, // .echo_query\n", "null, // .list_products\n" }) |two_trips| {
        try std.testing.expect(std.mem.indexOf(u8, generated, two_trips) == null);
    }
    for ([_][]const u8{ "null, // .echo_query_twice", "null, // .list_products_twice" }) |two| {
        try std.testing.expect(std.mem.indexOf(u8, generated, two) != null);
    }
    try std.testing.expect(std.mem.indexOf(
        u8,
        generated,
        ".source = .query_param, .field = \"q\", .int_val = 0, " ++
            ".absent = .fallback, .fallback = \"none\"",
    ) != null);

    const created = try dev.request(
        .POST,
        "/products",
        "{\"id\":\"000000000000000000000000000000d1\",\"name\":\"Lamp\"," ++
            "\"price_cents\":1999,\"inventory\":2}",
    );
    try created.expect_ok();

    for (queries) |query| {
        try pages_same(&dev, "/echo", "/echo/twice", query);
        try pages_same(&dev, "/products", "/products/twice", query);
    }
    // What `??` and `||` give, as JavaScript does.
    try echo_expect(&dev, "", "given=\"none\" filled=\"empty\" raw=null n=4");
    try echo_expect(&dev, "?q=", "given=\"\" filled=\"empty\" raw=\"\" n=0");
    try echo_expect(&dev, "?q=a+b%20c", "given=\"a b c\" filled=\"a b c\" raw=\"a b c\" n=5");
    try echo_expect(&dev, "?q=%ff", "given=\"\u{FFFD}\" filled=\"\u{FFFD}\" raw=\"\u{FFFD}\" n=1");

    // Every request of the one-trip operations took one CALL, and the
    // sidecar never ran their prefetch again.
    const echo_calls = try call_records_count(
        shell,
        project,
        try project_tests.registry_value(shell, project, "echo_query"),
    );
    try std.testing.expectEqual(@as(u32, queries.len + 4), echo_calls.records);
    try std.testing.expectEqual(echo_calls.records, echo_calls.references);
    const list_calls = try call_records_count(
        shell,
        project,
        try project_tests.registry_value(shell, project, "list_products"),
    );
    try std.testing.expectEqual(@as(u32, queries.len), list_calls.records);
    try std.testing.expectEqual(list_calls.records, list_calls.references);
    const log_text = try dev.log_read();
    try std.testing.expect(std.mem.indexOf(u8, log_text, "route() returned") == null);

    // A query the server does not read (not ASCII, or a value longer
    // than a CALL's parameters hold) takes two trips, the page the same.
    for ([_][]const u8{ "?q=\xc3\xa9", "?q=" ++ "a" ** 1500 }) |query| {
        try pages_same(&dev, "/echo", "/echo/twice", query);
    }
    const after = try call_records_count(
        shell,
        project,
        try project_tests.registry_value(shell, project, "echo_query"),
    );
    try std.testing.expectEqual(echo_calls.references + 2, after.references);
    try std.testing.expectEqual(echo_calls.records + 4, after.records);
}

/// The example's `list_products` with its `route` written in a way the
/// build does not follow: two trips, the same prefetch and render.
fn list_products_twice(shell: *Shell, dir: std.fs.Dir) ![]const u8 {
    const arena = shell.arena.allocator();
    const source = try dir.readFileAlloc(arena, "src/list_products.ts", 64 * 1024);
    var text = source;
    for ([_][2][]const u8{
        .{ "] .list_products\n", "] .list_products_twice\n" },
        .{ "// match GET /products\n", "// match GET /products/twice\n" },
        .{ "query: req.params.q || \"\"", "query: [req.params.q || \"\"].join(\"\")" },
    }) |pair| {
        const count = std.mem.count(u8, text, pair[0]);
        assert(count > 0);
        text = try std.mem.replaceOwned(u8, arena, text, pair[0], pair[1]);
    }
    return text;
}

/// GET `one ++ query` and `two ++ query`: the same page.
fn pages_same(
    dev: *const ProjectServer,
    one: []const u8,
    two: []const u8,
    query: []const u8,
) !void {
    const shell = dev.shell;
    const page_one = try dev.request_raw(try shell.fmt("{s}{s}", .{ one, query }));
    const page_two = try dev.request_raw(try shell.fmt("{s}{s}", .{ two, query }));
    errdefer std.debug.print("query \"{s}\":\n  one trip:  {s}\n  two trips: {s}\n", .{
        query, page_one, page_two,
    });
    try std.testing.expect(page_one.len > 0);
    try std.testing.expectEqualStrings(page_two, page_one);
}

fn echo_expect(dev: *const ProjectServer, query: []const u8, expected: []const u8) !void {
    const page = try dev.request_raw(try dev.shell.fmt("/echo{s}", .{query}));
    const line = try dev.shell.fmt("<p>{s}</p>", .{expected});
    if (std.mem.indexOf(u8, page, line) == null) {
        std.debug.print("/echo{s}: expected {s} in:\n{s}\n", .{ query, line, page });
        return error.TestUnexpectedResult;
    }
}

/// The call records of `operation` (`dev` keeps one per CALL answered,
/// `--failures-calls`), and how many references they are under: as many
/// as the records when each request took one CALL.
fn call_records_count(
    shell: *Shell,
    project: []const u8,
    operation: u16,
) !struct { records: u32, references: u32 } {
    const path = try shell.fmt("{s}/tiger_web.db.failures", .{project});
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();

    const source: failure_record.Target = .{ .file = file.handle };
    const slot_count = failure_record.file_header_read(source).?.slot_count;
    var references = std.AutoHashMap(u128, void).init(shell.arena.allocator());
    var records: u32 = 0;
    for (0..slot_count) |index| {
        var header: failure_record.SlotHeader = undefined;
        const read = failure_record.slot_header_read(source, slot_count, @intCast(index), &header);
        if (read != .valid) continue;
        if (!header.answered() or header.operation != operation) continue;
        records += 1;
        try references.put(header.reference, {});
    }
    return .{ .records = records, .references = references.count() };
}
