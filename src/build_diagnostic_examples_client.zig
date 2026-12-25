//! The examples of the client's kinds (`build_diagnostic_client.zig`),
//! for `build_diagnostic_examples.zig`: a handler file with a page that
//! has the mistake in it. Each is also built, by the build itself, in
//! `client_build_test.zig`, which checks that the build refuses it with
//! its kind at its place: an example is never only words.

const examples = @import("build_diagnostic_examples.zig");
const diagnostic = @import("build_diagnostic.zig");

const Example = examples.Example;
const Kind = diagnostic.Kind;

const ts = "src/notes.ts";

/// A second page of the examples' project, and of the tests' that want
/// a project of more than the file they look at.
pub const beside: diagnostic.File = .{
    .path = "src/page.ts",
    .content = "export const shown = `<script type=\"kissly\">sig shown = 1;</script>" ++
        "<p>{{shown}}</p>`;\n",
};

/// A file the examples' project holds that is no TypeScript: what
/// `client_import_no_grammar`'s example imports.
pub const chart: diagnostic.File = .{
    .path = "src/chart.tsx",
    .content = "export const chart = <svg></svg>;\n",
};

/// The operations the examples' pages may call.
pub const operations = [_][]const u8{"save_note"};

fn page(comptime markup: []const u8) []const u8 {
    return "export function render(ctx, page) {\n  page.html(`" ++ markup ++ "`);\n}\n";
}

fn script(comptime code: []const u8) []const u8 {
    return page("<script type=\"kissly\">" ++ code ++ "</script>");
}

