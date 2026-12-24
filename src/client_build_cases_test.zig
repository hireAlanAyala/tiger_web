//! The sixth experiment's tests of its build, ported case by case to this
//! build: `tests/rewrite.test.js` and `tests/build.test.js` of
//! kissly-light-state-experiment-6. Each case keeps the experiment's
//! files, paths and the import line it prepends (`head_rewrite`,
//! `head_build`); a refusal is checked by its kind (the experiment's
//! names mapped to ours) and, where build.test.js checks it, by its
//! place: the byte offset of the n-th occurrence of the experiment's
//! needle. A pass is checked by what node can see: no refusal, the
//! table (`Output.table`) and the copies (`Output.copies`).
//!
//! How this build differs from the experiment's, by design:
//!
//! - A project none of whose literals writes the client's syntax is
//!   built as it was: nothing refused. So a refused case is built beside
//!   a page that writes the client (`examples_client.beside`), as the
//!   examples of `client_build_test.zig` are.
//! - Every refusal is collected, not only the first: a refusal is found
//!   among them.
//! - The script encoder is `value(...)`, not the experiment's
//!   `script(...)`.
//! - The table holds compiled functions by id, each after the place of
//!   its text (`// path:line:column`), not the experiment's maps of
//!   keys: an entry is counted, or found by its code.
//! - Some of the experiment's kinds are split into several of ours:
//!   framework-name (an attribute, a marker comment, an answer script, a
//!   failure element), hole-in-tag (a <script>'s attribute has its own),
//!   binding-not-closed (the attribute's quote inside {{ }} is
//!   client_binding_quote_ends); context-unknown, a literal that starts
//!   inside a tag, is client_literal_starts_in_tag.
//!
//! Cases left out because this build disagrees with the experiment (the
//! case is refused here and built there, or refused with another kind):
//! rewrite.test.js's `js(code)` case (c_js) and its line-number case
//! (c_lines) are refused here (client_backslash); build.test.js's three
//! cases of a backtick or a backslash of the client code's own are
//! refused here as client_script_not_closed or client_backslash, not as
//! a syntax error.
//!
//! What cannot be checked here: what a browser or node does with the
//! copy that runs. The engine's own tests (`packages/client`) cover it.
//! rewrite.test.js's checks of that kind, grouped:
//!
//! With the engine, in Chromium:
//! - [1] c_choice: a click runs b1's handler (window.__hit is 1), b2's never runs.
//! - [2] c_split: the title the browser reads ('Hi Ada!'). ([1] c_quoted,
//!   'a "b" <c>' there, is refused here: client_literal_ends_open.)
//! - [3] c_helper_a, c_helper_b: the helper's handler runs once per click (__rows 2, 1).
//! - [3] c_helper_a: the buttons' data-k-h-click read in the page is one id.
//! - [4] c_map: a click on the second item shows 'b'; three items carry a handler.
//! - [5] c_text: the text the page shows holds the mail's {{name}}.
//! - [6] c_ctx: no element carries a handler or an on* attribute; the
//!   textarea's value, the title's text and the signal's value (kissly.debug).
//! - c_glued: the bound title is 'G', both handlers run, hidden is false.
//! - [7] c_quotes: both handlers run, the title is 'single', #up's attributes.
//! - [9] c_svg: r and viewBox as attributes, the text 'L', the circle's handler runs.
//! - c_controls: the ten properties the engine sets (value, disabled,
//!   textarea, class 'btn off x', texts, checked).
//! - c_nohead, c_nohtml: the text 'ok', one script in <head>.
//! - js code (c_js): the title the code sets.
//! - [item 6] c_db: markup from the database never runs its handler.
//! - every built case: no policy violation.
//!
//! Without the engine, in Chromium:
//! - c_quotes, c_svg, c_controls: what the page shows (the promises of
//!   client-light-state), and no handler ran, no policy violation.
//!
//! Development's report (in Chromium):
//! - c_db: development reports the unmarked <button> once, at arrival,
//!   and the browser refuses it (one script-src-attr violation).
//!
//! Running the copy in node (the line-number case, left out above):
//! - a render that throws on line 17 of the source reports line 17.
//! - the padding adds nothing to the page (no backslash, markers present).

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const client_build = @import("client_build.zig");
const diagnostic = @import("build_diagnostic.zig");
const examples_client = @import("build_diagnostic_examples_client.zig");

const Kind = diagnostic.Kind;
const File = diagnostic.File;
const TestBuild = client_build.TestBuild;

/// The line rewrite.test.js prepends to every file.
const head_rewrite = "import { esc, value, html, js, signals } from \"tigerweb-node\";\n";
/// A signals script that declares `n`: what makes a project of one
/// file the client's, where the file's own page only reads `n`.
const signals_n = "export const signals = `<script type=\"kissly\">sig n = 0;</script>`;\n";
/// The line build.test.js prepends to every file.
const head_build = "import { esc, script } from \"tigerweb-node\";\n";

/// build.test.js's operations (the experiment's `OPERATIONS`);
/// rewrite.test.js's project routes none.
const operations_build = [_]client_build.Operation{
    operation("save_note"),
    operation("add_to_cart"),
    operation("cancel_order"),
};

fn operation(comptime name: []const u8) client_build.Operation {
    return .{
        .name = name,
        .method = "POST",
        .path = "/notes",
        .params = &.{},
        .live = false,
        .read = false,
    };
}

fn build_done(result: *TestBuild) void {
    result.deinit();
    testing.allocator.destroy(result);
}

fn errors_print(result: *const TestBuild) void {
    for (result.list.errors_slice()) |found| {
        const content = result.files[found.file].content;
        const end = @min(content.len, found.span.start + 24);
        std.debug.print("  {s} file {d} at {d}: '{s}'\n", .{
            @tagName(found.kind),
            found.file,
            found.span.start,
            content[found.span.start..end],
        });
    }
}

/// The byte offset of the `n`-th occurrence of `needle` in `source`:
/// the experiment's `at(src, needle, n)`.
fn offset_of(source: []const u8, needle: []const u8, n: u32) u32 {
    assert(n > 0);
    assert(needle.len > 0);
    var from: usize = 0;
    var found: usize = 0;
    for (0..n) |_| {
        found = std.mem.indexOfPos(u8, source, from, needle).?;
        from = found + 1;
    }
    return @intCast(found);
}

const Place = struct { file: u16, offset: u32 };

/// `files` built beside a page that writes the client, refused with
/// `kind`, at `place` when one is given.
fn refused_check(
    files: []const File,
    operations: []const client_build.Operation,
    kind: Kind,
    place: ?Place,
) !void {
    var files_beside: [4]File = undefined;
    assert(files.len < files_beside.len);
    for (files, 0..) |file, index| files_beside[index] = file;
    files_beside[files.len] = examples_client.beside;
    const result = try client_build.test_build(files_beside[0 .. files.len + 1], operations);
    defer build_done(result);

    for (result.list.errors_slice()) |found| {
        if (found.kind != kind) continue;
        if (place) |at| {
            if (found.file != at.file) continue;
            if (found.span.start != at.offset) continue;
        }
        return;
    }
    std.debug.print("not refused as {s} at {?d}; the build said:\n", .{
        @tagName(kind),
        if (place) |at| at.offset else null,
    });
    errors_print(result);
    return error.TestNotRefused;
}

/// rewrite.test.js's refusal: one file, no operations, checked by kind.
fn refused(path: []const u8, source: []const u8, kind: Kind) !void {
    try refused_check(&.{.{ .path = path, .content = source }}, &.{}, kind, null);
}

/// build.test.js's refusal: one file, by kind and at the `n`-th `needle`.
fn refused_at(
    path: []const u8,
    source: []const u8,
    kind: Kind,
    needle: []const u8,
    n: u32,
) !void {
    try refused_check(
        &.{.{ .path = path, .content = source }},
        &operations_build,
        kind,
        .{ .file = 0, .offset = offset_of(source, needle, n) },
    );
}

/// rewrite.test.js's `all`: refused with `kind`, and the kinds of every
/// refusal are `kinds`, as a set.
fn refused_kinds(path: []const u8, source: []const u8, kind: Kind, kinds: []const Kind) !void {
    try refused(path, source, kind);
    const result = try client_build.test_build(&.{
        .{ .path = path, .content = source },
        examples_client.beside,
    }, &.{});
    defer build_done(result);

    var ok = result.list.errors_total == result.list.errors_slice().len;
    for (result.list.errors_slice()) |found| {
        if (std.mem.indexOfScalar(Kind, kinds, found.kind) == null) ok = false;
    }
    for (kinds) |expected| {
        for (result.list.errors_slice()) |found| {
            if (found.kind == expected) break;
        } else ok = false;
    }
    if (!ok) {
        std.debug.print("refused with other kinds; the build said:\n", .{});
        errors_print(result);
        return error.TestOtherKinds;
    }
}

/// `files` built with no refusal; the caller frees the result
/// (`build_done`).
fn built(files: []const File, operations: []const client_build.Operation) !*TestBuild {
    const result = try client_build.test_build(files, operations);
    if (result.list.errors_total == 0) return result;
    std.debug.print("refused; the build said:\n", .{});
    errors_print(result);
    build_done(result);
    return error.TestRefused;
}

