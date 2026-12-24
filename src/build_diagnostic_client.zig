//! What the build says when it refuses a page's client pieces
//! (`client_markup.zig`, `client_build.zig`): the words of every
//! `client_` kind of `build_diagnostic.zig`, gathered there with the
//! others. Its own file because `build_diagnostic.zig` holds the
//! writer and the rest of the words. The rules and why each exists:
//! `docs/plans/client-light-state.md`, "What the build refuses", and
//! `docs/plans/client-travel.md`, section 2.

const diagnostic = @import("build_diagnostic.zig");

const Text = diagnostic.Text;

fn error_text(title: []const u8, label: []const u8, why: []const u8, help: []const u8) Text {
    return .{ .title = title, .label = label, .why = why, .help = help, .related = "" };
}

fn related_text(
    title: []const u8,
    label: []const u8,
    related: []const u8,
    why: []const u8,
    help: []const u8,
) Text {
    var text = error_text(title, label, why, help);
    text.related = related;
    return text;
}

const server_value_help = "put it in a `sig` (`sig x = ${value(x)};`) or in a `data-` " ++
    "attribute and read `this.dataset`";

const encoder_why = "the markup encoder does not escape a space, `=` or letters, so a " ++
    "visitor's text there becomes attributes or a tag of its own, a `data-k-` marker " ++
    "among them, and the build cannot know what the browser will read";

const compiled_once = "a piece is compiled once for every request and found in the page " ++
    "by its text; with a server value in it, its text changes per request and no " ++
    "compiled function has it";

const engine_whole = "the engine works a bound value out whole from what the build read";