pub fn example_place(kind: Kind) ?Example {
    return switch (kind) {
        .client_tagged_template => .{
            .path = ts,
            .source = "export const page = html`<button onclick=\"save()\">Save</button>`;\n",
            .at = "onclick",
        },
        .client_value_outside_sig => .{
            .path = ts,
            .source = page("<p title=\"${value(title)}\">x</p>"),
            .at = "${value(title)}",
        },
        .client_srcdoc => .{
            .path = ts,
            .source = page("<iframe srcdoc=\"${esc(preview)}\"></iframe>"),
            .at = "${esc(preview)}",
            .name = "a server value",
        },
        .client_script_type_not_exact => .{
            .path = ts,
            .source = page("<script type=\"Kissly\">sig n = 1;</script>"),
            .at = "Kissly",
        },
        .client_script_comment_open => .{
            .path = ts,
            .source = page("<script type=\"application/json\"><!-- {\"a\": 1} --></script>"),
            .at = "<!--",
        },
        .client_import_leaves_project => .{
            .path = ts,
            .source = "import { layout } from \"../../shared/layout.ts\";\n",
            .at = "\"../../shared",
            .name = "outside the project",
        },
        .client_import_alias => .{
            .path = ts,
            .source = "import { layout } from \"#lib/layout\";\n",
            .at = "\"#lib",
            .name = "a `#` import",
        },
        .client_import_not_found => .{
            .path = ts,
            .source = "import { layout } from \"./layuot.ts\";\n",
            .at = "\"./layuot",
            .name = "src/layuot.ts",
        },
        .client_import_no_grammar => .{
            .path = ts,
            .source = "import { chart } from \"./chart.tsx\";\n",
            .at = "\"./chart",
            .name = "src/chart.tsx",
        },
        .client_import_not_literal => .{
            .path = ts,
            .source = "export async function report(name: string) {\n" ++
                "  return await import(\"./reports/\" + name + \".ts\");\n}\n",
            .at = "(\"./reports/",
        },
        .client_tsconfig_paths => .{
            .path = "tsconfig.json",
            .source = "{\n  \"compilerOptions\": {\n" ++
                "    \"paths\": { \"@lib/*\": [\"./src/lib/*\"] }\n  }\n}\n",
            .at = "\"paths\"",
            .name = "paths",
        },
        .client_literal_starts_in_tag => .{
            .path = ts,
            .source = "const rest = ' onclick=\"save()\">Save</button>';\n",
            .at = "onclick=\"",
        },
        .client_literal_ends_in_tag => .{
            .path = ts,
            .source = "const open = '<button class=\"save\" ' + more;\n",
            .at = " '",
            .after = "\"save\"",
            .name = "between attributes",
        },
        .client_literal_ends_open => .{
            .path = ts,
            .source = "const open = '<p title=\"' + esc(title) + '\">x</p>';\n",
            .at = "\"' +",
            .name = "in a \"...\" value",
        },
        .client_text_lt_starts_tag => .{
            .path = ts,
            .source = "const less = \"a <\";\nexport const shown = `${less} b`;\n",
            .at = "<\";",
            .name = "ends right after `<`",
        },
        .client_nested_literal_changes_context => .{
            .path = ts,
            .source = page("<p>${ok ? `<b title=\"` : \"\"}x</p>"),
            .at = "<b title",
            .name = "in a \"...\" value",
        },
        .client_hole_in_script_attribute => .{
            .path = ts,
            .source = page("<script src=\"${url}\"></script>"),
            .at = "${url}",
        },
        .client_hole_in_plain_script => .{
            .path = ts,
            .source = page("<script type=\"application/json\">{\"who\":\"${customer}\"}</script>"),
            .at = "${customer}",
        },
        .client_hole_unquoted => .{
            .path = ts,
            .source = page("<input value=${draft}>"),
            .at = "${draft}",
        },
        .client_hole_in_tag => .{
            .path = ts,
            .source = page("<p ${attributes}>x</p>"),
            .at = "${attributes}",
            .name = "between attributes",
        },
        .client_hole_in_comment => .{
            .path = ts,
            .source = page("<!-- ${note} -->"),
            .at = "${note}",
            .name = "in a comment",
        },
        .client_marker_comment => .{
            .path = ts,
            .source = page("<p><!--k:1-->x</p>"),
            .at = "<!--k:",
        },
        .client_markup_declaration => .{
            .path = ts,
            .source = page("<svg><![CDATA[ a < b ]]></svg>"),
            .at = "<![CDATA[",
            .name = "a CDATA section",
        },
        .client_plaintext => .{
            .path = ts,
            .source = page("<p>The log:</p><plaintext>"),
            .at = "<plaintext",
        },
        .client_raw_text_read_two_ways => .{
            .path = ts,
            .source = page("<select><xmp><option title=\"</xmp>${esc(name)}</option></select>"),
            .at = "<xmp>",
            .name = "xmp",
        },
        .client_live_in_noscript => .{
            .path = ts,
            .source = page("<noscript><button onclick=\"go()\">x</button></noscript>"),
            .at = "<button",
        },
        .client_framework_attribute => .{
            .path = ts,
            .source = page("<p data-k-a-1>x</p>"),
            .at = "data-k-a-1",
            .name = "data-k-a-1",
        },
        .client_script_type_encoded => .{
            .path = ts,
            .source = page("<script type=\"&#107;issly\">sig n = 1;</script>"),
            .at = "&#107;",
        },
        .client_answer_script => .{
            .path = ts,
            .source = page("<script type=\"kissly-answer\">x</script>"),
            .at = "<script",
        },
        .client_engine_script => .{
            .path = ts,
            .source = page("<head><script src=\"/kissly-1f.js\"></script></head>"),
            .at = "<script",
        },
        .client_failure_element => .{
            .path = ts,
            .source = page("<div id=\"kissly-failure\" onclick=\"go()\"></div>"),
            .at = "onclick",
        },
        .client_inline_script => .{
            .path = ts,
            .source = page("<button onclick=\"start()\">Start</button>" ++
                "<script>function start() {}</script>"),
            .at = "<script>",
        },
        .client_sig_in_plain_script => .{
            .path = ts,
            .source = page("<script>sig n = 1;</script>"),
            .at = "<script>",
        },
        .client_script_not_closed => .{
            .path = ts,
            .source = page("<script type=\"kissly\">sig n = 1;"),
            .at = "<script",
        },
        else => null,
    };
}

