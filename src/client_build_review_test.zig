//! The second review's inputs (2026-12-23), each through the build:
//! what it found accepted and broken in a browser is refused here, by
//! its kind, and what it found refused that is no client syntax builds
//! unchanged. One test per finding, with the review's own text.

const std = @import("std");
const testing = std.testing;

const client_build = @import("client_build.zig");
const diagnostic = @import("build_diagnostic.zig");
const examples_client = @import("build_diagnostic_examples_client.zig");

const Kind = diagnostic.Kind;
const TestBuild = client_build.TestBuild;

const operations = [_]client_build.Operation{.{
    .name = "save_note",
    .method = "POST",
    .path = "/notes",
    .params = &.{},
    .live = false,
    .read = false,
}};

fn build_done(result: *TestBuild) void {
    result.deinit();
    testing.allocator.destroy(result);
}

fn errors_print(result: *const TestBuild) void {
    for (result.list.errors_slice()) |found| {
        std.debug.print("  {s} file {d} at {d} '{s}'\n", .{
            @tagName(found.kind), found.file, found.span.start, found.name.slice(),
        });
    }
}

/// `source` as the project's one file.
fn build_alone(source: []const u8) !*TestBuild {
    return client_build.test_build(&.{.{ .path = "src/page.ts", .content = source }}, &operations);
}

/// `source` beside a page that writes the client's syntax.
fn build_beside(source: []const u8) !*TestBuild {
    return client_build.test_build(&.{
        .{ .path = "src/page.ts", .content = source },
        examples_client.beside,
    }, &operations);
}

/// Refused with `kind` at the first `at` of `source`, in a project that
/// writes the client's syntax.
fn refused(source: []const u8, kind: Kind, at: []const u8) !void {
    const result = try build_beside(source);
    defer build_done(result);

    const offset: u32 = @intCast(std.mem.indexOf(u8, source, at).?);
    for (result.list.errors_slice()) |found| {
        if (found.kind == kind and found.file == 0 and found.span.start == offset) return;
    }
    std.debug.print("not refused as {s} at {d}:\n{s}\nthe build said:\n", .{
        @tagName(kind), offset, source,
    });
    errors_print(result);
    return error.TestNotRefused;
}

/// Built with no refusal, in a project that writes the client's syntax;
/// the caller frees the result.
fn built(source: []const u8) !*TestBuild {
    const result = try build_beside(source);
    if (result.list.errors_total == 0) return result;
    std.debug.print("refused:\n{s}\nthe build said:\n", .{source});
    errors_print(result);
    build_done(result);
    return error.TestRefused;
}

/// A project whose one file is `source`: nothing refused, nothing
/// compiled, nothing rewritten.
fn left_alone(source: []const u8) !void {
    const result = try build_alone(source);
    defer build_done(result);

    if (result.output.pieces.len > 0 or result.list.errors_total > 0) {
        std.debug.print("not left alone:\n{s}\nthe build said:\n", .{source});
        errors_print(result);
        return error.TestNotLeftAlone;
    }
    try testing.expectEqualStrings(source, result.output.copies[0]);
}

fn page(comptime markup: []const u8) []const u8 {
    return "export function render(ctx) {\n  return `" ++ markup ++ "`;\n}\n";
}

const signals = "<script type=\"kissly\">sig n = 0;</script>";

// ---------------------------------------------------------------------
// 1. JavaScript a browser refuses to load
// ---------------------------------------------------------------------

test "review 1: code tree-sitter reads and a browser refuses is refused at its piece" {
    const handlers = [_][]const u8{
        "x = a ?? b || c",
        "delete x",
        "let package = 1",
        "x = /a{2,1}/.test(s)",
        "x = -x ** 2",
        "1++",
        "a?.b = 1",
        "x = 010",
        "break",
        "import y from 'y'",
        "export const y = 1",
        "x <!-- y",
        "x = /a/gg",
        "x = async (a = await 1) => 1",
        "let { await } = o",
    };
    for (handlers) |code| {
        const source = try std.fmt.allocPrint(
            testing.allocator,
            "export const page = `<p></p>\n<button onclick=\"{s}\">x</button>`;\n",
            .{code},
        );
        defer testing.allocator.free(source);

        const result = try build_alone(source);
        defer build_done(result);

        const at: u32 = @intCast(std.mem.indexOf(u8, source, code).?);
        var found_at = false;
        for (result.list.errors_slice()) |found| {
            if (found.kind != .client_code_refused_by_browser) continue;
            // At the handler, in the parser's own words.
            try testing.expect(found.name.len > 0);
            if (found.file == 0 and found.span.start == at) found_at = true;
        }
        if (!found_at) {
            std.debug.print("built: {s}\n", .{code});
            errors_print(result);
            return error.TestNotRefused;
        }
    }
}

