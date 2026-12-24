//! The audit of the build's two fix rounds (2026-12-23): the inputs it
//! built that passed the build and that a browser reads another way,
//! each through the build. One test per input, with the audit's own
//! text. (Its fourth input, a text binding whose table opens in another
//! literal, is the engine's to report, where the fact is in the DOM:
//! `packages/client/test/browser_test.js`.)

const std = @import("std");
const testing = std.testing;

const client_build = @import("client_build.zig");
const diagnostic = @import("build_diagnostic.zig");

const Kind = diagnostic.Kind;
const TestBuild = client_build.TestBuild;

/// The audit's project: a signals script, a handler, and the input as
/// one more line of the render.
fn project(comptime line: []const u8) []const u8 {
    return "import { esc } from \"tigerweb-node\";\n" ++
        "export function render(v: string) {\n" ++
        "  " ++ line ++ "\n" ++
        "  const s = `<script type=\"kissly\">sig n = 0;</script>" ++
        "<button onclick=\"n++\">{{n}}</button>`;\n" ++
        "  return s;\n" ++
        "}\n";
}

fn build_done(result: *TestBuild) void {
    result.deinit();
    testing.allocator.destroy(result);
}

/// Refused with `kind` at the first `at` of `source`.
fn refused(source: []const u8, kind: Kind, at: []const u8) !void {
    const result = try client_build.test_build(
        &.{.{ .path = "handlers/page.ts", .content = source }},
        &.{},
    );
    defer build_done(result);

    const offset: u32 = @intCast(std.mem.indexOf(u8, source, at).?);
    for (result.list.errors_slice()) |found| {
        if (found.kind == kind and found.span.start == offset) return;
    }
    std.debug.print("not refused as {s} at {d}:\n{s}\nthe build said:\n", .{
        @tagName(kind), offset, source,
    });
    for (result.list.errors_slice()) |found| {
        std.debug.print("  {s} at {d} '{s}'\n", .{
            @tagName(found.kind), found.span.start, found.name.slice(),
        });
    }
    return error.TestNotRefused;
}

test "audit 1: a CDATA section, which a browser reads to `]]>` inside svg" {
    // The build read `<![CDATA[>` as a comment that ends at the first
    // `>`; inside svg Chromium reads to `]]>`, and `<g>` got the
    // visitor's attributes.
    try refused(
        project("const t = `<svg><![CDATA[><a b=\"]]><g c=${esc(v)} d=\"></a></svg><p>\"</p>`;"),
        .client_markup_declaration,
        "<![CDATA[",
    );
}

test "audit 2: raw text where a browser reads none, inside select" {
    // Chromium does not read `<xmp>` in a select as raw text; the build
    // did, and `<option>` got the visitor's attributes.
    try refused(
        project("const t = `<select><xmp><option a=\"</xmp>" ++
            "<b c=\"${esc(v)}\">x</option></select>`;"),
        .client_raw_text_read_two_ways,
        "<xmp>",
    );
}

test "audit 3: a regular expression after `if (...)`" {
    // The build's own reader of the file took the `/` after `)` for a
    // division and read the rest of the file out of phase: the hole
    // inside the tag was not refused and the project was judged not to
    // write the client at all. The file is read from the grammar's
    // tree now (`client_literals.zig`), where a regular expression is
    // a node.
    try refused(
        project("if (v) /\"/.test(v); const t = `<p ${esc(v)}>x</p><b onclick=\"n++\">`; " ++
            "const u = \"\";"),
        .client_hole_in_tag,
        "${esc(v)}>x",
    );
}

test "a file that does not parse is refused, in a project that writes no client too" {
    // Read in part, such a file is what the third input was: a page
    // the build never saw.
    const source = "export function render(v: string) {\n" ++
        "  if (v) return `<p onclick=\"go()\" ${v}>`;\n" ++
        "  return `<p>` +;\n" ++
        "}\n";
    const result = try client_build.test_build(
        &.{.{ .path = "handlers/page.ts", .content = source }},
        &.{},
    );
    defer build_done(result);

    const errors = result.list.errors_slice();
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqual(Kind.client_file_not_parsed, errors[0].kind);
}

