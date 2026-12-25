//! The build's tests of a sidecar `[handle]` read as statements
//! (`annotation_handle_checks.zig`): which returns are the handle's own,
//! that each returns a literal status, that none refuses after a
//! write unless it keeps the writes, that a write that can miss says its
//! rows, and that a prefetch's and a handle's SQL is written out where
//! it is run. In a file of their own
//! because the scanner's tests are near the 256 KiB a file may have.

const std = @import("std");
const assert = std.debug.assert;
const scanner = @import("annotation_scanner.zig");
const handle_checks = @import("annotation_handle_checks.zig");
const sql = @import("annotation_sql.zig");
const build_diagnostic = @import("build_diagnostic.zig");

const Diagnostics = build_diagnostic.List;
const Expected = build_diagnostic.Expected;
const File = build_diagnostic.File;
const Kind = build_diagnostic.Kind;
const Span = build_diagnostic.Span;
const Annotation = scanner.Annotation;
const StatusSet = scanner.StatusSet;
const expect_errors = build_diagnostic.expect_errors;

const test_path = "src/t.ts";

/// `content` scanned as `src/t.ts`, its one `[handle]`'s statuses read
/// as the build reads them, and what was refused.
const TestHandle = struct {
    annotations: std.ArrayList(Annotation),
    diagnostics: Diagnostics,
    files: [1]File,
    statuses: StatusSet,

    fn init(content: []const u8) !TestHandle {
        return init_checked(content, .{});
    }

    /// The checks beside the statuses' and the refusals'.
    const Checks = struct {
        /// Each write's rows.
        rows: bool = false,
        /// That it ends by returning.
        returns: bool = false,
    };

    fn init_checked(content: []const u8, checks: Checks) !TestHandle {
        var handle: TestHandle = .{
            .annotations = std.ArrayList(Annotation).init(std.testing.allocator),
            .diagnostics = .{},
            .files = .{.{ .path = test_path, .content = content }},
            .statuses = .{},
        };
        errdefer handle.deinit();
        _ = try scanner.scan_file_content(
            std.testing.allocator,
            &handle.diagnostics,
            0,
            content,
            "//",
            test_path,
            &handle.annotations,
        );
        try expect_errors(&handle.files, &handle.diagnostics, &.{});
        for (handle.annotations.items) |ann| {
            if (ann.phase != .execute) continue;
            var code = try handle_checks.handle_read(
                std.testing.allocator,
                content,
                ann.binding.function,
                "//",
            );
            defer code.deinit();

            if (checks.returns) {
                try handle_checks.return_missing_check(
                    &handle.diagnostics,
                    std.testing.allocator,
                    ann,
                    content,
                    &code,
                );
            }
            handle_checks.refusal_after_write_check(&handle.diagnostics, ann, content, &code);
            if (checks.rows) {
                handle_checks.write_rows_check(&handle.diagnostics, ann, content, &code, "//");
            }
            handle.statuses = handle_checks.handle_statuses(
                &handle.diagnostics,
                ann,
                content,
                &code,
            );
            break;
        } else unreachable;
        return handle;
    }

    fn deinit(handle: *TestHandle) void {
        for (handle.annotations.items) |ann| {
            std.testing.allocator.free(ann.operation);
            std.testing.allocator.free(ann.file);
        }
        handle.annotations.deinit();
    }
};

/// The handle in `content` returns exactly `statuses` (and `ok`), and
/// none of its returns is refused.
fn test_statuses(content: []const u8, statuses: []const []const u8) !void {
    var handle = try TestHandle.init(content);
    defer handle.deinit();

    try expect_errors(&handle.files, &handle.diagnostics, &.{});
    for (statuses) |status| {
        if (!scanner.has_name(&handle.statuses, status)) {
            std.debug.print("not read: {s}\n", .{status});
            return error.TestExpectedEqual;
        }
    }
    const ok_extra: u8 = if (scanner.has_name(&handle.statuses, "ok")) 1 else 0;
    const ok_listed: u8 = for (statuses) |status| {
        if (std.mem.eql(u8, status, "ok")) break 1;
    } else 0;
    try std.testing.expectEqual(statuses.len + ok_extra - ok_listed, handle.statuses.len);
}