/// The entries of the table's `name` section (`handlers`, `texts`,
/// `attrs`, `scripts`), from its opening line to its closing brace.
fn table_section(table: []const u8, comptime name: []const u8) []const u8 {
    const open = "\nconst " ++ name ++ " = {";
    const start = std.mem.indexOf(u8, table, open).? + open.len;
    const end = std.mem.indexOfPos(u8, table, start, "\n}\n").?;
    assert(start <= end);
    return table[start..end];
}

/// How many entries a section holds: each follows its place's line.
fn entries_count(table: []const u8, comptime name: []const u8) usize {
    return std.mem.count(u8, table_section(table, name), "\n  // ");
}

/// `pattern` at `text`'s start, `#` matching a run of digits (an id).
fn pattern_at(text: []const u8, pattern: []const u8) bool {
    var at: usize = 0;
    for (pattern) |char| {
        if (char == '#') {
            const start = at;
            while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
            if (at == start) return false;
        } else {
            if (at == text.len or text[at] != char) return false;
            at += 1;
        }
    }
    return true;
}

fn pattern_count(text: []const u8, pattern: []const u8) usize {
    assert(pattern.len > 0);
    var count: usize = 0;
    for (0..text.len) |start| {
        if (pattern_at(text[start..], pattern)) count += 1;
    }
    return count;
}

fn expect_pattern(text: []const u8, pattern: []const u8) !void {
    if (pattern_count(text, pattern) > 0) return;
    std.debug.print("not found: {s}\nin:\n{s}\n", .{ pattern, text });
    return error.TestPatternNotFound;
}

/// The source with the engine's script element after the first `after`:
/// a copy the build marked nothing in.
fn expect_copy_tagged(
    result: *TestBuild,
    source: []const u8,
    copy: []const u8,
    after: []const u8,
) !void {
    const arena = result.arena.allocator();
    const tag = try client_build.engine_tag(arena, result.output.digest);
    const at = std.mem.indexOf(u8, source, after).? + after.len;
    const expected = try std.mem.concat(arena, u8, &.{ source[0..at], tag, source[at..] });
    try testing.expectEqualStrings(expected, copy);
}

/// The `// path:line:column` line the table writes before an entry
/// whose text is at the `needle` of `source`.
fn place_line(
    result: *TestBuild,
    path: []const u8,
    source: []const u8,
    needle: []const u8,
) ![]const u8 {
    const at = diagnostic.location(source, offset_of(source, needle, 1));
    return std.fmt.allocPrint(
        result.arena.allocator(),
        "\n  // {s}:{d}:{d}\n",
        .{ path, at.line, at.column },
    );
}

// =====================================================================
// rewrite.test.js: the refusals (each by its kind)
// =====================================================================

// The experiment's name: [1 starts/ends in a tag] a literal ends inside a tag, the next starts
//  inside it (glued with +)
test "client_build cases: a literal ends inside a tag, the next starts inside it (glued with +)" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return '<button id=\"b\" ' + 'onclick=\"window.__hit = 1\">x</button>';\n" ++
        "}";
    try refused_kinds("handlers/x.ts", source, .client_literal_ends_in_tag, &.{
        .client_literal_ends_in_tag,
        .client_literal_starts_in_tag,
    });
}

test "client_build cases: [1 starts/ends in a tag] a server value glued into a tag with +" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return '<p id=\"p\" ' + esc(ctx.v) + '>x</p>';\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_literal_ends_in_tag);
}

// The experiment's name: [1 starts/ends in a tag] a literal in a ${} that opens a value and leaves
//  it open
test "client_build cases: a literal in a ${} that opens a value and leaves it open" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return `<p ${ctx.c ? `title=\"` : \"\"}>x</p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_nested_literal_changes_context);
}

test "client_build cases: [1 starts/ends in a tag] a literal in a ${} that closes the tag" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return `<p ${ctx.c ? ` class=\"a\">` : \"\"}x</p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_nested_literal_changes_context);
}

// The experiment's name: [2 value split by a hole] a server value beside a {{ }} in one attribute
test "client_build cases: a server value beside a {{ }} in one attribute" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return `<p><script type=\"kissly\">sig greet = \"Hi\";</script><b " ++
        "title=\"{{greet}} ${esc(ctx.n)}\">x</b></p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_hole_beside_binding);
}

test "client_build cases: [2 value split by a hole] a server value inside a handler" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return `<button onclick=\"window.pick(${ctx.id})\">x</button>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_hole_in_handler);
}

test "client_build cases: [2 value split by a hole] a server value beside a {{ }} in a textarea" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig tb = " ++
        "\"\";</script><textarea>${esc(ctx.a)} {{tb}}</textarea></div>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_hole_beside_binding);
}

test "client_build cases: [hole positions] a server value between attributes (a variable)" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return `<div ${ctx.attrs}>x</div>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_hole_in_tag);
}

test "client_build cases: [hole positions] a server value between attributes (through esc)" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return `<div ${esc(ctx.attrs)}>x</div>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_hole_in_tag);
}

test "client_build cases: [hole positions] a choice whose branch is a variable" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return `<div ${ctx.c ? ctx.attrs : \"\"}>x</div>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_hole_in_tag);
}

test "client_build cases: [hole positions] an unquoted value" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return `<table><tr><td colspan=${ctx.n}>x</td></tr></table>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_hole_unquoted);
}

test "client_build cases: [hole positions] a tag name" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return `<h${ctx.n}>x</h1>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_hole_in_tag);
}

test "client_build cases: [hole positions] an attribute name" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return `<p data-${ctx.k}=\"1\">x</p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_hole_in_tag);
}

test "client_build cases: [hole positions] a comment" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return `<p>x</p><!--${esc(ctx.c)}-->`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_hole_in_comment);
}

test "client_build cases: [hole positions] a <script>'s attribute" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return `<script src=\"${esc(ctx.u)}\"></script>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_hole_in_script_attribute);
}

test "client_build cases: [7 quoting] an unquoted handler" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return `<button onclick=go()>x</button>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_handler_unquoted);
}

test "client_build cases: [7 quoting] an unquoted binding" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return `<p><script type=\"kissly\">sig uq = \"\";</script><b " ++
        "title={{uq}}>x</b></p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_binding_unquoted);
}

test "client_build cases: [framework names] a data-k- attribute written by hand" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return `<p data-k-h-click=\"0\">x</p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_framework_attribute);
}

test "client_build cases: [framework names] a comment in the marker's form" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return `<p><!--k:0-->x<!--/k--></p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_marker_comment);
}

test "client_build cases: [framework names] a kissly-answer script" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return `<p><script type=\"kissly-answer\">at x</script></p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_answer_script);
}

test "client_build cases: [framework names] a handler on #kissly-failure" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return `<div id=\"kissly-failure\" onclick=\"go()\"></div>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_failure_element);
}

test "client_build cases: [tagged] a handler in a tagged template" {
    const source = head_rewrite ++
        "const tag = (s, ...v) => s.raw.join(\"\");\n" ++
        "export function render() {\n" ++
        "  return tag`<b onclick=\"window.__t = 1\">x</b>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_tagged_template);
}

// The experiment refused this (handler-outside-markup). This build does
// not: a string that holds no tag is no markup, and one glued into a
// tag is refused where it is glued (`client_literal_ends_in_tag`,
// `client_hole_in_tag`). The owner's ruling after the second review:
// `"UPDATE presence SET online='1'"` is such a string too.
test "client_build cases: [5 not markup] a handler in a string with no tag is left alone" {
    const source = head_rewrite ++
        "export const attrs = 'onclick=\"save()\"';";
    const result = try built(&.{
        .{ .path = "handlers/x.ts", .content = source },
        examples_client.beside,
    }, &.{});
    defer build_done(result);

    try testing.expectEqualStrings(source, result.output.copies[0]);
}

// The experiment's name: [5 not markup] a SQL string whose < touches a letter (a < b with no
//  spaces)
test "client_build cases: a SQL string whose < touches a letter (a < b with no spaces)" {
    const source = head_rewrite ++
        "export const sql = \"SELECT * FROM t WHERE price<max AND id = ?\";";
    try refused("handlers/x.ts", source, .client_literal_ends_in_tag);
}

test "client_build cases: [title] {{ }} in <title>" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return `<html><head><title>{{t}}</title></head></html>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_binding_in_title);
}

test "client_build cases: [dup] the same handler twice on a tag" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return `<p onclick=\"window.a = 1\" onclick=\"window.b = 1\">x</p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_attribute_duplicate);
}

// The experiment's name: [framework names] a script type spelled with a character reference (the
//  browser reads kissly)
test "client_build cases: [framework names] a script type spelled with a character reference" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return `<p><script type=\"&#107;issly\">sig enc = 1;</script></p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_script_type_encoded);
}

// The experiment's name: [6 contexts] a handler inside <noscript> (text when navigated, markup in
//  DOMParser)
test "client_build cases: a handler inside <noscript> (text when navigated, markup in DOMParser)" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return `<p><noscript><b onclick=\"window.__no = " ++
        "4\">n</b></noscript></p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_live_in_noscript);
}

// The experiment's name: [6 contexts] <noscript> whose markup reading ends elsewhere (a comment
//  holding </noscript>)
test "client_build cases: [6 contexts] <noscript> whose markup reading ends elsewhere" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return `<p><noscript><!-- </noscript><b>x</b> --></noscript></p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_raw_text_read_two_ways);
}

test "client_build cases: [6 contexts] a server value between attributes inside <noscript>" {
    const source = head_rewrite ++
        "export function render(ctx) {\n" ++
        "  return `<p><noscript><b ${esc(ctx.a)}>n</b></noscript></p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_raw_text_read_two_ways);
}