test "review 1: the parser's refusal names a `{{ }}`, a signals script and a `js` by its place" {
    const cases = [_]struct { source: []const u8, at: []const u8 }{
        .{
            .source = "export const page = `" ++ signals ++ "<p>{{ n + (x = 010) }}</p>`;\n",
            .at = "{{ n",
        },
        .{
            .source = "export const page = `<script type=\"kissly\">sig n = 0;\n" ++
                "function f() { return 010; }</script>`;\n",
            .at = "sig n",
        },
        // A reserved word as a key is a parameter of the code's function.
        .{
            .source = "export const go = js(\"go(d)\", { default: d });\n",
            .at = "go(d)",
        },
    };
    for (cases) |case| {
        try refused(case.source, .client_code_refused_by_browser, case.at);
    }
}

// ---------------------------------------------------------------------
// 2. A string that is not markup
// ---------------------------------------------------------------------

test "review 2: `on<letters>=` and a quote in a string with no tag is not the client's syntax" {
    const strings = [_][]const u8{
        "const q = \"UPDATE presence SET online='1' WHERE id = ?\";\n",
        "const c = \"npm test --only='unit'\";\n",
        "const s = \"once='daily'\";\n",
        "const a = ' onclick=\"go()\"';\n",
    };
    for (strings) |source| {
        try left_alone(source);
        // Nor is it refused in a project that is the client's.
        const result = try built(source);
        defer build_done(result);

        try testing.expectEqualStrings(source, result.output.copies[0]);
    }
}

test "review 2: a string of attributes glued into a tag is refused where it is glued" {
    try refused(
        "const extra = ' onclick=\"go()\"';\nexport const b = `<button ${extra}>x</button>`;\n",
        .client_hole_in_tag,
        "${extra}",
    );
    try refused(
        "const extra = ' onclick=\"go()\"';\nexport const b = '<button' + extra + '>x</button>';\n",
        .client_literal_ends_in_tag,
        "n' + extra",
    );
}

// ---------------------------------------------------------------------
// 3. Braces meant for the server
// ---------------------------------------------------------------------

const mail = "export function body(first_name) {\n" ++
    "  return \"<p>Hello {{first_name}}</p><a href=\\\"{{unsubscribe_url}}\\\">x</a>\";\n}\n";

test "review 3: braces in a file no render reaches are another program's, and left alone" {
    // A worker's file (it holds no render) and the template it imports:
    // read for their imports, never as pages. The same two files in a
    // project with a page that writes the client.
    const worker = "import { body } from \"./mail.ts\";\nexport function handle() {}\n";
    const files = [_]diagnostic.File{
        .{ .path = "src/send.ts", .content = worker },
        .{ .path = "src/mail.ts", .content = mail },
        examples_client.beside,
    };
    const result = try client_build.test_build_roots(&files, &.{
        .{ .file = 0, .page = false },
        .{ .file = 2, .page = true },
    }, &operations, &.{});
    defer build_done(result);

    try testing.expectEqual(@as(u32, 0), result.list.errors_total);
    // The page's script and its one text: the mail's braces are not
    // in the table.
    try testing.expectEqual(@as(usize, 2), result.output.pieces.len);
    try testing.expectEqual(@as(usize, 1), result.output.copies.len);

    // The moment a render's file imports the template it is a page's.
    const imported = try client_build.test_build_roots(&.{
        .{ .path = "src/page.ts", .content = "import { body } from \"./mail.ts\";\n" },
        .{ .path = "src/mail.ts", .content = mail },
    }, &.{.{ .file = 0, .page = true }}, &operations, &.{});
    defer build_done(imported);

    try testing.expectEqual(@as(u32, 2), imported.list.errors_total);
    for (imported.list.errors_slice()) |found| {
        try testing.expectEqual(Kind.client_binding_reads_no_signal, found.kind);
        try testing.expectEqual(@as(u16, 1), found.file);
    }
}