/// The handle in `content` is refused exactly as `expected` says, each
/// under `[handle] .t`.
fn test_refused(content: []const u8, expected: []const TestRefusal) !void {
    var handle = try TestHandle.init(content);
    defer handle.deinit();

    var wanted: [8]Expected = undefined;
    assert(expected.len <= wanted.len);
    for (expected, 0..) |refusal, index| {
        wanted[index] = .{
            .kind = refusal.kind,
            .path = test_path,
            .line = refusal.line,
            .column = refusal.column,
            .operation = "t",
        };
    }
    try expect_errors(&handle.files, &handle.diagnostics, wanted[0..expected.len]);
}

const TestRefusal = struct { kind: Kind, line: u32, column: u32 };

fn test_wrap(comptime body: []const u8) []const u8 {
    return "// [handle] .t\nexport function handle(ctx: HandleContext, db: WriteDb): string {\n" ++
        body ++ "}\n";
}

test "status: a string, an object's own status, a conditional of them" {
    try test_statuses(test_wrap(
        \\  if (!ctx.prefetched.order) return "not_found";
        \\  if (ctx.prefetched.order.done) return { status: "done" };
        \\  return ctx.data.full ? "sold_out" : 'ok';
        \\
    ), &.{ "not_found", "done", "sold_out", "ok" });
    // Nested conditionals, `as const`, parentheses, a session beside.
    try test_statuses(test_wrap(
        \\  return a ? (b ? "x" : "y") : c ? "z" as const : { status: "w", session: "signOut" };
        \\
    ), &.{ "x", "y", "z", "w" });
    // Over lines: a conditional goes on past a line break.
    try test_statuses(test_wrap(
        \\  return ctx.data.full
        \\    ? "sold_out"
        \\    : "ok";
        \\
    ), &.{"sold_out"});
    // `??` and `?.` are not a conditional's.
    try test_statuses(test_wrap(
        \\  return ctx.prefetched?.order ?? null ? "found" : "missing";
        \\
    ), &.{ "found", "missing" });
    // A `return` in a block with no `;`, and a multiline object.
    try test_statuses(test_wrap(
        \\  if (ctx.user === null) { return "not_signed_in" }
        \\  return {
        \\    status: "ok",
        \\    session: { signIn: ctx.user, revoke: true },
        \\  };
        \\
    ), &.{"not_signed_in"});
}

test "status: an arrow whose body is an expression returns it" {
    try test_statuses(
        \\// [handle] .t
        \\export const handle = (ctx: HandleContext) => ctx.prefetched.p ? "ok" : "not_found";
        \\
    , &.{"not_found"});
    try test_statuses(
        \\// [handle] .t
        \\export const handle = (ctx) => ({ status: "gone" });
        \\
    , &.{"gone"});
}

test "status: a return of a function written inside the handle is not read" {
    try test_statuses(test_wrap(
        \\  const big = ctx.prefetched.items.filter(function (i) { return i.qty > 5; });
        \\  const names = ctx.prefetched.items.map((i) => { return i.name; });
        \\  const total = { sum() { return 1; } };
        \\  function local(x: number): number { return x * 2; }
        \\  if (big.length > 0) { return "too_many"; }
        \\  return "ok";
        \\
    ), &.{"too_many"});
    // Nor words in comments, strings, templates or regular expressions.
    try test_statuses(test_wrap(
        \\  // return wrong;
        \\  /* return wrong; */
        \\  const s = "return wrong; {";
        \\  const t = `return ${"{"} wrong`;
        \\  const r = /{return}/;
        \\  return "ok";
        \\
    ), &.{});
}