test "client_build cases: [framework names] a bogus comment in the marker's form (<!k:0>)" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return `<p><!k:0>x</p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_markup_declaration);
}

// The experiment's name: [9 svg] a handler inside <svg><style> (raw text to the build, markup to
//  the browser)
test "client_build cases: [9 svg] a handler inside <svg><style>" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return `<p><svg><style><b id=\"sb\" onclick=\"window.__svgstyle = " ++
        "1\">x</b></style></svg></p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_raw_text_read_two_ways);
}

test "client_build cases: [9 svg] a marker comment inside <svg><iframe>" {
    const source = head_rewrite ++
        "export function render() {\n" ++
        "  return `<p><svg><iframe><!k:0>x</iframe></svg></p>`;\n" ++
        "}";
    try refused("handlers/x.ts", source, .client_markup_declaration);
    const comment = head_rewrite ++
        "export function render() {\n" ++
        "  return `<p><iframe><!--k:0-->x</iframe></p>`;\n" ++
        "}";
    try refused("handlers/x.ts", comment, .client_raw_text_read_two_ways);
}
// =====================================================================
// build.test.js: the refusals (each by its kind and its place)
// =====================================================================

test "client_build cases: a signals script not closed in its literal" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div>\n" ++
        "  <script type=\"kissly\">\n" ++
        "    sig open = false;\n" ++
        "` + more() + `</script>\n" ++
        "</div>`;\n" ++
        "}\n" ++
        "function more() { return \"function f() {}\"; }";
    try refused_at("h/a.ts", source, .client_script_not_closed, "<script type=\"kissly\">", 1);
}

test "client_build cases: a handler split across two literals by +" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return '<button onclick=\"quantity = ' + ctx.n + '\">Set</button>';\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_handler_not_closed, "onclick", 1);
}

test "client_build cases: a hole inside a handler" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<ul><script type=\"kissly\">sig open = \"\";</script>\n" ++
        "  ${ctx.rows.map((r) => `<li><button onclick=\"open = " ++
        "'${r.id}'\">Details</button></li>`).join(\"\")}</ul>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_hole_in_handler, "${r.id}", 1);
}

test "client_build cases: a hole inside a {{ }}" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<section><script type=\"kissly\">sig showAll = false;</script>` " ++
        "+\n" ++
        "    ctx.products.map((p) => `<div hidden=\"{{${p.active ? \"false\" : " ++
        "\"!showAll\"}}}\">${esc(p.name)}</div>`).join(\"\") + `</section>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_hole_in_binding, "${p.active", 1);
}

test "client_build cases: a hole inside a script's code" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">\n" ++
        "    sig n = 0;\n" ++
        "    function limit() { return ${ctx.limit}; }\n" ++
        "  </script></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_hole_in_script, "${ctx.limit}", 1);
}

test "client_build cases: encoder required (a raw hole)" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">\n" ++
        "    sig body = ${ctx.note.body};\n" ++
        "  </script></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_sig_encoder_required, "${ctx.note.body}", 1);
}

test "client_build cases: encoder required (esc is not the encoder)" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig body = " ++
        "\"${esc(ctx.note.body)}\";</script></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_sig_not_a_value, "\"${esc", 1);
}

test "client_build cases: encoder required (esc as the whole value)" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig body = " ++
        "${esc(ctx.note.body)};</script></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_sig_encoder_required, "${esc", 1);
}

test "client_build cases: a sig whose first value reads a signal" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">\n" ++
        "    sig quantity = 1;\n" ++
        "    sig price = 250;\n" ++
        "    sig total = quantity * price;\n" ++
        "  </script></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_sig_reads_signal, "quantity * price", 1);
}

test "client_build cases: a sig neither literal nor the server's" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig t = " ++
        "Date.now();</script></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_sig_not_a_value, "Date.now()", 1);
}

test "client_build cases: a sig literal that is not JSON (the engine has no parser)" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig s = 'single';</script></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_sig_not_json, "'single'", 1);
}

test "client_build cases: a sig after code" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">\n" ++
        "    function f() { return 1; }\n" ++
        "    sig late = 1;\n" ++
        "  </script></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_sig_not_first, "sig late", 1);
}

test "client_build cases: a signal declared again in client code" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<ul><script type=\"kissly\">\n" ++
        "    sig open = \"\";\n" ++
        "    function pick(open) { return open; }\n" ++
        "  </script></ul>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_signal_redeclared, "open)", 1);
}

test "client_build cases: a signal declared again in a handler" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<ul><script type=\"kissly\">sig open = \"\";</script><button " ++
        "onclick=\"const open = 1; console.log(open)\">x</button></ul>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_signal_redeclared, "open = 1", 1);
}

test "client_build cases: the mirrored-input rule" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<form><script type=\"kissly\">sig name = \"\";</script>\n" ++
        "  <input oninput=\"name = this.value\" value=\"${esc(ctx.name)}\">\n" ++
        "</form>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_mirror_not_bound, "oninput", 1);
}

test "client_build cases: the mirrored-input rule: the tag goes on in another literal" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<form><script type=\"kissly\">sig name = \"\";</script>\n" ++
        "  <input oninput=\"name = this.value\"` + (ctx.required ? \" required\" : " ++
        "\"\") + ` value=\"{{name}}\"></form>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_mirror_unchecked, "<input", 1);
}

test "client_build cases: action: an unknown name" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">\n" ++
        "    sig s = \"\";\n" ++
        "    async function go() { s = await action.save_nots(\"1\", {}); }\n" ++
        "  </script></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_action_unknown, "save_nots", 1);
}

test "client_build cases: action[name]" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig s = \"\";</script><button " ++
        "onclick=\"action[this.dataset.op]('1', {})\">x</button></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_action_computed, "action[", 1);
}

test "client_build cases: action called inside {{ }}" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig s = " ++
        "\"\";</script><p>{{action.save_note(\"1\", {})}}</p></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_action_in_binding, "action.save_note", 1);
}

test "client_build cases: operation, the global's old name, is refused with the new one" {
    const script = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">\n" ++
        "    sig s = \"\";\n" ++
        "    async function go() { s = await operation.save_note(\"1\", {}); }\n" ++
        "  </script></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", script, .client_operation_renamed, "operation", 1);
    const handler = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig s = \"\";</script><button " ++
        "onclick=\"await operation.cancel_order('1', {})\">x</button></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", handler, .client_operation_renamed, "operation", 1);

    // A page's own `operation` that calls no action of the project is
    // the page's: the old name is refused only where it called one.
    const own = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">\n" ++
        "    sig s = \"\";\n" ++
        "    const operation = { kind: \"x\" };\n" ++
        "    function go() { s = operation.kind; }\n" ++
        "  </script></div>`;\n" ++
        "}";
    const result = try built(&.{.{ .path = "h/a.ts", .content = own }}, &operations_build);
    build_done(result);
}

test "client_build cases: positions: inside a multi-line template literal, holes before the piece" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  const rows = ctx.rows;\n" ++
        "  return `<section id=\"s\">\n" ++
        "  <h1>${esc(ctx.title)} — ${esc(String(rows.length))} rows</h1>\n" ++
        "  <script type=\"kissly\">\n" ++
        "    sig n = ${value(rows.length)};\n" ++
        "  </script>\n" ++
        "  <p class=\"${ctx.cls}\">${esc(ctx.lead)} and {{n + 1}} " ++
        "${esc(ctx.tail)}</p>\n" ++
        "  <p>${esc(ctx.a)}<button onclick=\"n = n + " ++
        "${ctx.step}\">more</button></p>\n" ++
        "</section>`;\n" ++
        "}";
    try refused_at("h/m.ts", source, .client_hole_in_handler, "${ctx.step}", 1);
}

test "client_build cases: a ${ of the client code's own inside a signals script" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">\n" ++
        "    sig name = \"Ada\";\n" ++
        "    function greet() { return \"hi ${name}\"; }\n" ++
        "  </script></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_hole_in_script, "${name}", 1);
}

test "client_build cases: a `<` inside {{ }} in text" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig a = 1;</script><p>{{a<b ? " ++
        "\"x\" : \"y\"}}</p></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_binding_breaks_markup, "<b", 1);
}

test "client_build cases: the attribute's quote inside {{ }}" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig a = \"\";</script><p " ++
        "title=\"{{a === \"\" ? \"none\" : a}}\">x</p></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_binding_quote_ends, "\"\" ?", 1);
}

test "client_build cases: a character reference the build does not decode" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig a = \"\";</script><button " ++
        "onclick=\"a = '&copy;'\">x</button></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_character_reference, "&copy;", 1);
}

test "client_build cases: boolean attribute with text around {{ }}" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig a = true;</script><p " ++
        "hidden=\"x {{a}}\">x</p></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_binding_not_whole, "x {{a}}", 1);
}

test "client_build cases: an unquoted handler" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig a = 1;</script><button " ++
        "onclick=a++>x</button></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_handler_unquoted, "onclick", 1);
}

test "client_build cases: a sig in a plain <script>" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script>sig a = 1;</script></div>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_sig_in_plain_script, "<script>", 1);
}