test "review 3: a `{{ }}` that reads no signal of the project is refused, not erased" {
    try refused(mail, .client_binding_reads_no_signal, "{{first_name}}");
    try refused(mail, .client_binding_reads_no_signal, "{{unsubscribe_url}}");
    try refused(page("<code>{{ value }}</code>"), .client_binding_reads_no_signal, "{{ value");
    try refused(page("<p>{{ 1 + 1 }}</p>"), .client_binding_reads_no_signal, "{{ 1");
    try refused(page("<p>{{ Date.now() }}</p>"), .client_binding_reads_no_signal, "{{ Date");
    // A signal, a script's function, and braces written as character references are not refused.
    const shown = try built(page(signals ++ "<p>{{n}}</p>"));
    build_done(shown);
    const function = try built(page("<script type=\"kissly\">sig n = 0;\n" ++
        "function left() { return 5 - n; }</script><p>{{left()}}</p>"));
    build_done(function);
    const text = try built(page("<p>Hello &#123;&#123;first_name&#125;&#125;</p>"));
    defer build_done(text);

    const copy = text.output.copies[0];
    try testing.expect(std.mem.indexOf(u8, copy, "&#123;&#123;first_name") != null);

    // Braces for another program, which a character reference would
    // break: in a string of their own with no tag, joined to the markup
    // through a hole or with `+`. The build leaves the string as it is.
    const merge = "export function render() {\n" ++
        "  const merge = \"{{first_name}}\";\n" ++
        "  return `" ++ signals ++ "<p>Hello ${merge}</p>` + \"{{last_name}}\";\n" ++
        "}\n";
    const merged = try built(merge);
    defer build_done(merged);

    const kept = merged.output.copies[0];
    try testing.expect(std.mem.indexOf(u8, kept, "\"{{first_name}}\"") != null);
    try testing.expect(std.mem.indexOf(u8, kept, "\"{{last_name}}\"") != null);
}

// ---------------------------------------------------------------------
// 4. A handler is async only when it awaits
// ---------------------------------------------------------------------

test "review 4: a plain handler is a plain function, an awaiting one async" {
    const source = page(signals ++
        "<a onclick=\"n++; return false\">a</a>" ++
        "<b onclick=\"await operation.save_note(null, {}); n++\">b</b>" ++
        "<i onclick=\"go(async function () { await operation.save_note(null, {}); })\">i</i>" ++
        "<u onclick=\"for await (const x of xs) n++\">u</u>");
    const result = try built(source);
    defer build_done(result);

    const table = result.output.table;
    const plain = "function ($ks, $kf, operation, event) {\n$ks.n++; return false\n}";
    try testing.expect(std.mem.indexOf(u8, table, ": " ++ plain) != null);
    try testing.expect(std.mem.indexOf(u8, table, "async " ++ plain) == null);
    const awaiting = ": async function ($ks, $kf, operation, event) {\nawait operation.save_note";
    try testing.expect(std.mem.indexOf(u8, table, awaiting) != null);
    // An `await` in a function nested in the handler is that function's.
    const nested = ": function ($ks, $kf, operation, event) {\ngo(async function () {";
    try testing.expect(std.mem.indexOf(u8, table, nested) != null);
    const loop = ": async function ($ks, $kf, operation, event) {\nfor await (";
    try testing.expect(std.mem.indexOf(u8, table, loop) != null);
}

test "review 4: `return false` in a handler that awaits is refused" {
    try refused(
        page("<form onsubmit=\"await operation.save_note(null, {}); return false\">x</form>"),
        .client_handler_async_returns_false,
        "return false",
    );
    try refused(
        page("<form onsubmit=\"if (!ok) return (false); " ++
            "await operation.save_note(null, {})\"></form>"),
        .client_handler_async_returns_false,
        "return (false)",
    );
    // Not the handler's own return.
    const nested = try built(page("<form onsubmit=\"await operation.save_note(null, {}); " ++
        "xs.filter(function (x) { return false })\">x</form>"));
    build_done(nested);
}