pub fn example_piece(kind: Kind) ?Example {
    return switch (kind) {
        .client_binding_reads_no_signal => .{
            .path = ts,
            .source = page("<p>Hello {{first_name}}</p>"),
            .at = "{{first_name}}",
        },
        .client_binding_text_moved => .{
            .path = ts,
            .source = page("<script type=\"kissly\">sig total = 0;</script>" ++
                "<table>{{total}}<tr><td>x</td></tr></table>"),
            .at = "{{total}}",
            .name = "table",
        },
        .client_binding_in_template => .{
            .path = ts,
            .source = page("<script type=\"kissly\">sig n = 0;</script>" ++
                "<template><p>{{n}}</p></template>"),
            .at = "{{n}}",
        },
        .client_handler_async_returns_false => .{
            .path = ts,
            .source = page("<form onsubmit=\"await action.save_note(null, {}); " ++
                "return false\">x</form>"),
            .at = "return false",
        },
        .client_attribute_duplicate => .{
            .path = ts,
            .source = page("<button onclick=\"a()\" onclick=\"b()\">x</button>"),
            .at = "onclick",
            .name = "onclick",
        },
        .client_handler_unquoted => .{
            .path = ts,
            .source = page("<button onclick=go()>x</button>"),
            .at = "onclick",
            .name = "onclick",
        },
        .client_handler_not_closed => .{
            .path = ts,
            .source = "const button = '<button onclick=\"save(' + id + ')\">Save</button>';\n",
            .at = "onclick",
            .name = "onclick",
        },
        .client_hole_in_handler => .{
            .path = ts,
            .source = page("<button onclick=\"save(${id})\">x</button>"),
            .at = "${id}",
            .name = "onclick",
        },
        .client_hole_in_binding => .{
            .path = ts,
            .source = page("<p>{{count + ${base}}}</p>"),
            .at = "${base}",
        },
        .client_hole_in_script => .{
            .path = ts,
            .source = script("sig n = 1;\nfunction f() { return ${limit}; }"),
            .at = "${limit}",
        },
        .client_hole_beside_binding => .{
            .path = ts,
            .source = page("<p title=\"{{greeting}} ${who}\">x</p>"),
            .at = "${who}",
        },
        .client_binding_not_closed => .{
            .path = ts,
            .source = page("<p>{{count</p>"),
            .at = "{{",
        },
        .client_binding_in_tag => .{
            .path = ts,
            .source = page("<p {{shown}}>x</p>"),
            .at = "{{shown}}",
        },
        .client_binding_unquoted => .{
            .path = ts,
            .source = page("<p title={{t}}>x</p>"),
            .at = "{{t}}",
            .name = "title",
        },
        .client_binding_quote_ends => .{
            .path = ts,
            .source = page("<p title=\"{{a ? \"x\" : \"y\"}}\">z</p>"),
            .at = "\"x\"",
            .name = "title",
        },
        .client_binding_attribute_not_closed => .{
            .path = ts,
            .source = "const p = '<p title=\"{{t}}' + more + '\">x</p>';\n",
            .at = "title",
            .name = "title",
        },
        .client_binding_in_title => .{
            .path = ts,
            .source = page("<title>{{heading}}</title>"),
            .at = "{{heading}}",
        },
        .client_binding_breaks_markup => .{
            .path = ts,
            .source = page("<p>{{a <b}}</p>"),
            .at = "<b}}",
        },
        .client_binding_not_whole => .{
            .path = ts,
            .source = page("<input value=\"n: {{n}}\">"),
            .at = "n: {{n}}",
            .name = "value",
        },
        .client_binding_not_one_expression => .{
            .path = ts,
            .source = page("<p>{{a); (b}}</p>"),
            .at = "{{a)",
        },
        .client_character_reference => .{
            .path = ts,
            .source = page("<button onclick=\"go('a &copy; b')\">x</button>"),
            .at = "&copy;",
        },
        .client_backslash => .{
            .path = ts,
            .source = page("<button onclick=\"go(/\\d+/)\">x</button>"),
            .at = "\\d",
        },
        .client_mirror_not_bound => .{
            .path = ts,
            .source = page("<script type=\"kissly\">sig draft = \"\";</script>" ++
                "<input oninput=\"draft = this.value\">"),
            .at = "oninput",
            .name = "draft",
        },
        .client_mirror_unchecked => .{
            .path = ts,
            .source = "const input = '<script type=\"kissly\">sig draft = \"\";</script>" ++
                "<input oninput=\"draft = this.value\"' + rest;\n",
            .at = "<input",
            .name = "draft",
        },
        else => null,
    };
}