/// Where a literal is and what it holds: the refusals of place.
pub const texts_place = .{
    .client_tagged_template = error_text(
        "a handler, a signals script or `{{ }}` in a tagged template",
        "a tagged template's markup is not read",
        "the tag function is given the template's parts and returns what it likes, so " ++
            "the build cannot compile or rewrite what is in them: it checks only where " ++
            "the template's server values go",
        "write the page in an untagged template literal (`String.raw` is read as one)",
    ),
    .client_literal_starts_in_tag = error_text(
        "a literal starts inside a tag the build cannot see",
        "after a `>` and before any `<`",
        "a literal that is not inside another's `${}` is read as starting in text; this " ++
            "one has a `>` before any `<`, so it starts inside a tag glued on from outside, " ++
            "and the build cannot tell whether this is in text or in an attribute",
        "write the whole tag in one literal; glue pages between elements, not inside a tag",
    ),
    .client_literal_ends_in_tag = error_text(
        "a literal ends inside a tag",
        "ends {name}",
        "what follows it (glued on with `+` or by a function) is read by the browser " ++
            "inside the tag, where the markup encoder does not escape a space, `=` or " ++
            "letters: a value there can add attributes of its own, a `data-k-` marker " ++
            "among them",
        "end the literal after the tag's `>` and write the tag whole; put a server value " ++
            "in a quoted attribute with `${}`",
    ),
    .client_literal_ends_open = error_text(
        "a literal ends inside a value or an element it leaves open",
        "ends {name}",
        "the build reads every literal that is not inside another's `${}` as starting in " ++
            "text; what follows this one (glued on with `+` or by a function) is read by " ++
            "the browser where this one ends, so a server value glued on there, or a hole " ++
            "of the next literal, lands where the build did not check it: past the value's " ++
            "quote, or as markup where the build reads text",
        "write the value, the element or the svg whole in one literal, and put the " ++
            "server's value in it with a `${}` hole",
    ),
    .client_text_lt_starts_tag = error_text(
        "a `<` in a string the build cannot tell is not part of a page",
        "{name}",
        "the build reads every string as a piece of a page unless the code shows it is " ++
            "not (compared with `===`, a `case`, searched or split by): glued before more " ++
            "text (with `+`, by a function, in an array that is joined), a `<` here is the " ++
            "start of a tag to the browser, and the letters, spaces and `=` after it, a " ++
            "server value's among them, which the markup encoder leaves as they are, are " ++
            "its name and attributes",
        "if it is text on the page, write `&lt;` (`a &lt; b`); if it is data, compare or " ++
            "search with it where you write it (`c === \"<\"`, `s.split(\"<\")`), " ++
            "however the character is written (`\"\\x3c\"` is the same `<`); a server " ++
            "value never goes right after a `<`: put it in text or a quoted attribute",
    ),
    .client_nested_literal_changes_context = error_text(
        "a literal in a `${}` leaves the outer literal in another state",
        "ends {name}",
        "the outer literal goes on after the `${}` as if this one ended where it began, " ++
            "so the build would read the rest of the page wrong",
        "close in this literal what it opens (a quote, a tag, a comment), or move the " ++
            "whole element into it",
    ),
    .client_hole_in_script_attribute = error_text(
        "a server value in an attribute of a `<script>`",
        "a server value here",
        "a script's type and address decide what runs; the build reads them, so they " ++
            "are written in the literal",
        "write the attribute without `${}`",
    ),
    .client_hole_in_plain_script = error_text(
        "a server value in a script that is not a signals script",
        "a server value here",
        "a script's text is code, or data its reader parses, and the markup encoder " ++
            "writes neither: in a plain script the value runs as code, and in a data " ++
            "script (`application/json`) a quote in it ends the string",
        "send it as a signal's first value, `sig name = ${value(...)};` in a " ++
            "`<script type=\"kissly\">`, or in a `data-` attribute through the markup encoder",
    ),
    .client_hole_unquoted = error_text(
        "a server value in an unquoted attribute value",
        "not in quotes",
        encoder_why,
        "quote the value: `name=\"${...}\"`",
    ),
    .client_hole_in_tag = error_text(
        "a server value inside a tag",
        "a server value {name}",
        encoder_why,
        "write the tag and its attributes in the literal and put the value in a quoted " ++
            "attribute; to choose attributes, choose between whole literals: " ++
            "`${cond ? ` hidden` : \"\"}`",
    ),
    .client_hole_in_comment = error_text(
        "a server value in a comment",
        "a server value {name}",
        "the markup encoder does not escape `-` or letters: text at a comment's start " ++
            "can make the engine's own `<!--k:...-->` marker, or end the comment",
        "leave the value out of the comment",
    ),
    .client_marker_comment = error_text(
        "a comment in the engine's own form",
        "`<!--k:` or `<!--/k`",
        "`<!--k:...-->` and `<!--/k-->` are the markers the build writes for `{{ }}`",
        "write the comment another way",
    ),
    .client_markup_declaration = error_text(
        "a `<!...>`, `<?...>` or `</...>` that is neither a comment, the doctype nor a tag",
        "{name}",
        "a browser reads `<![CDATA[` as a section that runs to `]]>` inside <svg> and " ++
            "<math> and as a comment that ends at the first `>` everywhere else, so what " ++
            "follows it, a server value among it, is markup in one reading and text in " ++
            "the other; the other forms are comments to today's browsers and may be " ++
            "more to the next. The build does not guess which reading a browser takes",
        "in an svg pasted from a file, delete the first line (`<?xml ... ?>`) and every " ++
            "`<![CDATA[` and `]]>` (keep what is between them, with `<` as `&lt;` and " ++
            "`&` as `&amp;`): a browser needs none of them in a page. Elsewhere, write a " ++
            "comment as `<!-- ... -->`, and a `<` that is text as `&lt;`",
    ),
    .client_plaintext = error_text(
        "a <plaintext> element",
        "nothing after it is markup",
        "after <plaintext> a browser reads the rest of the page as text, or as markup " ++
            "inside <svg> and <math>: the build cannot place anything that follows it",
        "show text in a <pre>, with `<` written `&lt;`",
    ),
    .client_raw_text_read_two_ways = error_text(
        "an element whose content is read two ways",
        "the content of <{name}>",
        "a browser reads the content of <style>, <script>, <textarea>, <title>, <xmp>, " ++
            "<iframe>, <noembed>, <noframes> and <noscript> as text in most places and as " ++
            "markup in others (inside <svg> and <math>, in a <select>, a <noscript> read " ++
            "without scripts). The build does not guess where this one stands: its " ++
            "content must be safe read both ways, and read as markup this one holds a " ++
            "handler, a script or a marker, does not end where its text ends, or puts a " ++
            "server value where markup's rules do not allow one",
        "keep handlers, scripts and markers out of it, close every tag, comment and " ++
            "quote in it, put server values in its text or in quoted values, and write a " ++
            "`<` that is text as `&lt;` (in <textarea> and <title>) or leave it out",
    ),
    .client_live_in_noscript = error_text(
        "a handler, `{{ }}`, script or marker inside <noscript>",
        "inside <noscript>",
        "its content shows only where no script runs, and the engine reads it as markup " ++
            "in an arriving page but the browser as text in the document",
        "put the live part outside the <noscript>",
    ),
    .client_framework_attribute = error_text(
        "an attribute in the framework's names",
        "`{name}`",
        "`data-k-` attributes are the markers the build writes, and the engine binds " ++
            "every one it finds; `data-kissly` is the framework's too",
        "name `{name}` another way",
    ),
    .client_script_type_encoded = error_text(
        "a character reference in a script's type",
        "encoded",
        "the browser decodes it (`&#107;issly` is `kissly`); the build takes a signals " ++
            "script by its type as written, and would leave this one in the page unread",
        "write the type as plain text",
    ),
    .client_answer_script = error_text(
        "a script of type kissly-answer",
        "the server's own",
        "the server appends the one answer script of a document",
        "remove it; send `js` and `signals` items from the render",
    ),
    .client_engine_script = error_text(
        "the engine's script element, written by hand",
        "the build's own",
        "the build writes the engine's script element after <head>, with the digest of " ++
            "the engine it built",
        "remove it",
    ),
    .client_failure_element = error_text(
        "a handler or `{{ }}` on the element of id kissly-failure",
        "the failure notice's element",
        "the framework swaps its failure notice into that element",
        "put the handler or `{{ }}` on an element inside or beside it",
    ),
    .client_inline_script = error_text(
        "an inline <script> the page's policy refuses",
        "runs nowhere",
        "this project writes the client's syntax (a handler, a `{{ }}`, a signals " ++
            "script or `js`), so its pages load the engine and are sent with a strict " ++
            "content security policy (no inline script): the browser will not run this " ++
            "and logs an error at every load",
        "move it to a file of `assets/` and load it with `<script src=\"/assets/...\">`, " ++
            "or write it as a signals script, `<script type=\"kissly\">`",
    ),
    .client_sig_in_plain_script = error_text(
        "a `sig` in a plain <script>",
        "not a signals script",
        "the page's policy refuses an inline script; a signals script carries a type the " ++
            "browser does not run, and the build compiles it",
        "write `<script type=\"kissly\">`",
    ),
    .client_script_not_closed = error_text(
        "a signals script is not closed in its literal",
        "ends before `</script>`",
        "the build compiles a signals script from one literal; the rest is glued on " ++
            "with `+` or comes from another function, so the build cannot take the script " ++
            "out of the page",
        "open and close the script in one string or template literal; glue the page " ++
            "around it, not through it",
    ),
    .client_value_outside_sig = error_text(
        "`value(...)` in an attribute",
        "the encoder for a script",
        "`value` writes JSON for a `sig`'s first value: a string's own `\"` ends the " ++
            "attribute, and the rest of it is read as attributes",
        "encode an attribute's value with the markup encoder (`esc`); `value` is for " ++
            "`sig x = ${value(x)};`",
    ),
    .client_srcdoc = error_text(
        "a server value or `{{ }}` in `srcdoc`",
        "{name} in a page of its own",
        "`srcdoc` is a whole page of the same origin: the browser decodes the " ++
            "attribute and reads its text as markup again, so a visitor's text there is " ++
            "tags and scripts the build never read",
        "write `srcdoc` as fixed text, or serve the page from a route and name it in `src`",
    ),
    .client_script_type_not_exact = error_text(
        "a signals script whose type is not exactly `kissly`",
        "not `type=\"kissly\"`",
        "the build takes a signals script by its type as written, lower case and " ++
            "without spaces; this one it would leave in the page, and its signals would " ++
            "not exist",
        "write `<script type=\"kissly\">`",
    ),
    .client_script_comment_open = error_text(
        "`<!--` inside a script",
        "`<!--` in a script's content",
        "after `<!--` a browser reads a script otherwise than the build does: a later " ++
            "`<script` there makes the next `</script>` part of the script's text, so " ++
            "the script goes on past where the build read its end, and the markup after " ++
            "it, a server value's place among it, is read as something else. The build " ++
            "does not follow that reading; it refuses what begins it, in a script of " ++
            "any type, with or without `src`",
        "delete the `<!--` (and its `-->`): no browser needs a script's content hidden " ++
            "in a comment; in a string or in JSON, write the `<` as `\\u003c`",
    ),
    .client_import_leaves_project = error_text(
        "an import of a file that is not the project's own",
        "{name}",
        "the build reads every file the handlers import, and the handlers that run " ++
            "are a copy under `tigerweb/run/` of exactly the files it read; a file " ++
            "outside the project's directory, in `node_modules/` or in `tigerweb/` is " ++
            "not one of them, and the import would fail when the server starts",
        "import it by a package's name (`node_modules` is found from the copy), or keep " ++
            "the file inside the project's directory",
    ),
    .client_import_alias = error_text(
        "an import the build cannot follow",
        "{name}",
        "the build follows each import to the file and reads it, so that every page's " ++
            "code is code it checked; this name is resolved from configuration (a " ++
            "`package.json`'s `imports`, a URL, the file system's root), which the " ++
            "build does not read",
        "import the project's own file by its relative path (`./lib/layout.ts`), and " ++
            "a package by its name",
    ),
    .client_import_not_found = error_text(
        "an import of a file that is not there",
        "no file for `{name}`",
        "the build tried the names the loader tries (the path as written, `x.ts` for " ++
            "`x.js`, `.ts` and `.js` added to a path without one, a directory's " ++
            "`index`) and none is a file",
        "check the path against the file's name; an import is relative to the file " ++
            "it is written in",
    ),
    .client_import_no_grammar = error_text(
        "an import of a file the build does not read",
        "`{name}`",
        "the build reads TypeScript and JavaScript (`.ts`, `.mts`, `.cts`, `.js`, " ++
            "`.mjs`, `.cjs`) and copies what it read to where the handlers run; a " ++
            "`.tsx`, a `.jsx`, a `.json` or any other file it does not read, and code " ++
            "or text from it would reach a page unchecked",
        "write the file as `.ts` (markup is written in template literals, not JSX); " ++
            "data goes in a `.ts` file as `export const`, or is read from the database",
    ),
    .client_import_not_literal = error_text(
        "an `import()` or `require()` of a path worked out when the code runs",
        "not one plain string",
        "the build follows each import to the file and reads it; a path made when the " ++
            "code runs can name a file the build never read",
        "write the path as one string (`await import(\"./report.ts\")`); to choose " ++
            "between files, write one `import()` for each and choose between those",
    ),
    .client_tsconfig_paths = error_text(
        "`paths` or `baseUrl` in a `tsconfig.json`",
        "`{name}` gives imports other meanings",
        "with it the loader finds a project file under a name that reads as a " ++
            "package's (`@lib/layout`), and the build, which follows relative paths " ++
            "only, would never read that file",
        "delete `{name}` and import the project's files by their relative paths",
    ),
};