test "client_build cases: an inline <script> (as in get_order.ts today)" {
    const source = head_build ++
        "export function render(ctx) {\n" ++
        "  return `<head><script>let reconnecting = null;</script></head>`;\n" ++
        "}";
    try refused_at("h/a.ts", source, .client_inline_script, "<script>", 1);
}
// =====================================================================
// build.test.js: rule 5, positions, rule 9, the markup around the
// pieces, and what scanning every string does: the cases that build
// =====================================================================

const note_message =
    head_build ++
    "export function render(ctx) {\n" ++
    "  return `<div><script type=\"kissly\">sig message = \"\"; sig shown = 1;" ++
    "</script><p>{{shown && message}}</p></div>`;\n" ++
    "}";

// `message` is no signal of this file: a name of the page's own
// (`window.message`), read beside one that is.
const flash_message =
    head_build ++
    "export function render(ctx) {\n" ++
    "  return `<script type=\"kissly\">sig shown = 1;</script>" ++
    "<p>{{shown && message}}</p>`;\n" ++
    "}";

test "client_build cases: the same text two ways" {
    try refused_check(
        &.{
            .{ .path = "handlers/note.ts", .content = note_message },
            .{ .path = "handlers/flash.ts", .content = flash_message },
        },
        &operations_build,
        .client_same_text_two_ways,
        .{ .file = 1, .offset = offset_of(flash_message, "{{shown && message}}", 1) },
    );
}

test "client_build cases: identical text in two files compiling the same" {
    const note =
        head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig message = " ++
        "\"\";</script><p>{{message}}</p><button onclick=\"message = " ++
        "''\">x</button></div>`;\n" ++
        "}";
    const dash =
        head_build ++
        "export function render(ctx) {\n" ++
        "  return '<div><script type=\"kissly\">sig message = " ++
        "\"\";</script><p>{{message}}</p>' + \"<button onclick=\\\"message = " ++
        "''\\\">x</button></div>\";\n" ++
        "}";
    const result = try built(&.{
        .{ .path = "handlers/note.ts", .content = note },
        .{ .path = "handlers/dash.ts", .content = dash },
    }, &operations_build);
    defer build_done(result);

    // identical text in two files: one function each.
    const table = result.output.table;
    try testing.expectEqual(@as(usize, 1), entries_count(table, "texts"));
    try testing.expectEqual(@as(usize, 1), entries_count(table, "handlers"));
    try testing.expectEqual(@as(usize, 1), entries_count(table, "scripts"));
}

/// build.test.js's `multi` without its hole (`fixed`), with the encoder
/// named `value`.
const multi_fixed =
    head_build ++
    "export function render(ctx) {\n" ++
    "  const rows = ctx.rows;\n" ++
    "  return `<section id=\"s\">\n" ++
    "  <h1>${esc(ctx.title)} — ${esc(String(rows.length))} rows</h1>\n" ++
    "  <script type=\"kissly\">\n" ++
    "    sig n = ${value(rows.length)};\n" ++
    "  </script>\n" ++
    "  <p class=\"${ctx.cls}\">${esc(ctx.lead)} and {{n + 1}} " ++
    "${esc(ctx.tail)}</p>\n" ++
    "  <p>${esc(ctx.a)}<button onclick=\"n = n + 1\">more</button></p>\n" ++
    "</section>`;\n" ++
    "}";

test "client_build cases: positions: the same file without the hole" {
    const result = try built(&.{.{ .path = "h/m.ts", .content = multi_fixed }}, &operations_build);
    defer build_done(result);

    const arena = result.arena.allocator();
    const table = result.output.table;
    // positions: the {{ }} after four holes is placed at its text.
    const text = try std.mem.concat(arena, u8, &.{
        try place_line(result, "h/m.ts", multi_fixed, "{{n + 1}}"),
        "  #: { w: \"h/m.ts:#:#\", k: \"t\", f: function ($ks, $kf) { return ($ks.n + 1) } },",
    });
    try expect_pattern(table_section(table, "texts"), text);
    // positions: a handler key is the text, the position the attribute
    // value.
    const handler = try std.mem.concat(arena, u8, &.{
        try place_line(result, "h/m.ts", multi_fixed, "n = n + 1\""),
        "  #: { w: \"h/m.ts:#:#\", e: \"click\", t: \"button\", " ++
            "f: function ($ks, $kf, action, event) {\n$ks.n = $ks.n + 1\n} },",
    });
    try expect_pattern(table_section(table, "handlers"), handler);
}

test "client_build cases: the client code's own backtick and ${ written as \\` and \\${" {
    const source =
        head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">\n" ++
        "    sig name = \"Ada\";\n" ++
        "    function greet() { return \\`hi \\${name}\\`; }\n" ++
        "  </script><p>{{greet()}}</p></div>`;\n" ++
        "}";
    const result = try built(&.{.{ .path = "h/a.ts", .content = source }}, &operations_build);
    defer build_done(result);

    const scripts = table_section(result.output.table, "scripts");
    try testing.expectEqual(@as(usize, 1), entries_count(result.output.table, "scripts"));
    // ... compiled with the signal inside the client's template literal.
    try testing.expect(std.mem.indexOf(u8, scripts, "return `hi ${$ks.name}`;") != null);
}

// The experiment's name: in a single-quoted TypeScript string the client
//  code may hold backticks
test "client_build cases: in a single-quoted string the client code may hold backticks" {
    const source =
        head_build ++
        "export function render(ctx) {\n" ++
        "  return '<div><script type=\"kissly\">sig name = \"Ada\"; function " ++
        "greet() { return `hi ${name}`; }</script><p>{{greet()}}</p></div>';\n" ++
        "}";
    const result = try built(&.{.{ .path = "h/a.ts", .content = source }}, &operations_build);
    defer build_done(result);
}

test "client_build cases: single quotes inside a double-quoted attribute in a backtick string" {
    const source =
        head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig a = \"\";</script><p " ++
        "title=\"{{a === '' ? 'none' : a}}\" onclick=\"a = 'none'\">x</p></div>`;\n" ++
        "}";
    const result = try built(&.{.{ .path = "h/a.ts", .content = source }}, &operations_build);
    defer build_done(result);
}

test "client_build cases: &amp;&amp; and && in a handler are one key" {
    const source =
        head_build ++
        "export function render(ctx) {\n" ++
        "  return `<div><script type=\"kissly\">sig a = 1;</script><button " ++
        "onclick=\"a > 0 &amp;&amp; (a = 0)\">x</button><button onclick=\"a > 0 && " ++
        "(a = 0)\">y</button></div>`;\n" ++
        "}";
    const result = try built(&.{.{ .path = "h/a.ts", .content = source }}, &operations_build);
    defer build_done(result);

    // ... one handler, keyed a > 0 && (a = 0): both buttons name it.
    const table = result.output.table;
    try testing.expectEqual(@as(usize, 1), entries_count(table, "handlers"));
    const handlers = table_section(table, "handlers");
    try testing.expect(std.mem.indexOf(u8, handlers, "\n$ks.a > 0 && ($ks.a = 0)\n") != null);
    try testing.expectEqual(@as(usize, 2), pattern_count(
        result.output.copies[0],
        "data-k-h-click=\"#\"",
    ));
}

// What scanning every string of the project does. Experiment 6 lists
// three checks of experiment 5 as no longer applying (a {{ in a string
// that is not a page refused as binding-not-closed, and compiled into
// the table); in their place it runs what the rewrite does with the same
// two strings, ported here.

const mail_subject =
    head_build ++
    "export const subject = \"Your order {{\";";

const mail_body =
    head_build ++
    "export const body = \"Dear {{customer.name}}, thanks\";";

// The experiment's name: experiment 6: "Your order {{" (no tag) is not
//  markup: built, nothing refused
test "client_build cases: experiment 6: \"Your order {{\" (no tag) is not markup" {
    const files = [_]File{.{ .path = "h/mail.ts", .content = mail_subject }};
    const result = try built(&files, &operations_build);
    defer build_done(result);

    try testing.expectEqual(@as(u32, 0), result.list.errors_total);
}

// The experiment's name: experiment 6: a mustache template string that
//  is not a page is not markup
test "client_build cases: experiment 6: a mustache string that is not a page is not markup" {
    const files = [_]File{.{ .path = "h/mail.ts", .content = mail_body }};
    const result = try built(&files, &operations_build);
    defer build_done(result);

    try testing.expectEqual(@as(u32, 0), result.list.errors_total);
}

test "client_build cases: experiment 6: ... nothing compiled, nothing rewritten" {
    // Alone, as the experiment builds them: the project writes no client.
    for ([_][]const u8{ mail_subject, mail_body }) |source| {
        const files = [_]File{.{ .path = "h/mail.ts", .content = source }};
        const result = try built(&files, &operations_build);
        defer build_done(result);

        try testing.expectEqual(@as(usize, 0), entries_count(result.output.table, "texts"));
        try testing.expectEqualStrings(source, result.output.copies[0]);
    }
    // Beside a page that writes the client: the page's one text is all
    // the table holds, and the mail is not rewritten.
    for ([_][]const u8{ mail_subject, mail_body }) |source| {
        const result = try built(&.{
            .{ .path = "h/mail.ts", .content = source },
            examples_client.beside,
        }, &operations_build);
        defer build_done(result);

        try testing.expectEqual(@as(usize, 1), entries_count(result.output.table, "texts"));
        try testing.expectEqual(@as(usize, 0), entries_count(result.output.table, "handlers"));
        try testing.expectEqualStrings(source, result.output.copies[0]);
    }
}