pub fn example_script(kind: Kind) ?Example {
    return switch (kind) {
        .client_sig_not_finite => .{
            .path = ts,
            .source = script("sig big = 1e999;"),
            .at = "1e999",
            .name = "big",
        },
        .client_script_return => .{
            .path = ts,
            .source = script("sig n = 1;\nif (n > 1) return;\nfunction add() { n++; }"),
            .at = "return",
            .after = "n > 1) ",
        },
        .client_sig_not_first => .{
            .path = ts,
            .source = script("function f() {}\nsig n = 1;"),
            .at = "sig n",
        },
        .client_sig_not_one_name => .{
            .path = ts,
            .source = script("sig a = 1, b = 2;"),
            .at = "sig a",
        },
        .client_sig_declared_twice => .{
            .path = ts,
            .source = script("sig n = 1; sig n = 2;"),
            .at = "n = 2",
            .name = "n",
        },
        .client_sig_without_value => .{
            .path = ts,
            .source = script("sig n;"),
            .at = "n;",
            .name = "n",
        },
        .client_sig_encoder_required => .{
            .path = ts,
            .source = script("sig body = ${note.body};"),
            .at = "${note.body}",
            .name = "body",
        },
        .client_sig_not_a_value => .{
            .path = ts,
            .source = script("sig t = Date.now();"),
            .at = "Date.now()",
            .name = "t",
        },
        .client_sig_not_json => .{
            .path = ts,
            .source = script("sig s = 'hi';"),
            .at = "'hi'",
            .name = "s",
        },
        .client_sig_reads_signal => .{
            .path = ts,
            .source = script("sig a = 1; sig b = a;"),
            .at = "a;",
            .after = "b = ",
            .name = "a",
        },
        .client_name_collides => .{
            .path = ts,
            .source = script("sig total = 0;\nfunction total() { return 1; }"),
            .at = "total = 0",
            .name = "total",
        },
        .client_script_name_not_function => .{
            .path = ts,
            .source = page("<script type=\"kissly\">sig n = 1; const limit = 5;</script>" ++
                "<p>{{limit}}</p>"),
            .at = "limit}}",
            .name = "limit",
        },
        .client_signal_redeclared => .{
            .path = ts,
            .source = page("<script type=\"kissly\">sig n = 1;</script>" ++
                "<button onclick=\"let n = 2; go(n)\">x</button>"),
            .at = "n = 2",
            .name = "n",
        },
        .client_script_syntax => .{
            .path = ts,
            .source = script("sig n = 1;\nfunction f( {}"),
            .at = "function f(",
        },
        .client_handler_syntax => .{
            .path = ts,
            .source = page("<button onclick=\"save(\">x</button>"),
            .at = "save(",
            .name = "onclick",
        },
        .client_binding_syntax => .{
            .path = ts,
            .source = page("<p>{{a +}}</p>"),
            .at = "+}}",
        },
        .client_code_too_deep => .{
            .path = ts,
            .source = page("<p>{{" ++ "[" ** 300 ++ "]" ** 300 ++ "}}</p>"),
            .at = "[",
            .after = "{{" ++ "[" ** 252,
        },
        .client_literals_too_deep => .{
            .path = ts,
            .source = "const a = " ++ "`${" ** 17 ++ "1" ++ "}`" ** 17 ++ ";\n",
            .at = "`",
            .after = "`${" ** 16,
        },
        .client_file_not_parsed => .{
            .path = ts,
            .source = "const a = `<p>hello</p>`;\nconst b = \"unclosed;\n",
            .at = "const b",
        },
        .client_literals_unreadable => .{
            .path = ts,
            .source = "const a = `<p>{{1}}</p>`;\nconst b = \"\\u{110000}\";\n",
            .at = "\"\\u{110000}",
        },
        else => null,
    };
}