/// A handler attribute and a `{{ }}`: what each must be to be compiled.
pub const texts_pieces = .{
    .client_attribute_duplicate = error_text(
        "an attribute twice on one tag",
        "`{name}` again",
        "the browser keeps the first and drops the rest; the build would mark both. " ++
            "Across literals too: an attribute in a `${...}` of a tag is on that tag",
        "write `{name}` once; choose between two values inside the one attribute, or " ++
            "between two literals in one `${...}`",
    ),
    .client_handler_unquoted = error_text(
        "a handler's value is not quoted",
        "`{name}` unquoted",
        "the build reads a handler's value from its quotes to its quotes",
        "write `{name}=\"...\"`",
    ),
    .client_handler_not_closed = error_text(
        "a handler is not closed in its literal",
        "`{name}` goes on in another literal",
        "the build compiles a handler from the text of one literal, and this one ends " ++
            "inside the handler's quotes: the browser would hand the engine a text the " ++
            "build never saw",
        "write the whole `{name}` handler in one literal",
    ),
    .client_hole_in_handler = error_text(
        "a server value inside a handler",
        "in `{name}`",
        compiled_once ++ ". In TypeScript a `${` of the client code's own opens such a " ++
            "value in the string",
        server_value_help ++ "; for the client code's own `${` write `\\${`, and use " ++
            "`{name}` with fixed text",
    ),
    .client_hole_in_binding = error_text(
        "a server value inside `{{ }}`",
        "a server value here",
        compiled_once,
        server_value_help,
    ),
    .client_hole_in_script = error_text(
        "a server value inside a signals script's code",
        "a server value here",
        compiled_once ++ ". In TypeScript a backtick or `${` of the client code's own " ++
            "ends the string or opens such a value",
        server_value_help ++ "; for the client code's own write \\` and `\\${`, or build " ++
            "that string with `+`",
    ),
    .client_hole_beside_binding = error_text(
        "a server value beside `{{ }}` in one value",
        "a server value in a bound value",
        engine_whole ++ "; the server's part changes per request and is not in it, so " ++
            "the engine would write over it",
        "make the whole value one `{{ }}` and give it the server's part through a " ++
            "`data-` attribute: `title=\"{{greeting + this.dataset.name}}\" " ++
            "data-name=\"${esc(name)}\"`",
    ),
    .client_binding_not_closed = error_text(
        "`{{` is not closed in its literal",
        "no `}}` after it",
        "the build compiles a `{{ }}` from one literal, and this one has no `}}` after it",
        "close it with `}}` in the same literal",
    ),
    .client_binding_in_tag = error_text(
        "`{{ }}` in a tag, outside an attribute's value",
        "read as an attribute's name",
        "the browser reads it as an attribute's name",
        "put it in a quoted value: `name=\"{{...}}\"`",
    ),
    .client_binding_unquoted = error_text(
        "`{{ }}` in an unquoted value",
        "`{name}` unquoted",
        "the build reads an attribute's value from its quotes to its quotes; unquoted, " ++
            "the browser ends it at the first space",
        "write `{name}=\"{{...}}\"`",
    ),
    .client_binding_quote_ends = error_text(
        "an attribute's quote ends inside `{{ }}`",
        "`{name}` ends here",
        "the browser ends the value at its closing quote, in the middle of the expression",
        "use the other quote inside the expression, or write it as `&quot;`",
    ),
    .client_binding_attribute_not_closed = error_text(
        "a bound value is not closed in its literal",
        "`{name}` goes on in another literal",
        engine_whole ++ ", and this one goes on in another literal",
        "write the whole `{name}` in one literal",
    ),
    .client_binding_in_title = error_text(
        "`{{ }}` in <title>",
        "in <title>",
        "the engine fills the body only, and an arriving page's body only is read",
        "set `document.title` from a handler or a function",
    ),
    .client_binding_breaks_markup = error_text(
        "a `<` inside `{{ }}` starts a tag",
        "a tag starts here",
        "the browser reads `<` followed by a letter, `/` or `!` in text as markup, so " ++
            "the `{{ }}` it hands the engine is cut there",
        "write the comparison with a space after `<`, or as `&lt;`",
    ),
    .client_binding_not_whole = error_text(
        "a property is shown from one `{{ }}` and something more",
        "`{name}` is not one `{{ }}`",
        "the attribute is a property of the element, not text: the engine sets it from " ++
            "one value",
        "write `{name}=\"{{expression}}\"`",
    ),
    .client_binding_not_one_expression = error_text(
        "`{{ }}` holds more than one expression",
        "not one expression",
        "a `{{ }}` is worked out to one value",
        "write one expression; a statement goes in a function of the signals script",
    ),
    .client_character_reference = error_text(
        "a character reference the build does not decode",
        "unknown here",
        "the engine finds a piece by the text the browser decodes; the build decodes " ++
            "`&amp;` `&lt;` `&gt;` `&quot;` `&apos;` `&nbsp;` and numeric references only",
        "write the character itself, or one of those",
    ),
    .client_backslash = error_text(
        "a backslash in client code inside a string",
        "read as an escape",
        "the server's language reads a backslash in a string as an escape and drops it " ++
            "in silence (`\\S` is `S`), so the browser would run other code than the page " ++
            "shows",
        "write the client code without a backslash (`new RegExp` from a `data-` " ++
            "attribute, a character class), or move it to a file of `assets/`",
    ),
    .client_mirror_not_bound = error_text(
        "a control sets a signal from its value and does not show it",
        "sets `{name}`",
        "the control and the signal must have one owner: when the server's page arrives " ++
            "the engine writes the control from the signal, and a control that shows " ++
            "something else can show one value and send another",
        "write `value=\"{{{name}}}\"` on this control (`<textarea>{{{name}}}</textarea>`, " ++
            "or `checked=\"{{{name}}}\"` for `this.checked`)",
    ),
    .client_mirror_unchecked = error_text(
        "a control that sets a signal is not whole in its literal",
        "sets `{name}`",
        "the build checks that a control that sets a signal from its value shows it, and " ++
            "this control goes on in another literal",
        "write the whole control, with `value=\"{{{name}}}\"`, in one literal",
    ),
    .client_binding_reads_no_signal = error_text(
        "a `{{ }}` that reads no signal",
        "no `sig` or script's function is read here",
        "a `{{ }}` is worked out again when a signal it reads changes, and the build " ++
            "replaces it with a marker for the engine: one that reads no signal and no " ++
            "function of a signals script never changes, and braces meant for another " ++
            "program (a mail merge, a template shown as text) would be erased",
        "declare the signal in this file (`sig name = ...;` in a " ++
            "`<script type=\"kissly\">`). A page that is not for a browser (a mail a " ++
            "worker sends) belongs in a file no render imports, which the build does " ++
            "not read as a page. For " ++
            "braces a browser is to show as text, write `&#123;&#123;` and " ++
            "`&#125;&#125;`. Braces another program must find as they are (a mail's " ++
            "merge tag) cannot be written that way: keep them in a string of their own " ++
            "with no tag in it, which the build leaves as it is, and join it to the " ++
            "markup (`${merge}` where `const merge = \"{{first_name}}\"`)",
    ),
    .client_binding_text_moved = error_text(
        "a `{{ }}` in text where a browser keeps no text",
        "a browser moves text out of <{name}>",
        "text is not allowed directly inside this element: the browser moves it " ++
            "elsewhere and leaves the build's markers behind, so the engine would find " ++
            "no text to change",
        "put the `{{ }}` in an element that holds text: a cell (`<td>`), an `<option>`, " ++
            "or after the element",
    ),
    .client_binding_in_template = error_text(
        "a `{{ }}` inside a <template>",
        "in a template's content",
        "a template's content is no part of the page: a browser shows none of it and " ++
            "the engine fills nothing there, so the `{{ }}` would never change, there or " ++
            "in a copy of the content",
        "write the markup where it is shown; to show it only at times, bind `hidden`: " ++
            "`<div hidden=\"{{!open}}\">`",
    ),
    .client_handler_async_returns_false = error_text(
        "`return false` in a handler that awaits",
        "returned after the event is over",
        "a handler that uses `await` is an async function: what it returns is a " ++
            "promise, and by the time it settles the browser has already done the " ++
            "event's default",
        "call `event.preventDefault()` before the first `await`",
    ),
};