test "a literal in a hole ends in the tag and the attribute it began in" {
    // It begins and ends in a "..." value, of another tag: the build
    // read what follows the hole as the first tag's.
    try refused(
        project("const t = `<p title=\"${v ? `a\"><p title=\"b` : ``}\">x</p>`;"),
        .client_nested_literal_changes_context,
        "a\"><p",
    );
    try refused(
        project("const t = `<p ${v ? ` hidden><p ` : ``}>x</p>`;"),
        .client_nested_literal_changes_context,
        " hidden><p ",
    );
    try refused(
        project("const t = `<p title=\"${v ? `a\" title=\"b` : ``}\">x</p>`;"),
        .client_nested_literal_changes_context,
        "a\" title=\"b",
    );
}

test "pages in parse5: a `<` written as an escape, and a tag's name in the next literal" {
    // `client_page_fuzz.zig`'s first find. The build let a string end
    // right after `<` when the character was written `\x3c`, as the
    // developer's word that it is data; glued before the next literal
    // it opens a tag all the same, and that literal's server value,
    // which the build read as text, is the tag's attributes.
    try refused(
        project("const a = '\\x3c'; const t = `noembed ${esc(v)}`; const u = a + t + `>`;"),
        .client_text_lt_starts_tag,
        "\\x3c'",
    );
    try refused(
        project("const a = `\\x3c`; const t = `script>${esc(v)}`; const u = a + t;"),
        .client_text_lt_starts_tag,
        "\\x3c`",
    );
}

test "pages in parse5: a bound attribute's marker before a `=`" {
    // `client_page_fuzz.zig`, seed 351 of a sweep. The marker was a
    // bare name, written after the value's quote: the `=` that follows
    // in the tag (the start of an attribute's name there, to a
    // browser) made what comes after it the marker's value.
    const result = try client_build.test_build(&.{.{
        .path = "handlers/page.ts",
        .content = project("const t = `<a title=\"{{n + 1}}\"=x>y</a>`;"),
    }}, &.{});
    defer build_done(result);

    try testing.expectEqual(@as(u32, 0), result.list.errors_total);
    const copy = result.output.copies[0];
    try testing.expect(std.mem.indexOf(u8, copy, "\" data-k-a-0=1 =x>y</a>") != null);
}

test "review 2: `<!--` in a script that is not a signals script" {
    // After `<!--` a browser's tokenizer reads a script in its escaped
    // states, where a later `<script>` makes the next `</script>` part
    // of the text: the script the build read as closed went on, through
    // the quote of the next tag's value, and the tag after it was the
    // visitor's. No script may hold `<!--`, whatever its type.
    try refused(
        project("const t = `<script type=\"application/json\"><!--<script>--!></script>" ++
            "<p title=\"</script><p class=${esc(v)}>\">x</p>`;"),
        .client_script_comment_open,
        "<!--",
    );
    try refused(
        project("const t = `<script src=\"/a.js\"> <!-- </script><p>${esc(v)}</p>`;"),
        .client_script_comment_open,
        "<!--",
    );
}

test "review 1: a file a render's file imports is read, whatever its extension" {
    // `more.mts` was copied beside the handlers and never read: a
    // render that called `more(esc(v))` sent a tag whose attributes
    // were the visitor's.
    const page = "import { esc } from \"tigerweb-node\";\n" ++
        "import { more } from \"./more.mjs\";\n" ++
        "export function render(v: string) {\n" ++
        "  return `<script type=\"kissly\">sig n = 0;</script>` + more(esc(v));\n}\n";
    const more = "export const more = (name: string) =>\n" ++
        "  `<p class=${name} onclick=\"n++\">{{n}}</p>`;\n";
    const result = try client_build.test_build_roots(&.{
        .{ .path = "handlers/page.ts", .content = page },
        .{ .path = "handlers/more.mts", .content = more },
    }, &.{.{ .file = 0, .page = true }}, &.{}, &.{});
    defer build_done(result);

    try testing.expectEqual(@as(u32, 1), result.list.errors_total);
    const found = result.list.errors_slice()[0];
    try testing.expectEqual(Kind.client_hole_unquoted, found.kind);
    try testing.expectEqualStrings("handlers/more.mts", result.files[found.file].path);
}