pub fn example_code(kind: Kind) ?Example {
    return switch (kind) {
        .client_code_refused_by_browser => .{
            .path = ts,
            .source = page("<button onclick=\"x = a ?? b || c\">x</button>"),
            .at = "x = a",
            .name = "Unexpected token '||'",
        },
        .client_action_computed => .{
            .path = ts,
            .source = page("<button onclick=\"action[name](null, {})\">x</button>"),
            .at = "action[name]",
        },
        .client_action_unknown => .{
            .path = ts,
            .source = page("<button onclick=\"action.save_nte(null, {})\">x</button>"),
            .at = "save_nte",
            .name = "save_nte",
        },
        .client_action_in_binding => .{
            .path = ts,
            .source = page("<p>{{action.save_note(null, {})}}</p>"),
            .at = "action.save_note",
        },
        .client_operation_renamed => .{
            .path = ts,
            .source = page("<button onclick=\"operation.save_note(null, {})\">x</button>"),
            .at = "operation",
            .name = "save_note",
        },
        .client_document_write => .{
            .path = ts,
            .source = page("<button onclick=\"document.write('x')\">x</button>"),
            .at = "document.write",
        },
        .client_document_current_script => .{
            .path = ts,
            .source = page("<p>{{document.currentScript.id}}</p>"),
            .at = "document.currentScript",
        },
        .client_with => .{
            .path = ts,
            .source = page("<button onclick=\"with (o) { go(x); }\">x</button>"),
            .at = "with",
        },
        .client_same_text_two_ways => .{
            .path = "src/orders.ts",
            .source = page("<script type=\"kissly\">sig count = 0;</script>" ++
                "<p>{{label + count}}</p>"),
            .at = "{{label",
            .name = "label",
            .related = .{
                .path = ts,
                .source = page("<script type=\"kissly\">sig label = \"Notes\"; " ++
                    "sig count = 0;</script><p>{{label + count}}</p>"),
                .at = "{{label",
            },
        },
        .client_signal_sent_by_read => .{
            .path = ts,
            .source = "const note = `<script type=\"kissly\">sig draft = \"\";</script>" ++
                "<input value=\"{{draft}}\" oninput=\"draft = this.value\">`;\n\n" ++
                "// [render] .get_note\n" ++
                "export function render(ctx: RenderContext, page: Page) {\n" ++
                "  page.html(note);\n  page.set({ draft: ctx.prefetched.note.body });\n}\n",
            .at = "draft:",
            .name = "draft",
        },
        .client_render_returns_value => .{
            .path = ts,
            .source = "// [render] .get_note\n" ++
                "export function render(ctx: RenderContext, page: Page) {\n" ++
                "  return `<p id=\"note\">${esc(ctx.prefetched.note.body)}</p>`;\n}\n",
            .at = "return `<p id=\"note\">${esc(ctx.prefetched.note.body)}</p>`;",
        },
        .client_js_code_not_literal => .{
            .path = ts,
            .source = "page.run(code, { url });\n",
            .at = "(code",
        },
        .client_selector_invalid => .{
            .path = ts,
            .source = "page.html(`<li>${esc(item.name)}</li>`, { append: \"#list >\" });\n",
            .at = "\"#list >\"",
            .name = "a `>`, `+` or `~` has nothing after it",
        },
        .client_js_values_not_object => .{
            .path = ts,
            .source = "page.run(\"location.assign(url)\", values);\n",
            .at = ", values",
        },
        .client_js_code_syntax => .{
            .path = ts,
            .source = "page.run(\"location.assign(\", { url });\n",
            .at = "location",
        },
        .client_js_code_two_ways => .{
            .path = ts,
            .source = "page.run(\"go(a)\", { a });\n" ++
                "page.run(\"go(a)\", { a, b });\n",
            .at = "go(a)",
            .after = "{ a });",
            .related = .{ .at = "go(a)" },
        },
        else => null,
    };
}