// ---------------------------------------------------------------------
// 5. Tagged templates
// ---------------------------------------------------------------------

test "review 5: a tagged template's server values are held to a plain template's rules" {
    try refused(
        "export const a = (v) => html`<a title=${esc(v)}>x</a>`;\n",
        .client_hole_unquoted,
        "${esc(v)}",
    );
    try refused(
        "export const a = (v) => html`<p ${v}>x</p>`;\n",
        .client_hole_in_tag,
        "${v}",
    );
    try refused(
        "export const a = (v) => html`<a title=` + esc(v) + html`>x</a>`;\n",
        .client_literal_ends_in_tag,
        "=` + esc",
    );
    try refused(
        "export const a = (v) => String.raw`<a title=` + esc(v) + String.raw`>x</a>`;\n",
        .client_literal_ends_in_tag,
        "=` + esc",
    );
    try refused(
        "export const a = (v) => String.raw`<a title=${esc(v)}>x</a>`;\n",
        .client_hole_unquoted,
        "${esc(v)}",
    );
}

test "review 5: a tagged template's pieces are refused, `String.raw`'s are compiled" {
    try refused(
        "export const a = html`<button onclick=\"save()\">x</button>`;\n",
        .client_tagged_template,
        "onclick",
    );
    try refused(
        "export const a = html`<p>{{shown}}</p>`;\n",
        .client_tagged_template,
        "{{shown}}",
    );
    try refused(
        "export const a = html`<script type=\"kissly\">sig a = 1;</script>`;\n",
        .client_tagged_template,
        "<script",
    );
    // A tagged template with no piece is left as it is, in a project
    // that is the client's too.
    const plain_source = "export const a = (v) => html`<a title=\"${esc(v)}\">x</a>`;\n";
    const plain = try built(plain_source);
    defer build_done(plain);

    try testing.expectEqualStrings(plain_source, plain.output.copies[0]);

    // `String.raw`: a backslash is a backslash, and the lines a rewrite
    // replaced are kept where markup ignores them.
    const raw_source = "export const a = String.raw`" ++ signals ++
        "<p title=\"a\\d\">{{n\n+ 1}}</p><button onclick=\"n++;\nn++\">x</button>" ++
        "<input value=\"{{n\n}}\"><textarea>{{n\n}}</textarea>`;\n";
    const raw = try built(raw_source);
    defer build_done(raw);

    const copy = raw.output.copies[0];
    try testing.expectEqual(std.mem.count(u8, raw_source, "\n"), std.mem.count(u8, copy, "\n"));
    try testing.expect(std.mem.indexOf(u8, copy, "\\\n") == null);
    try testing.expect(std.mem.indexOf(u8, copy, "title=\"a\\d\"") != null);
    try testing.expect(std.mem.indexOf(u8, copy, "<!--k:0--><!--/k--><!--\n-->") != null);
    try testing.expect(std.mem.indexOf(u8, copy, "data-k-h-click=\"0\"\n>") != null);
}

// ---------------------------------------------------------------------
// 6. svg and math
// ---------------------------------------------------------------------

test "review 6: raw text read as markup is refused wherever it stands; svg is plain markup" {
    // The review's input: the build no longer follows which element is
    // open inside svg, so the `<style>` whose content is unsafe read as
    // markup is refused where it stands, whatever came before it.
    try refused(
        page("<svg><foreignObject><div></svg></div></foreignObject>" ++
            "<style><a title=${esc(ctx.v)}></a></style></svg>"),
        .client_raw_text_read_two_ways,
        "<style>",
    );
    // With no raw text in it, svg and math are markup like any other,
    // their end tags in any order a browser recovers from.
    for ([_][]const u8{
        page("<svg><g><circle r=\"1\"></g></svg>"),
        page("<svg><foreignObject><p>x</foreignObject></svg>"),
        page("<svg><g><circle r=\"1\"/><text>a</text></g>" ++
            "<foreignObject><div><p>x</p><br></div></foreignObject></svg>" ++
            "<math><mrow><mi>x</mi></mrow></math><p>${esc(ctx.v)}</p>"),
    }) |source| {
        const result = try built(source);
        build_done(result);
    }
}