/// A signals script: its `sig`s and its names.
pub const texts_scripts = .{
    .client_sig_not_first = error_text(
        "a `sig` after the script's code, or inside it",
        "not in the first values",
        "a script declares its signals, then its code: the build takes the `sig`s out " ++
            "of the page and every signal has its first value before any of the code runs",
        "move the `sig` to the top of the script; use `let` for a function's own variable",
    ),
    .client_sig_not_one_name = error_text(
        "a `sig` declares something other than one name",
        "one name, one value",
        "a signal is a name and a primitive value",
        "write one `sig name = value;` per signal",
    ),
    .client_sig_declared_twice = error_text(
        "a signal is declared twice in one script",
        "`{name}` again",
        "a page has one signal of a name",
        "remove one declaration of `{name}`",
    ),
    .client_sig_without_value = error_text(
        "a signal has no first value",
        "`{name}` has none",
        "a signal starts with a value the page carries",
        "write `sig {name} = value;`",
    ),
    .client_sig_encoder_required = error_text(
        "a signal's first value is a server value not written by the encoder",
        "`{name}` is not `value(...)`",
        "the server's first values travel in the page as a JSON list; only `value()` " ++
            "writes a value as JSON a script element can hold (a `</script>` or a quote " ++
            "in the data would end the element or the string)",
        "write `sig {name} = ${value(...)};`",
    ),
    .client_sig_not_a_value = error_text(
        "a signal's first value is neither a literal nor the server's",
        "`{name}` is worked out",
        "a first value travels in the page as data and no code is run to make it; a " ++
            "signal holds a boolean, a number or a string",
        "write a literal, or the server's value: `sig {name} = ${value(...)};`, and work " ++
            "the rest out in a function",
    ),
    .client_sig_not_json = error_text(
        "a signal's first value is not written as JSON",
        "`{name}` is not JSON",
        "a first value is data, written one way whether it is a literal or the " ++
            "server's: single quotes, a leading `.`, `+`, `_` separators, hex and " ++
            "JavaScript's own escapes are not JSON",
        "write the first value of `{name}` as JSON: `\"text\"`, `12`, `true`",
    ),
    .client_sig_not_finite = error_text(
        "a `sig`'s first value is a number a signal cannot hold",
        "`{name}` would be Infinity",
        "a signal holds a boolean, a finite number or a string; this number is past " ++
            "what JavaScript's numbers hold, and the engine would refuse the page",
        "write a number below 1.8e308, or a string",
    ),
    .client_script_return = error_text(
        "`return` at the top of a signals script",
        "ends the script",
        "a signals script's code is compiled as the body of a function that gives the " ++
            "engine the script's functions at its end: a `return` before it would leave " ++
            "the page without them",
        "write the rest in an `if`, or in a function",
    ),
    .client_sig_reads_signal = error_text(
        "a signal's first value reads a signal",
        "reads `{name}`",
        "a `sig` is a value, set once: not a formula, and not a copy taken once in silence",
        "show the formula with `{{...}}`, or write a function and show `{{f()}}`; " ++
            "`{name}` itself is shown with `{{{name}}}`",
    ),
    .client_name_collides = error_text(
        "a name is a signal and a script's top-level name in one file",
        "`{name}` is both",
        "a name in a file means one thing",
        "rename `{name}` in one of them",
    ),
    .client_script_name_not_function = error_text(
        "a script's variable is read outside its script",
        "`{name}` is no function",
        "handlers and `{{ }}` reach a signals script's functions only; its other " ++
            "top-level names stay inside the script",
        "make `{name}` a `sig`, or read it through a function",
    ),
    .client_signal_redeclared = error_text(
        "a signal is declared again in client code",
        "`{name}` again",
        "a local of a signal's name would make each use mean one or the other, and the " ++
            "build reads each use of the name as the signal",
        "rename the local, such as `{name}Value`",
    ),
    .client_script_syntax = error_text(
        "a signals script does not parse",
        "not JavaScript here",
        "the build reads a signals script as JavaScript",
        "fix the syntax",
    ),
    .client_handler_syntax = error_text(
        "a handler does not parse",
        "in `{name}`",
        "a handler is the body of a function the engine calls with `event`",
        "fix the syntax of `{name}`",
    ),
    .client_binding_syntax = error_text(
        "the expression in `{{ }}` does not parse",
        "not JavaScript here",
        "a `{{ }}` holds one JavaScript expression and ends at the first `}}`",
        "fix the expression (an object literal ending in `}}` needs a space between the " ++
            "braces)",
    ),
    .client_code_too_deep = error_text(
        "client code nests too deep",
        "too deep",
        "the build walks client code to a bounded depth, never in part",
        "move the inner part to a function of its own",
    ),
    .client_literals_too_deep = error_text(
        "templates nest too deep",
        "too deep",
        "the build reads templates inside one another's `${}` to a bounded depth",
        "build the inner part in a function of its own",
    ),
    .client_file_not_parsed = error_text(
        "the build cannot read this file",
        "not read as TypeScript from here",
        "the build finds a file's strings and templates in its syntax tree, never by " ++
            "guessing where one ends, and this file has no whole tree: a syntax error " ++
            "here, or syntax newer than the build's parser (tree-sitter-typescript)",
        "fix what the TypeScript compiler reports here; if it reports nothing, write " ++
            "this statement in older syntax",
    ),
    .client_literals_unreadable = error_text(
        "the build cannot read this literal",
        "this string or template",
        "it has an escape the language refuses (`\\u{110000}`, `\\x4`), so its value " ++
            "is not known to the build",
        "fix the escape; the TypeScript compiler says what is wrong with it",
    ),
};