// The experiment's name: a helper called with arguments: markup and
//  pieces around a ${content} hole
test "client_build cases: a helper called with arguments: pieces around a ${content} hole" {
    const source =
        head_build ++
        "export function layout(title, content) {\n" ++
        "  return `<html><body><nav id=\"m\"><script type=\"kissly\">sig menu = " ++
        "false;</script><button onclick=\"menu = " ++
        "!menu\">${esc(title)}</button></nav>${content}</body></html>`;\n" ++
        "}";
    const files = [_]File{.{ .path = "lib/layout.ts", .content = source }};
    const result = try built(&files, &operations_build);
    defer build_done(result);

    // ... compiles the menu's handler.
    const table = result.output.table;
    try testing.expectEqual(@as(usize, 1), entries_count(table, "handlers"));
    const handlers = table_section(table, "handlers");
    try testing.expect(std.mem.indexOf(u8, handlers, "\n$ks.menu = !$ks.menu\n") != null);
}

test "client_build cases: a signals script inside a .map callback is NOT refused by the build" {
    const source =
        head_build ++
        "export function render(ctx) {\n" ++
        "  return ctx.items.map((i) => `<li><script type=\"kissly\">sig picked = " ++
        "false;</script><button onclick=\"picked = " ++
        "!picked\">x</button></li>`).join(\"\");\n" ++
        "}";
    const result = try built(&.{.{ .path = "h/a.ts", .content = source }}, &operations_build);
    defer build_done(result);

    // ... one script in the table (refused only at load, in the browser).
    try testing.expectEqual(@as(usize, 1), entries_count(result.output.table, "scripts"));
}

// =====================================================================
// The context at a literal's edge (a review's inputs, not the
// experiment's): a literal begins where the build says it does only if
// every literal ends where its reader can go on
// =====================================================================

test "client_build cases: [edge] a literal in a hole after `<` (a tag's name chosen)" {
    const source = "export const p = `<div><${big ? \"h1\" : \"h2\"}>Title</div>`;\n";
    try refused("handlers/x.ts", source, .client_hole_in_tag);
}

test "client_build cases: [edge] a literal in a hole in an attribute's name" {
    const source = "export const p = `<div data-${k ? \"a\" : \"b\"}=\"1\">x</div>`;\n";
    try refused("handlers/x.ts", source, .client_hole_in_tag);
}

test "client_build cases: [edge] literals in a comment, an unquoted value, after `</`" {
    // Each is refused in every project, one that writes none of the
    // client's syntax too: the build does not judge that.
    const sources = [_][]const u8{
        "export const p = `<!-- ${c ? `<b>` : `</i>`} -->`;\n",
        "export const p = `<p title=${c ? `a` : `b`}>x</p>`;\n",
        "export const p = `<b>x</${c ? `b` : `i`}>`;\n",
        "export const p = `<p ${c ? `title` : `id`}=\"x\">x</p>`;\n",
    };
    for (sources) |source| {
        const files = [_]File{.{ .path = "handlers/x.ts", .content = source }};
        const result = try client_build.test_build(&files, &.{});
        defer build_done(result);

        try testing.expect(result.list.errors_total > 0);
        try testing.expectEqual(@as(usize, 0), result.output.pieces.len);
    }
}

test "client_build cases: [edge] literals glued with + across a quoted value" {
    const source = "export function render(ctx) {\n" ++
        "  return `<p title=\"${esc(ctx.t)}` + `\" class=${esc(ctx.c)}` + " ++
        "`>x {{n}}</p>`;\n" ++
        "}";
    // The literal's last byte is its hole's, which stands at its `${`.
    try refused_at("handlers/x.ts", source, .client_literal_ends_open, "${esc(ctx.t)}", 1);
}

test "client_build cases: [edge] a hole before a literal's first `>`" {
    const source = "export function render(ctx) {\n" ++
        "  return `<p>{{n}}</p>` + `\" ${esc(ctx.c)}>y</p>`;\n" ++
        "}";
    try refused_at("handlers/x.ts", source, .client_literal_starts_in_tag, "${esc", 1);
}

test "client_build cases: [edge] a literal ends inside <style>, <textarea>; an svg spans literals" {
    const style = "export const p = `<p>{{n}}</p><style>p { color: red }` + `</style>`;\n";
    try refused_at("handlers/x.ts", style, .client_literal_ends_open, "}` +", 1);
    const textarea = "export const p = `<p>{{n}}</p><textarea>` + v + `</textarea>`;\n";
    try refused_at("handlers/x.ts", textarea, .client_literal_ends_open, ">` +", 1);
    // An svg is markup like any other: it may be glued from pieces.
    const svg = signals_n ++ "export const p = `<p>{{n}}</p><svg><g>` + v + `</g></svg>`;\n";
    const spans = try built(&.{.{ .path = "handlers/x.ts", .content = svg }}, &.{});
    build_done(spans);
    // Text that ends right after `<`: what follows is read as a tag.
    const lt = "export const p = `<p>{{n}}</p>`;\nconst q = 'a <' + v;\n";
    try refused_at("handlers/x.ts", lt, .client_text_lt_starts_tag, "<' +", 1);
}

test "client_build cases: [edge] a literal in a hole closes the raw text element it is in" {
    const style = "export function render(ctx) {\n" ++
        "  return `<p>{{n}}</p><style>${ctx.c ? `</style><p class=\"x\" ${esc(ctx.v)}>` " ++
        ": ``}</style>`;\n" ++
        "}";
    try refused("handlers/x.ts", style, .client_nested_literal_changes_context);
    const textarea = "export function render(ctx) {\n" ++
        "  return `<textarea>${ctx.d ? `</textarea><p class=\"x\" ${esc(ctx.v)}><b " ++
        "onclick=\"go()\">{{n}}</b>` : ``}</textarea>`;\n" ++
        "}";
    try refused("handlers/x.ts", textarea, .client_nested_literal_changes_context);
    // The closing tag cut by a value: with the value empty, `</style>`
    // ends the raw text and the rest is markup.
    const cut = "export function render(ctx) {\n" ++
        "  return `<p>{{n}}</p><style>p {}</sty${esc(ctx.v)}le><b title=\"x\">b</b>`;\n" ++
        "}";
    try refused_at("handlers/x.ts", cut, .client_hole_in_tag, "${esc(ctx.v)}", 1);
}

test "client_build cases: [edge] a literal in a hole inside <svg>" {
    // In svg, <style> is markup: the same as in one literal.
    const nested = "export function render(ctx) {\n" ++
        "  return `<i>{{n}}</i><svg>${ctx.c ? `<style><p title=\"a\" ${esc(ctx.v)}></style>` " ++
        ": ``}</svg>`;\n" ++
        "}";
    try refused("handlers/x.ts", nested, .client_raw_text_read_two_ways);
    // A literal in a hole of svg's <style>: read as raw text, markup to
    // the browser.
    const in_style = "export function render(ctx) {\n" ++
        "  return `<i>{{n}}</i><svg><style>${ctx.c ? `<p title=\"a\" ${esc(ctx.v)}>` " ++
        ": ``}</style></svg>`;\n" ++
        "}";
    try refused("handlers/x.ts", in_style, .client_raw_text_read_two_ways);
    // One with no tag but a quote: the browser reads the value it is in
    // end there.
    const quote = "export function render(ctx) {\n" ++
        "  return `<i>{{n}}</i><svg><style><g title=\"${ctx.c ? `\" x=${esc(ctx.v)}` " ++
        ": ``}\"></g></style></svg>`;\n" ++
        "}";
    try refused("handlers/x.ts", quote, .client_raw_text_read_two_ways);
    // A literal that closes the element of svg it is in and opens it
    // again: its `<style>` is refused where it stands.
    const escaped = "export function render(ctx) {\n" ++
        "  return `<i>{{n}}</i><svg><foreignObject>${ctx.c ? `</foreignObject><style>" ++
        "<p title=\"a\" ${esc(ctx.v)}></style><foreignObject>` : ``}</foreignObject>" ++
        "</svg>`;\n" ++
        "}";
    try refused("handlers/x.ts", escaped, .client_raw_text_read_two_ways);
    // A literal in a hole of raw text with a `<` in it is a tag to the
    // markup reading; with a quote where that reading has a value open,
    // the value's end. Without either it is text both ways.
    const lt = "export function render(ctx) {\n" ++
        "  return `<i>{{n}}</i><style>${ctx.c ? `a <b` : ``}</style>`;\n" ++
        "}";
    try refused("handlers/x.ts", lt, .client_raw_text_read_two_ways);
    const fine = signals_n ++ "export function render(ctx) {\n" ++
        "  return `<i>{{n}}</i><title>${ctx.c ? `${esc(ctx.v)}'s \"notes\" > all` : `Notes`}" ++
        "</title><svg>${ctx.c ? `<p>x` : ``}<style>a</style></svg>`;\n" ++
        "}";
    const result = try built(&.{.{ .path = "handlers/x.ts", .content = fine }}, &.{});
    build_done(result);
}

test "client_build cases: [edge] SQL with `<` in a project that writes the client: built" {
    const source = signals_n ++ "export function render(ctx, db) {\n" ++
        "  const a = db.query(\"SELECT * FROM t WHERE a <\" + \" ?1\", ctx.n);\n" ++
        "  const b = db.queryAll(`SELECT * FROM t WHERE a <${ctx.limit} AND b<c`);\n" ++
        "  db.execute(\"DELETE FROM t WHERE price<max\", \"<\");\n" ++
        "  ctx.write([`UPDATE t SET a = 1 WHERE b <${ctx.n ? \"1\" : \"<\"}`, 1]);\n" ++
        "  return `<p>{{n}}</p>`;\n" ++
        "}";
    const result = try built(&.{.{ .path = "handlers/x.ts", .content = source }}, &.{});
    defer build_done(result);
}