test "status: a status that is not one written out is refused, at what is returned" {
    try test_refused(test_wrap(
        \\  const status = pick(ctx.prefetched);
        \\  return status;
        \\
    ), &.{.{ .kind = .status_not_literal, .line = 4, .column = 10 }});
    // A call, a template, a status inside a nested object, an object
    // without its own status, a shorthand.
    try test_refused(test_wrap(
        \\  if (a) return pick();
        \\  if (b) return `ok`;
        \\  if (c) return { result: { status: "x" } };
        \\  if (d) return { status };
        \\  return { status: kind };
        \\
    ), &.{
        .{ .kind = .status_not_literal, .line = 3, .column = 17 },
        .{ .kind = .status_not_literal, .line = 4, .column = 17 },
        .{ .kind = .status_not_literal, .line = 5, .column = 17 },
        .{ .kind = .status_not_literal, .line = 6, .column = 19 },
        .{ .kind = .status_not_literal, .line = 7, .column = 20 },
    });
    // One end of a conditional, and a return of nothing.
    try test_refused(test_wrap(
        \\  if (a) return b ? "ok" : other;
        \\  return;
        \\
    ), &.{
        .{ .kind = .status_not_literal, .line = 3, .column = 28 },
        .{ .kind = .status_not_literal, .line = 4, .column = 3 },
    });
}

test "status: a status a dispatch's argument names is not the handle's" {
    try test_statuses(test_wrap(
        \\  worker.notify(ctx.id, { status: "pending" });
        \\  return "ok";
        \\
    ), &.{});
}

test "status: a string that is not lowercase letters, digits and _ is spelled wrong" {
    try test_refused(test_wrap(
        \\  if (a) return "sold-out";
        \\  if (b) return "";
        \\  if (c) return { status: "Sold" };
        \\  return "ok";
        \\
    ), &.{
        .{ .kind = .status_spelling, .line = 3, .column = 17 },
        .{ .kind = .status_spelling, .line = 4, .column = 17 },
        .{ .kind = .status_spelling, .line = 5, .column = 27 },
    });
}

test "status: the statuses of a handle are slices of its file, read where returned" {
    const content = test_wrap(
        \\  return "sold_out";
        \\
    );
    var handle = try TestHandle.init(content);
    defer handle.deinit();

    const name = handle.statuses.get(0);
    try std.testing.expectEqualStrings("sold_out", name);
    const span = Span.of(content, name);
    try std.testing.expectEqualStrings("sold_out", span.text(content));
}

test "refusal after a write: a refusal before the write, or in another branch, is not one" {
    try test_statuses(test_wrap(
        \\  if (!ctx.prefetched.order) return "not_found";
        \\  db.execute("UPDATE orders SET paid = 1 WHERE id = ?1", ctx.id);
        \\  return "ok";
        \\
    ), &.{"not_found"});
    // An if/else chain: the write and the refusal never both run.
    try test_statuses(test_wrap(
        \\  if (ctx.data.a) {
        \\    db.execute("DELETE FROM carts WHERE id = ?1", ctx.id);
        \\  } else if (ctx.data.b) {
        \\    return "refused_b";
        \\  } else {
        \\    if (ctx.data.c) { return "refused_c"; }
        \\  }
        \\  return "ok";
        \\
    ), &.{ "refused_b", "refused_c" });
    // A write the build cannot reach the refusal from: in a function
    // of its own the handle returns before calling; and a return of
    // that function is not the handle's.
    try test_statuses(test_wrap(
        \\  if (ctx.data.empty) return "empty";
        \\  ctx.data.items.forEach((item) => { db.execute("DELETE FROM i WHERE id = ?1", item); });
        \\  const f = () => { db.execute("DELETE FROM j"); return "x"; };
        \\  return "ok";
        \\
    ), &.{"empty"});
    // Not a write: another object's `execute`, a member named `db`, a
    // call of `ctx`.
    try test_statuses(test_wrap(
        \\  other.db.execute("x");
        \\  ctx.write(["x"]);
        \\  plan.execute("x");
        \\  return "later";
        \\
    ), &.{"later"});
}