test "review 6: annotation-xml's encoding decides nothing for the build" {
    // Whether annotation-xml holds HTML (and its `<style>` raw text) is
    // the tree builder's to say: the content is refused under every
    // encoding when it is unsafe read as markup, and built under every
    // one when it is safe both ways.
    for ([_][]const u8{
        "MathML-Content", "${esc(ctx.e)}", "text/html", "TEXT/HTML", "text/&#104;tml",
    }) |encoding| {
        const unsafe = try std.fmt.allocPrint(
            testing.allocator,
            "export const a = (ctx) => `<math><annotation-xml encoding=\"{s}\">" ++
                "<style><a title=${{esc(ctx.v)}}></a></style></annotation-xml></math>`;\n",
            .{encoding},
        );
        defer testing.allocator.free(unsafe);

        try refused(unsafe, .client_raw_text_read_two_ways, "<style>");
        const safe = try std.fmt.allocPrint(
            testing.allocator,
            "export const a = (ctx) => `<math><annotation-xml encoding=\"{s}\">" ++
                "<style>a {{ color: ${{esc(ctx.v)}} }}</style></annotation-xml></math>`;\n",
            .{encoding},
        );
        defer testing.allocator.free(safe);

        const result = try built(safe);
        build_done(result);
    }
}

// ---------------------------------------------------------------------
// 7. Two holes
// ---------------------------------------------------------------------

test "review 7: `value(...)` in an attribute, and anything in srcdoc" {
    try refused(
        page("<p title=\"${value(ctx.v)}\">x</p>"),
        .client_value_outside_sig,
        "${value(ctx.v)}",
    );
    try refused(page("<p title='${ value (ctx.v) }'>x</p>"), .client_value_outside_sig, "${ value");
    try refused(
        page("<iframe srcdoc=\"${esc(ctx.v)}\"></iframe>"),
        .client_srcdoc,
        "${esc(ctx.v)}",
    );
    try refused(page("<iframe srcdoc=\"{{shown}}\"></iframe>"), .client_srcdoc, "{{shown}}");
    // A name that only begins with `value`, and fixed text in srcdoc.
    const fine = try built(page("<p title=\"${valueOf(ctx.v)}\">x</p>" ++
        "<iframe srcdoc=\"&lt;p&gt;x&lt;/p&gt;\"></iframe>"));
    build_done(fine);
}

// ---------------------------------------------------------------------
// 9. Smaller pieces
// ---------------------------------------------------------------------

test "review 9: what a signals script may not hold or be" {
    try refused(
        page("<script type=\"kissly\">sig a = \"<!--<script>\";</script>"),
        .client_script_comment_open,
        "<!--",
    );
    try refused(
        page("<script type=\"kissly\">sig big = 1e999;</script>"),
        .client_sig_not_finite,
        "1e999",
    );
    try refused(
        page("<script type=\"kissly\">sig big = -1e999;</script>"),
        .client_sig_not_finite,
        "-1e999",
    );
    try refused(
        page("<script type=\"kissly\">sig n = 0;\nreturn;\nfunction add() { n++; }</script>"),
        .client_script_return,
        "return;",
    );
    try refused(
        page("<script type=\" kissly \">sig n = 0;</script>"),
        .client_script_type_not_exact,
        " kissly ",
    );
    try refused(
        page("<script type=\"KISSLY\">sig n = 0;</script>"),
        .client_script_type_not_exact,
        "KISSLY",
    );
    // A `<` that a markup reading (a script inside svg) begins a tag
    // with: the engine would read another text than the build compiled.
    try refused(
        page("<script type=\"kissly\">sig n = 0;\nfunction f(a) { return n<a; }</script>"),
        .client_script_markup_open,
        "<a",
    );
    try refused(
        page("<script type=\"kissly\">sig n = 0;\nconst t = \"</b>\";</script>"),
        .client_script_markup_open,
        "</b",
    );
    // A `return` in a function of the script, a `<` before a space or a
    // digit, and a script wherever it stands (in svg the engine reads
    // the same text, since no reading makes a tag of any of it).
    const fine = try built(page("<svg><foreignObject><script type=\"kissly\">sig k = 0;\n" ++
        "function f(a) { return k < a || k <1 || a <= k; }</script></foreignObject>" ++
        "<script type=\"kissly\">sig j = 0;</script></svg>"));
    build_done(fine);
}