test "client_build cases: [edge] a `<` compared or searched: built" {
    const source = signals_n ++ "export function render(ctx) {\n" ++
        "  if (ctx.c === \"<\" || \"</\" !== ctx.d) return `<p>{{n}}</p>`;\n" ++
        "  const parts = ctx.s.split(\"<\");\n" ++
        "  if (ctx.s.startsWith(`</`, 1)) return `<p>{{n}}</p>`;\n" ++
        "  switch (ctx.e) { case \"<\": break; }\n" ++
        "  return `<p>{{n}}</p>`;\n" ++
        "}";
    const result = try built(&.{.{ .path = "handlers/x.ts", .content = source }}, &.{});
    defer build_done(result);
}

test "client_build cases: [edge] a `<` the build cannot tell is not part of a page" {
    const cases = [_]struct { code: []const u8, at: []const u8 }{
        // Kept in a name: where it goes is not in sight.
        .{ .code = "const lt = \"<\";\n", .at = "<\";" },
        // Written as an escape: the same character to the browser.
        .{ .code = "const lt = \"\\x3c\";\n", .at = "\\x3c\";" },
        .{ .code = "const lt = `a \\u{3c}/`;\n", .at = "/`;" },
        // Glued.
        .{ .code = "const t = \"a <\" + ctx.v;\n", .at = "<\" +" },
        .{ .code = "const t = [\"</\", ctx.v].join(\"\");\n", .at = "/\"," },
        // Given to a function, which may glue it.
        .{ .code = "parts.push(\"<!\");\n", .at = "!\")" },
        // A server value right after it.
        .{ .code = "const t = `a <${ctx.v}`;\n", .at = "${ctx.v}" },
        // The same where the string ends in text: only the value is
        // in a tag.
        .{ .code = "const t = `a <${ctx.v}> b`;\n", .at = "${ctx.v}" },
    };
    for (cases) |case| {
        const source = try std.mem.concat(testing.allocator, u8, &.{
            "export function render(ctx, parts) {\n  ",
            case.code,
            "  return `<p>{{n}}</p>`;\n}",
        });
        defer testing.allocator.free(source);

        try refused_at("handlers/x.ts", source, .client_text_lt_starts_tag, case.at, 1);
    }
}

test "client_build cases: [edge] literals in holes that end where they began: built" {
    const source = signals_n ++ "export function render(ctx) {\n" ++
        "  return `<p>{{n}}</p><svg>${ctx.c ? `<circle r=\"1\"/>` : ``}</svg>" ++
        "<style>${ctx.d ? `p { color: red }` : ``}</style>" ++
        "<p title=\"${ctx.e ? `a ${esc(ctx.v)}` : ``}\">x</p>`;\n" ++
        "}";
    const result = try built(&.{.{ .path = "handlers/x.ts", .content = source }}, &.{});
    defer build_done(result);
}

// =====================================================================
// rewrite.test.js: the built cases, one project (as the experiment
// builds them), without c_js and c_lines (refused here; see the top)
// =====================================================================

const c_choice =
    head_rewrite ++
    "export function render(ctx) {\n" ++
    "  return `<!DOCTYPE html><html><head></head><body><button " ++
    "id=\"b1\"${ctx.on ? ` onclick=\"window.__hit = (window.__hit || 0) + 1\"` " ++
    ": \"\"}>x</button><button id=\"b2\"${ctx.off ? ` onclick=\"window.__hit2 " ++
    "= 1\"` : \"\"}>y</button></body></html>`;\n" ++
    "}";
const c_quoted =
    head_rewrite ++
    "export function render(ctx) {\n" ++
    "  return '<!DOCTYPE html><html><head></head><body><p id=\"p\" title=\"' + " ++
    "esc(ctx.t) + '\">x</p></body></html>';\n" ++
    "}";
const c_split =
    head_rewrite ++
    "export function render(ctx) {\n" ++
    "  return `<!DOCTYPE html><html><head></head><body><p id=\"p\" title=\"Hi " ++
    "${esc(ctx.n)}!\">x</p></body></html>`;\n" ++
    "}";
const c_helper_a =
    head_rewrite ++
    "import { row } from \"./c_helper_lib.ts\";\n" ++
    "export function render() {\n" ++
    "  return `<!DOCTYPE html><html><head></head><body><ul>${row(\"one\")}${row" ++
    "(\"two\")}</ul></body></html>`;\n" ++
    "}";
const c_helper_b =
    head_rewrite ++
    "import { row } from \"./c_helper_lib.ts\";\n" ++
    "export function render() {\n" ++
    "  return [html(`<!DOCTYPE html><html><head></head><body><ol>${row(\"three" ++
    "\")}</ol></body></html>`)];\n" ++
    "}";
const c_helper_lib =
    head_rewrite ++
    "export function row(label: string): string {\n" ++
    "  return `<li class=\"r\"><button onclick=\"window.__rows = " ++
    "(window.__rows || 0) + 1\">${esc(label)}</button></li>`;\n" ++
    "}\n";
const c_map =
    head_rewrite ++
    "export function render(ctx) {\n" ++
    "  return `<!DOCTYPE html><html><head></head><body><script " ++
    "type=\"kissly\">sig picked = \"\";</script><ul " ++
    "id=\"l\">${ctx.items.map((i) => `<li data-id=\"${esc(i)}\" " ++
    "onclick=\"picked = this.dataset.id\">${esc(i)}</li>`).join(\"\")}</ul><p " ++
    "id=\"out\">{{picked}}</p></body></html>`;\n" ++
    "}";
const c_text =
    head_rewrite ++
    "export const mail = \"Dear {{name}}, your order is on its way\";\n" ++
    "export const sql = \"SELECT '{{x}}' FROM t WHERE a < b\";\n" ++
    "export const log = `user ${1} clicked {{button}} onclick`;\n" ++
    "export function render() {\n" ++
    "  return `<!DOCTYPE html><html><head></head><body><p " ++
    "id=\"m\">${esc(mail)}</p></body></html>`;\n" ++
    "}";
const c_ctx =
    head_rewrite ++
    "export function render() {\n" ++
    "  return `<!DOCTYPE html><html><head><style>/* onclick=\"window.__no = " ++
    "1\" */</style></head><body>\n" ++
    "<!-- <b onclick=\"window.__no = 2\">c</b> -->\n" ++
    "<script type=\"kissly\">sig k1 = \"onclick='x()'\";</script>\n" ++
    "<textarea id=\"ta\">&lt;b onclick=\"window.__no = 3\"&gt;t&lt;/b&gt;</textarea>\n" ++
    "<noscript><p id=\"ns\">Turn on JavaScript, ${esc(\"you\")}.</p></noscript>\n" ++
    "<p id=\"tt\" title=\"use onclick=&quot;x()&quot; here\">x</p><p id=\"t2\" " ++
    "title='onclick=\"x()\"'>y</p>\n" ++
    "</body></html>`;\n" ++
    "}";
const c_glued =
    head_rewrite ++
    "export function render() {\n" ++
    "  return `<!DOCTYPE html><html><head></head><body><script " ++
    "type=\"kissly\">sig gl = \"G\";</script><button id=\"g\" " ++
    "title=\"{{gl}}\"onclick=\"window.__gl = 1\">g</button><button id=\"g2\" " ++
    "hidden=\"{{!gl}}\"onclick=\"window.__gl2 = 1\">h</button></body></html>`;\n" ++
    "}";
const c_quotes =
    head_rewrite ++
    "export function render() {\n" ++
    "  return `<!DOCTYPE html><html><head></head><body><script " ++
    "type=\"kissly\">sig sqv = \"single\";</script><button id=\"sq\" " ++
    "onclick='window.__sq = 1'>s</button><button id=\"up\" " ++
    "ONCLICK=\"window.__up = 1\">u</button><p id=\"sqb\" " ++
    "title='{{sqv}}'>t</p></body></html>`;\n" ++
    "}";
const c_svg =
    head_rewrite ++
    "export function render() {\n" ++
    "  return `<!DOCTYPE html><html><head></head><body><script " ++
    "type=\"kissly\">sig vb = \"0 0 100 100\"; sig rr = 10; sig label = " ++
    "\"L\";</script><svg id=\"s\" viewBox=\"{{vb}}\" width=\"100\" " ++
    "height=\"100\"><circle id=\"c\" onclick=\"window.__svg = 1\" r=\"{{rr}}\" " ++
    "cx=\"50\" cy=\"50\"></circle><text id=\"t\" x=\"1\" " ++
    "y=\"20\">{{label}}</text></svg></body></html>`;\n" ++
    "}";