test "refusal after a write: a refusal a write or a dispatch reaches is refused, at its status" {
    try test_refused(test_wrap(
        \\  db.execute("UPDATE stock SET held = 1 WHERE id = ?1", ctx.id);
        \\  if (!ctx.data.paid) return "unpaid";
        \\  return "ok";
        \\
    ), &.{.{ .kind = .write_before_refusal, .line = 4, .column = 30 }});
    // A dispatch, a write, a conditional's end, an object's status.
    try test_refused(test_wrap(
        \\  worker.charge(ctx.id, {});
        \\  if (a) return b ? "ok" : "declined";
        \\  db.execute("DELETE FROM carts WHERE id = ?1", ctx.id);
        \\  return { status: "late" };
        \\
    ), &.{
        .{ .kind = .write_before_refusal, .line = 4, .column = 28 },
        .{ .kind = .write_before_refusal, .line = 6, .column = 20 },
    });
    // In a loop that writes, a refusal written before the write is
    // reached on the next turn.
    try test_refused(test_wrap(
        \\  for (const item of ctx.data.items) {
        \\    if (item.qty < 1) return "bad_quantity";
        \\    db.execute("INSERT INTO lines (id) VALUES (?1)", item.id);
        \\  }
        \\  return "ok";
        \\
    ), &.{.{ .kind = .write_before_refusal, .line = 4, .column = 30 }});
    // A write in a branch, a refusal after the chain: both run.
    try test_refused(test_wrap(
        \\  if (ctx.data.a) {
        \\    db.execute("DELETE FROM carts WHERE id = ?1", ctx.id);
        \\  }
        \\  return "after";
        \\
    ), &.{.{ .kind = .write_before_refusal, .line = 6, .column = 10 }});
}

test "refusal after a write: keep: true keeps the writes, and is refused where it says nothing" {
    try test_statuses(test_wrap(
        \\  db.execute("UPDATE users SET attempts = attempts + 1 WHERE id = ?1", ctx.id);
        \\  if (!ctx.data.match) return { status: "invalid_password", keep: true };
        \\  return "ok";
        \\
    ), &.{"invalid_password"});
    try test_refused(test_wrap(
        \\  if (a) return { status: "early", keep: true };
        \\  db.execute("DELETE FROM carts WHERE id = ?1", ctx.id);
        \\  return { status: "ok", keep: true };
        \\
    ), &.{
        .{ .kind = .keep_without_write, .line = 3, .column = 36 },
        .{ .kind = .keep_without_write, .line = 5, .column = 26 },
    });
    // `keep` that is not `true` is not read as keeping: a refusal.
    try test_refused(test_wrap(
        \\  db.execute("DELETE FROM carts WHERE id = ?1", ctx.id);
        \\  return { status: "held", keep: false };
        \\
    ), &.{.{ .kind = .write_before_refusal, .line = 4, .column = 20 }});
}

/// The handle whose body is `body` ends by returning, or, with a
/// `line`, is refused at the `}` there (its own, on the last line).
fn test_ends(comptime body: []const u8, line_refused: ?u32) !void {
    var handle = try TestHandle.init_checked(test_wrap(body), .{ .returns = true });
    defer handle.deinit();

    const expected: []const Expected = if (line_refused) |line| &.{.{
        .kind = .handle_return_missing,
        .path = test_path,
        .line = line,
        .column = 1,
        .operation = "t",
    }} else &.{};
    try expect_errors(&handle.files, &handle.diagnostics, expected);
}