test "review 1: an import the build cannot follow to a file is refused at the specifier" {
    const cases = [_]struct { []const u8, Kind }{
        .{ "import { more } from \"#lib/more\";", .client_import_alias },
        .{ "import { more } from \"./more.tsx\";", .client_import_no_grammar },
        .{ "import data from \"./data.json\" with { type: \"json\" };", .client_import_no_grammar },
        .{ "import { more } from \"./missing.js\";", .client_import_not_found },
        .{ "const more = await import(\"./\" + name);", .client_import_not_literal },
        .{ "const more = await import(`./${name}.ts`);", .client_import_not_literal },
        .{ "const more = require(name);", .client_import_not_literal },
        .{ "const more = require((\"./more.tsx\"));", .client_import_not_literal },
        .{ "const more = await import(`./more.tsx`);", .client_import_not_literal },
        .{ "export * from \"../../outside.ts\";", .client_import_leaves_project },
        .{ "import more = require(\"../node_modules/x/more.js\");", .client_import_leaves_project },
    };
    for (cases) |case| {
        const result = try client_build.test_build_roots(&.{
            .{ .path = "handlers/page.ts", .content = case[0] },
            .{ .path = "handlers/more.tsx", .content = "" },
            .{ .path = "handlers/data.json", .content = "{}" },
            .{ .path = "node_modules/x/more.js", .content = "" },
        }, &.{.{ .file = 0, .page = true }}, &.{}, &.{});
        defer build_done(result);

        if (result.list.errors_total != 1 or result.list.errors_slice()[0].kind != case[1]) {
            std.debug.print("{s}: expected {s}\n", .{ case[0], @tagName(case[1]) });
            for (result.list.errors_slice()) |found| {
                std.debug.print("  {s}\n", .{@tagName(found.kind)});
            }
            return error.TestNotRefused;
        }
    }
    // A package, a type, and a file by each name the loader finds it
    // under are not refused.
    const fine = "import { esc } from \"tigerweb-node\";\nimport fs from \"node:fs\";\n" ++
        "import type { More } from \"./nowhere.ts\";\nimport \"./more.js\";\n" ++
        "import \"./more\";\nconst again = require(\"./more.ts\");\n" ++
        "const later = await import(\"./dir\");\n";
    const result = try client_build.test_build_roots(&.{
        .{ .path = "handlers/page.ts", .content = fine },
        .{ .path = "handlers/more.ts", .content = "" },
        .{ .path = "handlers/dir/index.ts", .content = "" },
    }, &.{.{ .file = 0, .page = true }}, &.{}, &.{});
    defer build_done(result);

    try testing.expectEqual(@as(u32, 0), result.list.errors_total);
    try testing.expectEqual(@as(usize, 3), result.output.copies.len);
}

test "review 3: a handler the build does not compile is refused, in a project of one file" {
    // Each was built in silence when nothing else in the project was
    // the client's: the project was judged not to write the client,
    // and the refusal dropped. No refusal depends on such a judgement.
    const sources = [_][]const u8{
        "export const b = \"<button \" + 'onclick=\"n++\"' + \">x</button>\";\n",
        "export const s = `<script type=\"k&#105;ssly\">sig n = 1;</script>`;\n",
        "export const b = `<button${c ? ` onclick=\"n++\"` : ``}>x</button>`;\n",
    };
    for (sources) |source| {
        const result = try client_build.test_build(
            &.{.{ .path = "handlers/page.ts", .content = source }},
            &.{},
        );
        defer build_done(result);

        if (result.list.errors_total == 0) {
            std.debug.print("built in silence:\n{s}", .{source});
            return error.TestNotRefused;
        }
    }
}