const c_controls =
    head_rewrite ++
    "export function render(ctx) {\n" ++
    "  return `<!DOCTYPE html><html><head></head><body><script " ++
    "type=\"kissly\">sig sv = \"server text\"; sig dis = true; sig body = " ++
    "\"B\"; sig on = false; sig hv = ${value(ctx.hv)};</script>\n" ++
    "<input id=\"v\" oninput=\"sv = this.value\" value=\"{{sv}}\">\n" ++
    "<button id=\"d\" disabled=\"{{dis}}\">d</button><button id=\"d2\" " ++
    "disabled=\"{{!dis}}\">d2</button>\n" ++
    "<textarea id=\"ta2\" oninput=\"body = this.value\">{{body}}</textarea>\n" ++
    "<p id=\"mix\" class=\"btn {{on ? 'on' : 'off'}} x\">m</p><p " ++
    "id=\"tx\">{{sv}}</p><p id=\"hv\">{{hv}}</p><p id=\"ex\">{{sv + \"!\"}}</p>\n" ++
    "<input id=\"hvi\" oninput=\"hv = this.value\" value=\"{{hv}}\"><input " ++
    "type=\"checkbox\" id=\"cb\" onchange=\"on = this.checked\" " ++
    "checked=\"{{on}}\">\n" ++
    "</body></html>`;\n" ++
    "}";
const c_nohead =
    head_rewrite ++
    "export function render() {\n" ++
    "  return `<html><body><script type=\"kissly\">sig nh = \"ok\";</script><p " ++
    "id=\"nh\">{{nh}}</p></body></html>`;\n" ++
    "}";
const c_nohtml =
    head_rewrite ++
    "export function render() {\n" ++
    "  return `<!DOCTYPE html><body><script type=\"kissly\">sig nb = " ++
    "\"ok\";</script><p id=\"nb\">{{nb}}</p></body>`;\n" ++
    "}";
const c_db =
    head_rewrite ++
    "export function render(ctx) {\n" ++
    "  return `<!DOCTYPE html><html><head></head><body><div " ++
    "id=\"dbx\">${ctx.fromDb}</div></body></html>`;\n" ++
    "}";

const built_files = [_]File{
    .{ .path = "handlers/c_choice.ts", .content = c_choice },
    .{ .path = "handlers/c_split.ts", .content = c_split },
    .{ .path = "handlers/c_helper_a.ts", .content = c_helper_a },
    .{ .path = "handlers/c_helper_b.ts", .content = c_helper_b },
    .{ .path = "handlers/c_map.ts", .content = c_map },
    .{ .path = "handlers/c_text.ts", .content = c_text },
    .{ .path = "handlers/c_ctx.ts", .content = c_ctx },
    .{ .path = "handlers/c_glued.ts", .content = c_glued },
    .{ .path = "handlers/c_quotes.ts", .content = c_quotes },
    .{ .path = "handlers/c_svg.ts", .content = c_svg },
    .{ .path = "handlers/c_controls.ts", .content = c_controls },
    .{ .path = "handlers/c_nohead.ts", .content = c_nohead },
    .{ .path = "handlers/c_nohtml.ts", .content = c_nohtml },
    .{ .path = "handlers/c_db.ts", .content = c_db },
    .{ .path = "handlers/c_helper_lib.ts", .content = c_helper_lib },
};

fn built_project() !*TestBuild {
    return built(&built_files, &.{});
}

/// The copy of `handlers/<name>.ts`.
fn copy_of(result: *const TestBuild, comptime name: []const u8) []const u8 {
    const path = "handlers/" ++ name ++ ".ts";
    for (result.files, result.output.copies) |file, copy| {
        if (std.mem.eql(u8, file.path, path)) return copy;
    }
    unreachable;
}

/// The engine's script element between `before` and `after` in `copy`.
fn expect_engine_at(
    result: *TestBuild,
    copy: []const u8,
    before: []const u8,
    after: []const u8,
) !void {
    const arena = result.arena.allocator();
    const tag = try client_build.engine_tag(arena, result.output.digest);
    const placed = try std.mem.concat(arena, u8, &.{ before, tag, after });
    try testing.expect(std.mem.indexOf(u8, copy, placed) != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, copy, "<script src=/kissly-"));
}

test "client_build cases: the built cases build" {
    const result = try built_project();
    defer build_done(result);

    try testing.expectEqual(built_files.len, result.output.copies.len);
}

test "client_build cases: 1 starts in a tag: a choice of literals in ${}" {
    const result = try built_project();
    defer build_done(result);

    const copy = copy_of(result, "c_choice");
    try expect_engine_at(result, copy, "<head>", "</head>");
    try expect_pattern(copy, "<button id=\"b1\"${ctx.on ? ` data-k-h-click=\"#\"` : \"\"}>x");
    try expect_pattern(copy, "<button id=\"b2\"${ctx.off ? ` data-k-h-click=\"#\"` : \"\"}>y");
    try testing.expect(std.mem.indexOf(u8, copy, "onclick") == null);
    const handlers = table_section(result.output.table, "handlers");
    const hit = "\nwindow.__hit = (window.__hit || 0) + 1\n";
    try testing.expect(std.mem.indexOf(u8, handlers, hit) != null);
    try testing.expect(std.mem.indexOf(u8, handlers, "\nwindow.__hit2 = 1\n") != null);
}

// The experiment allowed it, and so did this build at first: a literal
// that ends in a quoted value was taken for safe for encoded text. It is
// not: a literal glued on after it begins inside that value, where the
// build reads text, so a hole of it lands outside the value
// (`'<p title="${esc(t)}' + '" class=${esc(c)}' + '>x</p>'`). Every
// top-level literal is read from text because every one that ends
// anywhere else is refused (`client_markup.zig`'s invariant).
test "client_build cases: 1 ends in a quoted value (glued with +): refused" {
    try refused_at("handlers/c_quoted.ts", c_quoted, .client_literal_ends_open, "\"' +", 1);
}

test "client_build cases: 2 a value split by a hole, no {{ }}: left as written" {
    const result = try built_project();
    defer build_done(result);

    try expect_copy_tagged(result, c_split, copy_of(result, "c_split"), "<head>");
}

test "client_build cases: 3 a helper's fragment in two pages: page one" {
    const result = try built_project();
    defer build_done(result);

    try expect_copy_tagged(result, c_helper_a, copy_of(result, "c_helper_a"), "<head>");
}

test "client_build cases: 3 a helper's fragment in two pages: page two" {
    const result = try built_project();
    defer build_done(result);

    try expect_copy_tagged(result, c_helper_b, copy_of(result, "c_helper_b"), "<head>");
}

test "client_build cases: [3 helper] the helper's handler has one id in both pages" {
    const result = try built_project();
    defer build_done(result);

    // Both pages show the helper's markup, marked once in its copy.
    const copy = copy_of(result, "c_helper_lib");
    try testing.expectEqual(@as(usize, 1), pattern_count(copy, "data-k-h-click=\"#\""));
    try testing.expect(std.mem.indexOf(u8, copy, "onclick") == null);
    const attribute = "data-k-h-click=\"";
    const start = std.mem.indexOf(u8, copy, attribute).? + attribute.len;
    const end = std.mem.indexOfScalarPos(u8, copy, start, '"').?;
    const handlers = table_section(result.output.table, "handlers");
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, handlers, "\nwindow.__rows = "));
    const entry = try std.mem.concat(result.arena.allocator(), u8, &.{
        "\n  ",
        copy[start..end],
        ": { w: \"",
    });
    const at = std.mem.indexOf(u8, handlers, entry).?;
    const rest = handlers[at..][0..std.mem.indexOf(u8, handlers[at..], "window.").?];
    try testing.expect(std.mem.endsWith(u8, rest, "\", e: \"click\", t: \"button\", " ++
        "f: function ($ks, $kf, action, event) {\n"));
}

test "client_build cases: 4 markup built by .map(...).join(\"\")" {
    const result = try built_project();
    defer build_done(result);

    const copy = copy_of(result, "c_map");
    try expect_engine_at(result, copy, "<head>", "</head>");
    try expect_pattern(copy, "`<li data-id=\"${esc(i)}\" data-k-h-click=\"#\">${esc(i)}</li>`");
    try expect_pattern(copy, "<p id=\"out\"><!--k:#--><!--/k--></p>");
    try testing.expect(std.mem.indexOf(u8, copy, "onclick") == null);
    const table = result.output.table;
    const handlers = table_section(table, "handlers");
    try testing.expect(std.mem.indexOf(u8, handlers, "\n$ks.picked = this.dataset.id\n") != null);
    const texts = table_section(table, "texts");
    try testing.expect(std.mem.indexOf(u8, texts, "{ return ($ks.picked) }") != null);
}

test "client_build cases: 5 {{ }} and onclick text in strings that are not markup: untouched" {
    const result = try built_project();
    defer build_done(result);

    try expect_copy_tagged(result, c_text, copy_of(result, "c_text"), "<head>");
}

// The experiment's name: 6 onclick in a comment, a signals script, a
//  textarea, a style, an attribute value: untouched
test "client_build cases: 6 onclick in a comment, script, textarea, style, value: untouched" {
    const result = try built_project();
    defer build_done(result);

    // Its signals script alone is rewritten: out of the page.
    const copy = copy_of(result, "c_ctx");
    const script = "<script type=\"kissly\">sig k1 = \"onclick='x()'\";</script>";
    const arena = result.arena.allocator();
    const tag = try client_build.engine_tag(arena, result.output.digest);
    const at = std.mem.indexOf(u8, c_ctx, script).? + tag.len;
    const written_end = std.mem.indexOfPos(u8, copy, at, "</script>").? + "</script>".len;
    try expect_pattern(copy[at..], "<script type=application/json data-k-s=#>[]</script>");
    const as_written = try std.mem.concat(arena, u8, &.{
        copy[0..at], script, copy[written_end..],
    });
    try expect_copy_tagged(result, c_ctx, as_written, "<head>");
}