test "return missing: a handle that returns or throws at its end, or in every branch" {
    const ends = [_][]const u8{
        "  return \"ok\";\n",
        "  throw new Error(\"no\");\n",
        "  { return \"ok\"; }\n",
        // Without `;`, and over lines.
        "  const id = ctx.id\n  return ctx.data.full\n    ? \"sold_out\"\n    : \"ok\"\n",
        // An `else`, in braces, without, and in a chain.
        "  if (ctx.id) { return \"a\"; } else { return \"ok\"; }\n",
        "  if (ctx.id) return \"a\"; else return \"ok\";\n",
        "  if (ctx.id) return \"a\"; else if (ctx.now) return \"b\"; else return \"ok\";\n",
        "  if (ctx.id) if (ctx.now) return \"a\"; else return \"b\"; else return \"ok\";\n",
        // A `switch` with its `default`: a case falls into the next.
        "  switch (ctx.id) { case 1: case 2: return \"a\"; default: return \"ok\"; }\n",
        "  switch (ctx.id) { default: return \"ok\"; case 1: { return \"a\"; } }\n",
        "  switch (ctx.id) { case 1: ctx.now; default: throw 1; }\n",
        // A `try`: with its `catch`, or by its `finally` alone.
        "  try { return \"ok\"; } catch (e) { return \"a\"; }\n",
        "  try { return \"ok\"; } catch { throw 1; } finally { ctx.now; }\n",
        "  try { ctx.now; } finally { return \"ok\"; }\n",
        "  try { return \"ok\"; } finally { ctx.now; }\n",
        // After a loop.
        "  for (const a of ctx.data) { if (a) return \"a\"; }\n  return \"ok\";\n",
        "  do { ctx.now; } while (ctx.id);\n  return \"ok\";\n",
        // A word inside a string, a comment, a member or a key is none.
        "  const o = { default: 1, if: 2 };\n  o.return; // else\n  return \"ok\";\n",
    };
    inline for (ends) |body| {
        try test_ends(body, null);
    }
    // An arrow whose body is an expression returns it.
    var arrow = try TestHandle.init_checked(
        "// [handle] .t\nexport const handle = () => \"ok\";\n",
        .{ .returns = true },
    );
    defer arrow.deinit();

    try expect_errors(&arrow.files, &arrow.diagnostics, &.{});
}

test "return missing: a handle with a path to its end is refused at its last brace" {
    const falls = [_][]const u8{
        "",
        "  ctx.now;\n",
        "  if (ctx.id) return \"ok\";\n",
        "  if (ctx.id) { return \"ok\"; } else { ctx.now; }\n",
        "  if (ctx.id) { return \"ok\"; } else if (ctx.now) { return \"a\"; }\n",
        // The `else` is the inner `if`'s.
        "  if (ctx.id) if (ctx.now) return \"a\"; else return \"ok\";\n",
        // No `default`; a `break`, also one in a branch.
        "  switch (ctx.id) { case 1: return \"a\"; case 2: return \"ok\"; }\n",
        "  switch (ctx.id) { case 1: break; default: return \"ok\"; }\n",
        "  switch (ctx.id) { case 1: if (ctx.now) break; return \"a\"; default: return \"ok\"; }\n",
        "  switch (ctx.id) { case 1: return \"a\"; default: ctx.now; }\n",
        "  try { return \"ok\"; } catch (e) { ctx.now; }\n",
        "  try { ctx.now; } catch (e) { return \"ok\"; }\n",
        // A loop never counts: it may not run.
        "  for (const a of ctx.data) { return \"ok\"; }\n",
        "  while (true) { return \"ok\"; }\n",
        "  do { return \"ok\"; } while (true);\n",
        "  for (;;) return \"ok\";\n",
        // Out of a block by its label.
        "  out: { if (ctx.id) break out; return \"ok\"; }\n",
        // A return of a function written inside is not the handle's.
        "  ctx.data.map(function (a) { return \"ok\"; });\n",
        "  ctx.data.map((a) => { return \"ok\"; });\n",
        "  // return \"ok\";\n",
    };
    inline for (falls) |body| {
        try test_ends(body, if (body.len == 0) 3 else 4);
    }
}

/// The handle in `content`, its writes' rows checked, is refused exactly
/// as `expected` says.
fn test_rows_refused(content: []const u8, expected: []const TestRefusal) !void {
    var handle = try TestHandle.init_checked(content, .{ .rows = true });
    defer handle.deinit();

    var wanted: [16]Expected = undefined;
    assert(expected.len <= wanted.len);
    for (expected, 0..) |refusal, index| {
        wanted[index] = .{
            .kind = refusal.kind,
            .path = test_path,
            .line = refusal.line,
            .column = refusal.column,
            .operation = "t",
        };
    }
    try expect_errors(&handle.files, &handle.diagnostics, wanted[0..expected.len]);
}