// ---------------------------------------------------------------------
// 11. Text a browser moves
// ---------------------------------------------------------------------

test "review 11: a text `{{ }}` directly inside an element that keeps no text" {
    const containers = [_][]const u8{
        "<table>{{shown}}<tr><td>x</td></tr></table>",
        "<table><tbody>{{shown}}<tr><td>x</td></tr></tbody></table>",
        "<table><thead>{{shown}}</thead></table>",
        "<table><tfoot>{{shown}}</tfoot></table>",
        "<table><tr>{{shown}}<td>x</td></tr></table>",
        "<table><tr><td>x</td></tr>{{shown}}</table>",
        "<table><colgroup>{{shown}}</colgroup></table>",
        "<select>{{shown}}<option>a</option></select>",
        "<html><head>{{shown}}</head></html>",
        // In a literal of its own, in a hole of the table's.
        "<table>${ctx.c ? `{{shown}}` : ``}<tr><td>x</td></tr></table>",
    };
    for (containers) |markup| {
        const source = try std.mem.concat(testing.allocator, u8, &.{
            "export const a = (ctx) => `", markup, "`;\n",
        });
        defer testing.allocator.free(source);

        try refused(source, .client_binding_text_moved, "{{shown}}");
    }
    const fine = try built(page(signals ++ "<table><caption>{{n}}</caption><tr><td>{{n}}</td>" ++
        "<th>{{n}}</th></tr></table><select><option>{{n}}</option></select>" ++
        "<table><tr><td>a<td>{{n}}</table>"));
    build_done(fine);
}

// ---------------------------------------------------------------------
// 8. An import the copy cannot follow
// ---------------------------------------------------------------------

test "review 8: an import that leaves the project's directory is refused" {
    const Case = struct { path: []const u8, source: []const u8, at: ?[]const u8 };
    const cases = [_]Case{
        .{
            .path = "src/handlers/page.ts",
            .source = "import { x } from \"../../../shared/x\";\n",
            .at = "\"../../../shared/x\"",
        },
        .{ .path = "src/page.ts", .source = "import \"../../x.ts\";\n", .at = "\"../../x.ts\"" },
        .{
            .path = "src/page.ts",
            .source = "const x = await import('../../x.ts');\n",
            .at = "'../../x.ts'",
        },
        .{
            .path = "src/page.ts",
            .source = "export { x } from \"../lib/../../x.ts\";\n",
            .at = "\"../lib/../../x.ts\"",
        },
        // Inside the project; a type, which is not in what runs; a
        // string that is no import.
        .{
            .path = "src/handlers/page.ts",
            .source = "import { x } from \"../../lib/x\";\n",
            .at = null,
        },
        .{
            .path = "src/page.ts",
            .source = "import type { X } from \"../../x.ts\";\n",
            .at = null,
        },
        .{ .path = "src/page.ts", .source = "const up = \"../../x.ts\";\n", .at = null },
    };
    for (cases) |case| {
        const result = try client_build.test_build(&.{
            .{ .path = case.path, .content = case.source },
            examples_client.beside,
            .{ .path = "lib/x.ts", .content = "export const x = 1;\n" },
        }, &operations);
        defer build_done(result);

        const at = case.at orelse {
            try testing.expectEqual(@as(u32, 0), result.list.errors_total);
            continue;
        };
        try testing.expectEqual(@as(u32, 1), result.list.errors_total);
        const found = result.list.errors_slice()[0];
        try testing.expectEqual(Kind.client_import_leaves_project, found.kind);
        try testing.expectEqual(std.mem.indexOf(u8, case.source, at).?, found.span.start);
    }
}