// The experiment built a tag with a handler written inside a style's
// comment, a `sig`'s string and a textarea, where HTML's tokenizer reads
// text. A browser reads each as markup where the element is not raw
// text to it (inside svg, in a select), and the build no longer guesses
// where an element stands: each is refused, and written as text.
test "client_build cases: 6 a tag with onclick in a style, a signals script, a textarea: refused" {
    const style = head_rewrite ++ "export const a = `<p>{{n}}</p>" ++
        "<style>/* <b onclick=\"window.__no = 1\"> */</style>`;\n";
    try refused("handlers/x.ts", style, .client_raw_text_read_two_ways);
    const textarea = head_rewrite ++ "export const a = `<p>{{n}}</p>" ++
        "<textarea><b onclick=\"window.__no = 3\">t</b></textarea>`;\n";
    try refused("handlers/x.ts", textarea, .client_raw_text_read_two_ways);
    // A signals script is not in the page: its `sig`'s string is a
    // value of the client file, and where the page shows it, text.
    const script = head_rewrite ++ "export const a = `<p>{{k1}}</p>" ++
        "<script type=\"kissly\">sig k1 = \"<b onclick='x()'>\";</script>`;\n";
    const result = try built(&.{.{ .path = "handlers/x.ts", .content = script }}, &.{});
    defer build_done(result);

    try testing.expect(std.mem.indexOf(u8, result.output.copies[0], "<b onclick") == null);
}

test "client_build cases: a bound value glued to the next attribute (title=\"{{x}}\"onclick=...)" {
    const result = try built_project();
    defer build_done(result);

    const copy = copy_of(result, "c_glued");
    try expect_engine_at(result, copy, "<head>", "</head>");
    try expect_pattern(copy, "<button id=\"g\" title=\"G\" data-k-a-#=1 data-k-h-click=\"#\">g");
    try expect_pattern(copy, "<button id=\"g2\" data-k-a-#=1 data-k-h-click=\"#\">h");
    try testing.expect(std.mem.indexOf(u8, copy, "onclick") == null);
    const attrs = table_section(result.output.table, "attrs");
    try expect_pattern(attrs, "n: \"title\", t: \"button\", b: false, p: [#] }");
    try expect_pattern(attrs, "n: \"hidden\", t: \"button\", b: true, p: [#] }");
}

test "client_build cases: 7 single-quoted handler and binding; uppercase ONCLICK" {
    const result = try built_project();
    defer build_done(result);

    const copy = copy_of(result, "c_quotes");
    try expect_engine_at(result, copy, "<head>", "</head>");
    try expect_pattern(copy, "<button id=\"sq\" data-k-h-click='#'>s</button>");
    try expect_pattern(copy, "<button id=\"up\" data-k-h-click=\"#\">u</button>");
    try expect_pattern(copy, "<p id=\"sqb\" title='single' data-k-a-#=1 >t</p>");
    try testing.expect(std.ascii.indexOfIgnoreCase(copy, "onclick") == null);
}

test "client_build cases: 9 SVG: a handler, bound attributes (viewBox keeps its case), text" {
    const result = try built_project();
    defer build_done(result);

    const copy = copy_of(result, "c_svg");
    try expect_engine_at(result, copy, "<head>", "</head>");
    try expect_pattern(copy, "<svg id=\"s\" viewBox=\"0 0 100 100\" data-k-a-#=1  width=\"100\"");
    try expect_pattern(copy, "<circle id=\"c\" data-k-h-click=\"#\" r=\"10\" data-k-a-#=1  cx=");
    try expect_pattern(copy, "<text id=\"t\" x=\"1\" y=\"20\"><!--k:#-->L<!--/k--></text>");
    const attrs = table_section(result.output.table, "attrs");
    try expect_pattern(attrs, "n: \"viewBox\", t: \"svg\", b: false, p: [#] }");
    try expect_pattern(attrs, "n: \"r\", t: \"circle\", b: false, p: [#] }");
}

// The experiment's name: 3/10 controls and attributes: value, disabled,
//  textarea, checked, mixed; literal and server first values
test "client_build cases: 3/10 controls and attributes: literal and server first values" {
    const result = try built_project();
    defer build_done(result);

    // The first values the copy holds: what the page shows without the
    // engine (the experiment's no-engine expectations).
    const copy = copy_of(result, "c_controls");
    try expect_engine_at(result, copy, "<head>", "</head>");
    // The signals script is out of the page: an element that names
    // its entry of the table and holds the one value the server sends.
    try expect_pattern(
        copy[std.mem.indexOf(u8, copy, "<body>").? + "<body>".len ..],
        "<script type=application/json data-k-s=#>[${value(ctx.hv)}]</script>",
    );
    try testing.expect(std.mem.indexOf(u8, copy, "sig ") == null);
    try expect_pattern(copy, "<input id=\"v\" data-k-h-input=\"#\" value=\"server text\" " ++
        "data-k-a-#=1 >");
    try expect_pattern(copy, "<button id=\"d\" disabled data-k-a-#=1 >d</button>");
    try expect_pattern(copy, "<button id=\"d2\" data-k-a-#=1 >d2</button>");
    try expect_pattern(copy, "<textarea id=\"ta2\" data-k-h-input=\"#\" data-k-a-#=1 >B" ++
        "</textarea>");
    try expect_pattern(copy, "<p id=\"mix\" class=\"btn  x\" data-k-a-#=1 >m</p>");
    try expect_pattern(copy, "<p id=\"tx\"><!--k:#-->server text<!--/k--></p>");
    try expect_pattern(copy, "<p id=\"hv\"><!--k:#--><!--/k--></p>");
    try expect_pattern(copy, "<p id=\"ex\"><!--k:#--><!--/k--></p>");
    try expect_pattern(copy, "<input id=\"hvi\" data-k-h-input=\"#\" value=\"\" data-k-a-#=1 >");
    try expect_pattern(copy, "<input type=\"checkbox\" id=\"cb\" data-k-h-change=\"#\" " ++
        "data-k-a-#=1 >");
    try testing.expect(std.mem.indexOf(u8, copy, "{{") == null);
    const attrs = table_section(result.output.table, "attrs");
    try expect_pattern(attrs, "n: \"class\", t: \"p\", b: false, p: [\"btn \",#,\" x\"] }");
}

test "client_build cases: a document with no <head>: the engine's script after <html>" {
    const result = try built_project();
    defer build_done(result);

    const copy = copy_of(result, "c_nohead");
    try expect_engine_at(result, copy, "<html>", "<body>");
    try expect_pattern(copy, "<p id=\"nh\"><!--k:#-->ok<!--/k--></p>");
}

test "client_build cases: a document with neither: before <body>" {
    const result = try built_project();
    defer build_done(result);

    const copy = copy_of(result, "c_nohtml");
    try expect_engine_at(result, copy, "<!DOCTYPE html>", "<body>");
    try expect_pattern(copy, "<p id=\"nb\"><!--k:#-->ok<!--/k--></p>");
}

// The experiment's name: 6 markup from the database through no encoder:
//  its handler is never marked
test "client_build cases: 6 markup from the database through no encoder" {
    const result = try built_project();
    defer build_done(result);

    try expect_copy_tagged(result, c_db, copy_of(result, "c_db"), "<head>");
}

// The experiment's line-number case (c_lines), without its last literal's
// `\'z\'`, which our build refuses (client_backslash, rule 5): a
// multi-line handler, `{{ }}`, textarea and bound attribute are rewritten
// and every line stays where it was.
test "client_build cases: the copy keeps every line, and only the pieces' lines change" {
    const source = head_rewrite ++
        \\export function render(ctx) {
        \\  const a = `<!DOCTYPE html><html><head></head><body><div>
        \\  <script type="kissly">sig ln = "";</script>
        \\  <button id="lb" onclick="
        \\    ln = 'x';
        \\    ln = ln + 'y'
        \\  ">b</button>
        \\  <p id="lp">{{
        \\    ln
        \\  }}</p>
        \\  <textarea oninput="ln = this.value">{{ln}}</textarea>
        \\  <p id="lt" title="{{
        \\    ln }}">t</p>
        \\</div></body></html>`;
        \\  const b = 'one' + '<i onclick="ln = 1">z</i>';
        \\  if (ctx.boom) throw new Error("boom on line 17");
        \\  return a + b;
        \\}
        \\
    ;
    const result = try built(&.{.{ .path = "handlers/c_lines.ts", .content = source }}, &.{});
    defer build_done(result);

    const copy = result.output.copies[0];
    try std.testing.expectEqual(
        std.mem.count(u8, source, "\n"),
        std.mem.count(u8, copy, "\n"),
    );
    var changed = std.ArrayList(u32).init(std.testing.allocator);
    defer changed.deinit();

    var source_lines = std.mem.splitScalar(u8, source, '\n');
    var copy_lines = std.mem.splitScalar(u8, copy, '\n');
    var line: u32 = 1;
    while (source_lines.next()) |source_line| : (line += 1) {
        const copy_line = copy_lines.next().?;
        if (!std.mem.eql(u8, source_line, copy_line)) try changed.append(line);
    }
    try std.testing.expect(copy_lines.next() == null);
    try std.testing.expectEqualSlices(
        u32,
        &.{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 16 },
        changed.items,
    );
}