test "rows: a write that can miss says its rows, a whole number or \"any\"" {
    try test_rows_refused(test_wrap(
        \\  db.execute("UPDATE orders SET paid = 1 WHERE id = ?1", ctx.id).expectRows(1);
        \\  db.execute(
        \\    `DELETE FROM carts
        \\     WHERE id = ?1`,
        \\    ctx.id,
        \\  )
        \\    // Over lines, a comment between.
        \\    .expectRows("any");
        \\  db.execute("UPDATE stock SET n = n - 1 WHERE id = ?1", ctx.id).expectRows(0);
        \\  db.execute("insert into t (id) values (?1) on conflict (id) do nothing", ctx.id)
        \\    .expectRows(4294967295);
        \\  db.execute('INSERT OR IGNORE INTO t (id) VALUES (?1)', ctx.id).expectRows("any");
        \\  db.execute("INSERT INTO t (id) VALUES (1), (2)").expectRows(2);
        \\  db.execute("WITH a AS (SELECT 1) INSERT INTO t SELECT * FROM a").expectRows(1);
        \\  return "ok";
        \\
    ), &.{});
    // Not a write that can miss: an INSERT of one row, `ON CONFLICT`
    // inside a string or a comment of the SQL, in any quote; one that
    // fails rather than miss (`OR FAIL`, `OR ABORT`, `OR ROLLBACK`); a
    // dispatch; SQL not written out is refused for that, not here.
    try test_rows_refused(test_wrap(
        \\  db.execute("INSERT INTO t (id, note) VALUES (?1, 'on conflict')", ctx.id);
        \\  db.execute('INSERT INTO t (id) VALUES (?1) -- on conflict', ctx.id);
        \\  db.execute(`INSERT INTO t
        \\    DEFAULT VALUES`);
        \\  db.execute("INSERT OR FAIL INTO t (id) VALUES (?1)", ctx.id);
        \\  db.execute('INSERT OR ABORT INTO t (id) VALUES (\'a\')');
        \\  db.execute("INSERT OR ROLLBACK INTO t (id) VALUES ((SELECT max(id) FROM t))");
        \\  worker.update_all(ctx.id, {});
        \\  db.execute(sql, ctx.id);
        \\  db.execute(`UPDATE ${table} SET a = 1`, ctx.id);
        \\  return "ok";
        \\
    ), &.{});
}

test "rows: unsaid, refused at the call; a count not written out, at the count" {
    try test_rows_refused(test_wrap(
        \\  db.execute("UPDATE orders SET paid = 1 WHERE id = ?1", ctx.id);
        \\  db.execute(" delete from carts where id = ?1", ctx.id);
        \\  db.execute("INSERT INTO t (id) VALUES (?1) ON CONFLICT(id) DO UPDATE SET n = 1", ctx.id);
        \\  db.execute("UPDATE a SET b = 1").expectRows(count);
        \\  db.execute("UPDATE a SET b = 2").expectRows(-1);
        \\  db.execute("UPDATE a SET b = 3").expectRows(4294967296);
        \\  db.execute("UPDATE a SET b = 4").expectRows("all");
        \\  db.execute("UPDATE a SET b = 5").expectRow(1);
        \\  db.execute('UPDATE a SET b = \'6\'');
        \\  db.execute(`
        \\    DELETE FROM a`);
        \\  db.execute("INSERT OR IGNORE INTO t (id) VALUES (?1)", ctx.id);
        \\  db.execute("INSERT INTO t (id) VALUES (1), (?1)", ctx.id);
        \\  db.execute("INSERT INTO t (id) SELECT id FROM u");
        \\  db.execute("WITH gone AS (SELECT 1) DELETE FROM t WHERE id IN gone");
        \\  db.execute("\x55PDATE a SET b = 7");
        \\  return "ok";
        \\
    ), &.{
        .{ .kind = .write_rows_unstated, .line = 3, .column = 3 },
        .{ .kind = .write_rows_unstated, .line = 4, .column = 3 },
        .{ .kind = .write_rows_unstated, .line = 5, .column = 3 },
        .{ .kind = .write_rows_unstated, .line = 6, .column = 47 },
        .{ .kind = .write_rows_unstated, .line = 7, .column = 47 },
        .{ .kind = .write_rows_unstated, .line = 8, .column = 47 },
        .{ .kind = .write_rows_unstated, .line = 9, .column = 47 },
        .{ .kind = .write_rows_unstated, .line = 10, .column = 3 },
        .{ .kind = .write_rows_unstated, .line = 11, .column = 3 },
        .{ .kind = .write_rows_unstated, .line = 12, .column = 3 },
        .{ .kind = .write_rows_unstated, .line = 14, .column = 3 },
        .{ .kind = .write_rows_unstated, .line = 15, .column = 3 },
        .{ .kind = .write_rows_unstated, .line = 16, .column = 3 },
        .{ .kind = .write_rows_unstated, .line = 17, .column = 3 },
        .{ .kind = .write_rows_unstated, .line = 18, .column = 3 },
    });
}