/// What client code may call and name, and what a page sends.
pub const texts_code = .{
    .client_action_computed = error_text(
        "`action[...]`: the build cannot tell which action this sends",
        "computed",
        "the build checks each action a page calls against the server's",
        "call it by name: `action.save_note(id, data)`",
    ),
    .client_action_unknown = error_text(
        "the server has no action of this name",
        "`{name}` is not an action",
        "a page calls the actions the handlers route; their `[route]` annotations " ++
            "name them",
        "check `{name}` against the handlers' `[route]` annotations",
    ),
    .client_action_in_binding = error_text(
        "an action called inside `{{ }}`",
        "sent at every redraw",
        "a `{{ }}` is worked out again whenever any signal changes",
        "call it from a handler, or a function a handler calls",
    ),
    .client_operation_renamed = error_text(
        "`operation` is now called `action`",
        "the old name of `action`",
        "a page calls the server's actions through `action`; `operation` was its name " ++
            "before, and a page has no global of that name now",
        "write `action.{name}(...)` instead of `operation.{name}(...)`",
    ),
    .client_document_write = error_text(
        "`document.write` in client code",
        "replaces the page",
        "the engine keeps a page's state in its elements and signals; writing the " ++
            "document replaces it",
        "change the page through a signal and `{{ }}`, or an element's properties",
    ),
    .client_document_current_script = error_text(
        "`document.currentScript` in client code",
        "never the page's script",
        "the engine runs a page's compiled code from its own file, so the script that " ++
            "runs is never the page's",
        "give the code what it needs through a `sig` or a `data-` attribute",
    ),
    .client_with = error_text(
        "`with` in client code",
        "names the build cannot read",
        "inside `with` a name may be the object's property or a signal, and the build " ++
            "cannot tell which",
        "name the object: `o.x` for `with (o) x`",
    ),
    .client_same_text_two_ways = related_text(
        "the same text compiled two ways",
        "`{name}` is another kind of name here",
        "here it is another",
        "the engine finds a piece's function by its text: in one file this name is a " ++
            "signal or a script's function, in the other something else, so one text " ++
            "would need two functions",
        "rename `{name}` in one of the two files, or make it the same kind of name in both",
    ),
    .client_signal_sent_by_read = error_text(
        "a read's render sets a signal the browser's code assigns",
        "`{name}` is the browser's",
        "a read's answer arrives again on its own (a live page, a newer read), and it " ++
            "would write over what the visitor's code set",
        "send `{name}` from a write's render, or show the server's value through `{{ }}` " ++
            "of a signal of its own",
    ),
    .client_render_returns_value = error_text(
        "a [render] returns a value",
        "returned, never sent",
        "a render writes its answer on its second parameter, `page`, and returns " ++
            "nothing: the browser applies what it wrote, in the order written, and what " ++
            "it returns would be lost",
        "write it on the page: `page.html(markup)` for markup, `page.set({ ... })` for " ++
            "signals, `page.run(code, { ... })` for code; a list of `html(...)`, " ++
            "`signals(...)` and `js(...)` is those calls, in its order",
    ),
    .client_js_code_not_literal = error_text(
        "the code of `page.run(code, values)` is not written out",
        "not fixed text",
        "the build compiles the code of every `page.run` a render writes; a server " ++
            "value goes in `values`",
        "write the code as one string literal: " ++
            "`page.run(\"location.assign(url)\", { url })`",
    ),
    .client_selector_invalid = error_text(
        "a selector of a placement or a removal is not one a browser reads",
        "{name}",
        "the browser finds the element to place beside, or to remove, with " ++
            "`document.querySelectorAll`, which refuses this selector: the answer would " ++
            "stop at this piece",
        "name one element the page marked: `\"#list\"`, `\".cart > li:last-child\"`, " ++
            "`\"[data-row='7']\"`",
    ),
    .client_js_values_not_object = error_text(
        "the values of `page.run(code, values)` are not an object written in place",
        "not `{ name, ... }`",
        "the build compiles the code with the names of the values as its parameters",
        "write the values in place, with bare names for keys: `{ url }` or `{ url: next }`",
    ),
    .client_js_code_syntax = error_text(
        "the code of `page.run(code, values)` does not parse",
        "not JavaScript here",
        "the build compiles the code as the body of a function of the values",
        "fix the syntax",
    ),
    .client_js_code_two_ways = related_text(
        "the same code of `page.run` with other values",
        "other names here",
        "first with these",
        "the engine finds a code's function by its text, and its values' names are its " ++
            "parameters",
        "give both the same names, or write the two codes apart",
    ),
    .client_code_refused_by_browser = error_text(
        "client code a browser refuses to load",
        "{name}",
        "the client file is one JavaScript file, and a browser that finds one error " ++
            "of syntax in it runs none of it: no page would have a handler, a signal or " ++
            "a `{{ }}`. The build reads client code with a parser that lets many such errors " ++
            "through (a name declared twice, `await` outside an async function, an octal " ++
            "literal), so it gives the whole file to node's, which is a browser's",
        "fix the code here; the words are the JavaScript parser's own",
    ),
};