/// The prefetch and the handle in `content`, their SQL checked, are
/// refused exactly as `expected` says, each under its annotation of `.t`.
fn test_sql_refused(content: []const u8, expected: []const TestRefusal) !void {
    var annotations = std.ArrayList(Annotation).init(std.testing.allocator);
    defer {
        for (annotations.items) |ann| {
            std.testing.allocator.free(ann.operation);
            std.testing.allocator.free(ann.file);
        }
        annotations.deinit();
    }

    var diagnostics: Diagnostics = .{};
    const files = [1]File{.{ .path = test_path, .content = content }};
    _ = try scanner.scan_file_content(
        std.testing.allocator,
        &diagnostics,
        0,
        content,
        "//",
        test_path,
        &annotations,
    );
    try expect_errors(&files, &diagnostics, &.{});
    var checked: u32 = 0;
    for (annotations.items) |ann| {
        if (ann.phase != .prefetch and ann.phase != .execute) continue;
        sql.calls_check(&diagnostics, ann, content, "//");
        checked += 1;
    }
    assert(checked > 0);
    var wanted: [12]Expected = undefined;
    assert(expected.len <= wanted.len);
    for (expected, 0..) |refusal, index| {
        wanted[index] = .{
            .kind = refusal.kind,
            .path = test_path,
            .line = refusal.line,
            .column = refusal.column,
            .operation = "t",
        };
    }
    try expect_errors(&files, &diagnostics, wanted[0..expected.len]);
}

test "sql: written out where it is run, as a string or a template with no ${}" {
    try test_sql_refused(
        \\// [prefetch] .t
        \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
        \\  const q = String(ctx.data.q ?? "");
        \\  return {
        \\    one: db.query("SELECT id FROM t WHERE id = ?1", ctx.id),
        \\    all: db.queryAll('SELECT id FROM t WHERE name LIKE ?1 LIMIT 5', `%${q}%`),
        \\    over_lines: db.queryAll(
        \\      // A comment before it, and after.
        \\      `SELECT id
        \\       FROM t
        \\       LIMIT 5` /* the end */,
        \\      ctx.id,
        \\    ),
        \\  };
        \\}
        \\
        \\// [handle] .t
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  db.execute("INSERT INTO t (id) VALUES (?1)", ctx.id);
        \\  db.execute( "INSERT INTO t (id) VALUES (?1)", ctx.id );
        \\  db.execute(`UPDATE t SET n = 1 WHERE id = ?1`, ctx.id).expectRows(1);
        \\  // db.execute(sql) in a comment, and in a string:
        \\  const note = "db.execute(sql)";
        \\  // Another's `db`, and a name that is not the SDK's.
        \\  ctx.other.db.query(sql);
        \\  mydb.execute(sql);
        \\  db.executeLater(sql);
        \\  return "ok";
        \\}
        \\
    , &.{});
}

test "sql: a constant, a join, a template with ${}, a tag or a call is refused at it" {
    try test_sql_refused(
        \\// [prefetch] .t
        \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
        \\  return {
        \\    a: db.query(SQL_ONE, ctx.id),
        \\    b: db.queryAll("SELECT id FROM t " + "LIMIT 5"),
        \\    c: db.queryAll(`SELECT id FROM t WHERE id IN (${list}) LIMIT 5`),
        \\    d: db.query(sql`SELECT 1`),
        \\    e: db.query(),
        \\  };
        \\}
        \\
        \\// [handle] .t
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  db.execute(statements.paid, ctx.id);
        \\  db.execute(build("orders"), ctx.id);
        \\  db.execute(declaration);
        \\  db.execute(sql, ctx.id);
        \\  db.execute("UPDATE t SET a = 1 WHERE id = ?1"
        \\    + " AND b = 2", ctx.id).expectRows(1);
        \\  return "ok";
        \\}
        \\
    , &.{
        .{ .kind = .sql_not_literal, .line = 4, .column = 17 },
        .{ .kind = .sql_not_literal, .line = 5, .column = 20 },
        .{ .kind = .sql_not_literal, .line = 6, .column = 20 },
        .{ .kind = .sql_not_literal, .line = 7, .column = 17 },
        .{ .kind = .sql_not_literal, .line = 8, .column = 16 },
        .{ .kind = .sql_not_literal, .line = 14, .column = 14 },
        .{ .kind = .sql_not_literal, .line = 15, .column = 14 },
        .{ .kind = .sql_not_literal, .line = 16, .column = 14 },
        .{ .kind = .sql_not_literal, .line = 17, .column = 14 },
        .{ .kind = .sql_not_literal, .line = 18, .column = 14 },
    });
}

test "sql: read in any quote, escapes decoded, against what its phase may run" {
    try test_sql_refused(
        \\// [prefetch] .t
        \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
        \\  return {
        \\    a: db.query('DELETE FROM t'),
        \\    b: db.query(`WITH x AS (SELECT 1) SELECT * FROM x`),
        \\    c: db.query("\x53ELECT 1"),
        \\    d: db.query(`REPLACE INTO t VALUES (1)`),
        \\    e: db.query('SELECT * FROM tiger_web_log'),
        \\  };
        \\}
        \\
        \\// [handle] .t
        \\export function handle(ctx: HandleContext, db: WriteDb): string {
        \\  db.execute('SELECT 1');
        \\  db.execute(`REPLACE INTO t VALUES (1)`);
        \\  db.execute("INSERT OR REPLACE INTO t VALUES (1)");
        \\  db.execute('UPDATE OR REPLACE t SET a = 1').expectRows(1);
        \\  db.execute("WITH x AS (SELECT 1) DELETE FROM t").expectRows("any");
        \\  db.execute("PRAGMA journal_mode = OFF");
        \\  db.execute('\x52EPLACE INTO t VALUES (1)');
        \\  return "ok";
        \\}
        \\
    , &.{
        .{ .kind = .prefetch_sql_not_select, .line = 4, .column = 18 },
        .{ .kind = .prefetch_sql_not_select, .line = 7, .column = 18 },
        .{ .kind = .sql_names_reserved_table, .line = 8, .column = 18 },
        .{ .kind = .handle_sql_not_write, .line = 14, .column = 15 },
        .{ .kind = .write_replace, .line = 15, .column = 15 },
        .{ .kind = .write_replace, .line = 16, .column = 15 },
        .{ .kind = .write_replace, .line = 17, .column = 15 },
        .{ .kind = .handle_sql_not_write, .line = 19, .column = 15 },
        .{ .kind = .write_replace, .line = 20, .column = 15 },
    });
}

test "sql: a value longer than the server runs is refused at its argument" {
    const longest = "SELECT 1" ++ " " ** (sql.text_max - "SELECT 1".len);
    try test_sql_refused(
        "// [prefetch] .t\nexport function prefetch(ctx: PrefetchContext, db: PrefetchDb) {\n" ++
            "  return {\n    a: db.query('" ++ longest ++ "'),\n" ++
            "    b: db.query(`" ++ longest ++ " `),\n  };\n}\n",
        &.{.{ .kind = .sql_too_long, .line = 5, .column = 17 }},
    );
}
