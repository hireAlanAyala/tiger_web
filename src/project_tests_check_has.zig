//! Project tests: the elements a test of `kissly check` looks for
//! (`check_has.zig`, `check_pages_has.zig`), end to end, on a project as
//! `kissly new` writes it, with a page of elements that change when its
//! button is pressed, and the scaffold's list on a live page. A line
//! with a selector is asked of a page a person has open, of a live page
//! after the server told it, and of the answer to a request nobody has
//! open; each way it fails is shown with what was found instead, and a
//! selector that is none is refused before any test runs.
//!
//! A second page holds what a selector could be fooled by (`odd_page`):
//! values with a quote, a backslash, a space, a dot and a digit first,
//! ids in capital letters, the head, the choices of a list, a seen child
//! of what is not seen, a form whose fields are named as its properties,
//! a `<template>`. The same lines are asked of it as an answer and as an
//! open page. An action answers with three pieces (`pieces_action`). And
//! a question the pages' program does not answer, for each of its three
//! causes, fails its test and not the run.
//!
//! In a file of its own, imported by `project_tests.zig`: it uses its
//! helpers, and so is in its binary.

const std = @import("std");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const project_tests_check = @import("project_tests_check.zig");
const project_tests_check_pages = @import("project_tests_check_pages.zig");
const Shell = @import("shell.zig");

const Failing = project_tests_check.Failing;

/// Where `check` puts what runs a page (`check_pages_install.zig`).
const pages_path = "framework/pages";

test "scaffolded project: check looks for the elements of a page" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_new(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try shell.env.put("KISSLY_ZIG", project_tests.zig_exe);
    try shell.env.put("KISSLY_CACHE", try project_tests.toolchain_cache(shell));
    try dir.makeDir("tests");
    try dir.writeFile(.{ .sub_path = "src/has.ts", .data = has_page });
    const watch_page = project_tests_check_pages.watch_page;
    try dir.writeFile(.{ .sub_path = "src/watch.ts", .data = watch_page });
    try dir.writeFile(.{ .sub_path = "src/odd.ts", .data = odd_page });
    try dir.writeFile(.{ .sub_path = "src/pieces.ts", .data = pieces_action });

    // A test that opens no page and looks for an element is given what
    // answers it, as one that opens a page is: the same program reads
    // the answers of its requests.
    try dir.writeFile(.{ .sub_path = "tests/asked.test", .data = asked_test });
    try std.testing.expectError(error.FileNotFound, dir.access(pages_path, .{}));
    const asked = [_][]const u8{"tests/asked.test"};
    try project_tests_check.check_tests_expect(shell, project, &asked, 0, .{
        .stdout = "1 test passed, 3 steps\n",
        .stderr = "working: installing what runs a page under `check` (jsdom, 23 MB, once)",
    });
    try dir.access(pages_path ++ "/node_modules/jsdom/package.json", .{});

    // An open page, before a press and after it; a live page; and the
    // answers of requests, together and the same twice.
    try dir.writeFile(.{ .sub_path = "tests/has.test", .data = has_test });
    try dir.writeFile(.{ .sub_path = "tests/live.test", .data = live_test });
    try dir.writeFile(.{ .sub_path = "tests/odd.test", .data = odd_test });
    const passing = [_][]const u8{
        "tests/asked.test", "tests/has.test", "tests/live.test", "tests/odd.test",
    };
    for (0..2) |_| {
        try project_tests_check.check_tests_expect(shell, project, &passing, 0, .{
            .stdout = "4 tests passed, 22 steps\n",
        });
    }

    // What is no selector is refused before any test runs, in a test and
    // in a list of steps a test plays; the tests beside them run. So is
    // what no page answers, when its line is read.
    try dir.writeFile(.{ .sub_path = "tests/wrong.test", .data = wrong_test });
    try dir.writeFile(.{ .sub_path = "tests/read.test", .data = read_test });
    try dir.writeFile(.{ .sub_path = "tests/look.steps", .data = look_steps });
    try dir.writeFile(.{ .sub_path = "tests/plays.test", .data = plays_test });
    for (refused) |said| {
        try project_tests_check.check_tests_expect(shell, project, &.{}, 2, .{
            .stdout = "3 of 7 tests refused, 4 passed\n",
            .stderr = said,
        });
    }
    // A `hides` of an element no test shows is one: misspelt, it would
    // pass whatever the page has.
    try dir.writeFile(.{ .sub_path = "tests/wrong.test", .data = unshown_test });
    try dir.deleteFile("tests/plays.test");
    try dir.deleteFile("tests/read.test");
    try dir.deleteFile("tests/look.steps");
    try project_tests_check.check_tests_expect(shell, project, &.{}, 2, .{
        .stdout = "1 of 5 tests refused, 4 passed\n",
        .stderr = unshown,
    });

    for ([_][]const u8{ "wrong", "asked", "live", "odd" }) |name| {
        try dir.deleteFile(try shell.fmt("tests/{s}.test", .{name}));
    }
    // A question the pages' program does not answer is its step's
    // failure, said once, and the test after it is played: the program
    // ended, the page too deep, the selector too slow.
    const unanswering = [_][]const u8{ "dead", "deep", "slow" };
    try dir.writeFile(.{ .sub_path = "tests/dead.test", .data = dead_test });
    try dir.writeFile(.{ .sub_path = "tests/deep.test", .data = deep_test });
    try dir.writeFile(.{ .sub_path = "tests/slow.test", .data = slow_test });
    try project_tests_check.check_tests_expect(shell, project, &.{
        "tests/dead.test", "tests/deep.test", "tests/slow.test", "tests/has.test",
    }, 1, .{ .stdout = unanswered });
    for (unanswering) |name| {
        try dir.deleteFile(try shell.fmt("tests/{s}.test", .{name}));
    }
    try project_tests_check.tests_failing(shell, project, dir, &failing);
}

const has_test =
    \\test: a page's elements, before a press and after it
    \\
    \\ann opens /has
    \\    -> has ok
    \\    shows #status "Status: open"
    \\    shows button "Pay"
    \\    shows #cancel
    \\    shows 2 #rooms li
    \\    shows #email[aria-invalid="false"]
    \\    hides #pay:disabled
    \\    hides #receipt
    \\    hides #status "paid"
    \\ann clicks "Pay"
    \\    -> nothing
    \\    shows button:disabled "Pay"
    \\    shows #pay:disabled
    \\    shows #status "Status: paid"
    \\    shows #receipt
    \\    shows a[href="/receipt/7"] "Receipt"
    \\    shows #email[aria-invalid="true"]
    \\    hides #cancel
    \\    shows 1 button
    \\    shows "Status: paid"
;

const asked_test =
    \\test: the elements of answers nobody has open
    \\
    \\bob GET /
    \\    -> list_items ok
    \\    shows #empty "No items yet."
    \\ann POST /items/$lamp {"name": "Lamp"}
    \\    -> create_item ok
    \\    shows #items li "Lamp"
    \\    shows #item-$lamp "Lamp"
    \\    hides #empty
    \\ann GET /
    \\    -> list_items ok
    \\    shows body #item-$lamp "Lamp"
    \\    shows 1 #items > li
    \\    shows title "Items"
    \\    hides #empty
;

const live_test =
    \\test: the elements of a live page, before the server tells it and after
    \\
    \\bob opens /watch
    \\    -> watch ok
    \\    shows #empty "No items yet."
    \\    shows 1 #items li
    \\ann POST /items/$lamp {"name": "Lamp"}
    \\    -> create_item ok
    \\bob sees
    \\    shows 1 #items li
    \\    shows #item-$lamp "Lamp"
    \\    hides #empty
;

const wrong_test =
    \\test: selectors that are none
    \\
    \\ann POST /items/$lamp {"name": "Lamp"}
    \\    -> create_item ok
    \\    shows #$lamp
    \\    shows li:
    \\    shows [id="$lamp"]
    \\    shows #a > > b
;

/// One step for each: a file's refusals are one for a step.
const read_test =
    \\test: lines that no page answers
    \\
    \\ann GET /
    \\    -> list_items ok
    \\    shows #late[hidden]
    \\ann GET /
    \\    -> list_items ok
    \\    shows li:nth-child($lamp)
    \\ann GET /
    \\    -> list_items ok
    \\    shows Lamp
    \\ann GET /
    \\    -> list_items ok
    \\    hides Order cancelled
;

const look_steps =
    \\steps: a look
    \\
    \\they GET /
    \\    -> list_items ok
    \\    shows #items li:
    \\
;

const plays_test =
    \\test: a list of steps with a selector that is none
    \\
    \\ann plays look
    \\
;

const unshown_test =
    \\test: an element looked for that no test shows
    \\
    \\ann opens /has
    \\    -> has ok
    \\    hides #cancle
    \\    hides #rooms li "Green"
    \\
;

/// What the run says of each selector that is none, the caret under the
/// part read as the selector.
const refused = [_][]const u8{
    \\error[page_selector_refused]: a selector is not one a test's page answers
    \\ --> tests/look.steps:5:11
    \\  |
    \\4 |     -> list_items ok
    \\5 |     shows #items li:
    \\  |           ^^^^^^^^^^ not a selector
    \\
    ,
    "tests/look.steps: not run, as this test plays it: tests/plays.test\n",
    \\ --> tests/wrong.test:6:11
    \\  |
    \\5 |     shows #$lamp
    \\6 |     shows li:
    \\  |           ^^^ not a selector
    \\
    ,
    \\ --> tests/wrong.test:8:11
    \\  |
    \\7 |     shows [id="$lamp"]
    \\8 |     shows #a > > b
    \\  |           ^^^^^^^^ not a selector
    \\
    ,
    \\error[page_selector_refused]: a selector is not one a test's page answers
    \\ --> tests/read.test:5:16
    \\  |
    \\4 |     -> list_items ok
    \\5 |     shows #late[hidden]
    \\  |                ^^^^^^^^ what is hidden never matches
    \\
    ,
    "That it is not seen is `hides` and the selector without `[hidden]`: `hides #cancel`\n",
    \\ --> tests/read.test:8:24
    \\  |
    \\7 |     -> list_items ok
    \\8 |     shows li:nth-child($lamp)
    \\  |                        ^^^^^ a `$name` where a selector takes no value
    \\
    ,
    "`#order-$order`, `.row-$n`, `a[href=\"/orders/$order\"]`\n",
    \\error[page_text_form]: a page's text is not in quotes
    \\  --> tests/read.test:11:11
    \\   |
    \\10 |     -> list_items ok
    \\11 |     shows Lamp
    \\   |           ^^^^ not one quoted text
    \\
    ,
    \\  --> tests/read.test:14:11
    \\   |
    \\13 |     -> list_items ok
    \\14 |     hides Order cancelled
    \\   |           ^^^^^^^^^^^^^^^ not one quoted text
    \\   |
    \\   = why: the quotes say where the text ends, spaces included
    \\   = help: write the text the page holds in double quotes: `shows "Order not found"`
    \\
    ,
};

const unshown =
    \\error[hides_unmatched]: a `hides` looks for an element no test shows
    \\ --> tests/wrong.test:5:11
    \\  |
    \\4 |     -> has ok
    \\5 |     hides #cancle
    \\  |           ^^^^^^^ no test shows this element
    \\
;

const has_page =
    \\import type { RouteRequest, RouteResult, HandleContext } from "kissly";
    \\import type { RenderContext, Page } from "kissly";
    \\
    \\// [route] .has
    \\// match GET /has
    \\export function route(_req: RouteRequest): RouteResult | null {
    \\  return {};
    \\}
    \\
    \\// [prefetch] .has
    \\export function prefetch() {
    \\  return {};
    \\}
    \\
    \\// [handle] .has
    \\export function handle(_ctx: HandleContext): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .has
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.html(`<!DOCTYPE html>
    \\<html lang="en">
    \\<head><meta charset="utf-8"><title>Booking</title></head>
    \\<body>
    \\<script type="kissly">
    \\sig status = "open";
    \\function pay() {
    \\  status = "paid";
    \\  document.getElementById("pay").disabled = true;
    \\  document.getElementById("cancel").remove();
    \\  document.getElementById("receipt").hidden = false;
    \\  document.getElementById("email").setAttribute("aria-invalid", "true");
    \\}
    \\</script>
    \\<p id="status">Status: {{status}}</p>
    \\<button id="pay" class="primary" onclick="pay()">Pay</button>
    \\<button id="cancel">Cancel</button>
    \\<a id="receipt" href="/receipt/7" hidden>Receipt</a>
    \\<input id="email" aria-label="Email" aria-invalid="false">
    \\<ul id="rooms"><li>Red</li><li>Blue</li><li hidden>Green</li></ul>
    \\</body>
    \\</html>`, {});
    \\}
;

const odd_page =
    \\import type { RouteRequest, RouteResult, HandleContext } from "kissly";
    \\import type { PrefetchContext, PrefetchDb, RenderContext, Page } from "kissly";
    \\
    \\// [route] .odd
    \\// match GET /odd/:kind
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  return { data: { kind: req.params.kind } };
    \\}
    \\
    \\// [prefetch] .odd
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  return { items: db.queryAll("SELECT id, name FROM items ORDER BY created_at, id LIMIT 9", []) };
    \\}
    \\
    \\// [handle] .odd
    \\export function handle(_ctx: HandleContext): string {
    \\  return "ok";
    \\}
    \\
    \\const esc = (text: string) =>
    \\  text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/"/g, "&quot;");
    \\
    \\function body(kind: string, items: { id: string; name: string }[]): string {
    \\  if (kind === "slow") return "<div>".repeat(500) + "x" + "</div>".repeat(500);
    \\  if (kind === "deep") return "<div>".repeat(5000) + "<i>x</i>" + "</div>".repeat(5000);
    \\  if (kind === "dead") return `<script type="kissly">
    \\function arm() {
    \\  Document.prototype.querySelectorAll = function () {
    \\    fetch.constructor("return process")().exit(3);
    \\  };
    \\}
    \\</script>
    \\<button onclick="arm()">Arm</button><p id="a">a</p>`;
    \\  const rows = items.map((item) => {
    \\    const name = esc(item.name);
    \\    return `<b id="${name}" title="${name}">${name}</b>` +
    \\      `<u class="tag-${name}" data-n="${name}">u</u><i id="${item.id}">i</i>`;
    \\  });
    \\  return `<script type="kissly">sig n = 0;</script>
    \\<p id="Cancel">Upper</p>
    \\<select id="size" aria-label="Size">
    \\<option>Small</option><option value="l">Large</option>
    \\</select>
    \\<div id="veil" style="visibility:hidden">
    \\<b id="seen" style="visibility:visible">Seen</b><i>Unseen</i>
    \\</div>
    \\<form id="f">
    \\<input name="children" value="2" aria-label="Children">
    \\<input name="parentNode" value="7" aria-label="Parent">
    \\</form>
    \\<div id="box">
    \\<template><p class="m">Mould</p></template>
    \\<p class="m" hidden>Late</p><p class="m">Cast</p>
    \\</div>
    \\<button id="go" onclick="n = n + 1">Go</button><p id="n">{{n}}</p>
    \\${rows.join("\n")}`;
    \\}
    \\
    \\// [render] .odd
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  page.html(`<!DOCTYPE html>
    \\<html lang="en" class="dark">
    \\<head>
    \\<meta charset="utf-8"><meta name="robots" content="noindex"><title>Three orders</title>
    \\</head>
    \\<body>
    \\${body(ctx.data.kind, ctx.prefetched.items)}
    \\</body>
    \\</html>`, {});
    \\}
    \\
;

const pieces_action =
    \\import type { RouteRequest, RouteResult, HandleContext, RenderContext, Page } from "kissly";
    \\
    \\// [route] .pieces
    \\// match POST /pieces
    \\export function route(_req: RouteRequest): RouteResult | null {
    \\  return {};
    \\}
    \\
    \\// [prefetch] .pieces
    \\export function prefetch() {
    \\  return {};
    \\}
    \\
    \\// [handle] .pieces
    \\export function handle(_ctx: HandleContext): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .pieces
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.html(`<li id="one">One</li>`, { append: "#items" });
    \\  page.html(`<div id="box"><template><p class="m">Mould</p></template>` +
    \\    `<p class="m" hidden>Late</p><p class="m">Cast</p></div>`, {});
    \\  page.html(`<button id="Cancel">Cancel</button>`, {});
    \\}
    \\
;

const odd_test =
    \\test: values in selectors, and one rule of what matches, asked two ways
    \\
    \\ann POST /items/$a {"name": "x\"],[y=\""}
    \\    -> create_item ok
    \\let quote = SELECT name FROM items WHERE id = $a
    \\ann POST /items/$b {"name": "C:\\new"}
    \\    -> create_item ok
    \\let path = SELECT name FROM items WHERE id = $b
    \\ann POST /items/$c {"name": "Blue Room"}
    \\    -> create_item ok
    \\let room = SELECT name FROM items WHERE id = $c
    \\ann POST /items/$d {"name": "v1.a"}
    \\    -> create_item ok
    \\let dotted = SELECT name FROM items WHERE id = $d
    \\ann POST /items/$e {"name": "0day"}
    \\    -> create_item ok
    \\let digit = SELECT name FROM items WHERE id = $e
    \\ann GET /odd/page
    \\    -> odd ok
    \\    shows [title="$quote"] "x"
    \\    shows b[title='$path']
    \\    shows #$room "Blue Room"
    \\    shows .tag-$dotted
    \\    shows [data-n=$dotted]
    \\    shows #$digit "0day"
    \\    shows 5 #$a, #$b, #$c, #$d, #$e
    \\    shows html.dark
    \\    shows title "Three orders"
    \\    shows meta[name="robots"]
    \\    shows 2 #size option
    \\    shows #size option[value="l"] "Large"
    \\    shows #Cancel "Upper"
    \\    shows #seen "Seen"
    \\    shows 1 #veil *
    \\    shows #f "2"
    \\    shows 2 #f input
    \\    shows 1 #box .m
    \\    shows #box .m "Cast"
    \\ann opens /odd/page
    \\    -> odd ok
    \\    shows [title="$quote"] "x"
    \\    shows b[title='$path']
    \\    shows #$room "Blue Room"
    \\    shows .tag-$dotted
    \\    shows [data-n=$dotted]
    \\    shows #$digit "0day"
    \\    shows 5 #$a, #$b, #$c, #$d, #$e
    \\    shows html.dark
    \\    shows title "Three orders"
    \\    shows meta[name="robots"]
    \\    shows 2 #size option
    \\    shows #size option[value="l"] "Large"
    \\    shows #Cancel "Upper"
    \\    shows #seen "Seen"
    \\    shows 1 #veil *
    \\    shows #f "2"
    \\    shows 2 #f input
    \\    shows 1 #box .m
    \\    shows #box .m "Cast"
    \\ann clicks "Go"
    \\    -> nothing
    \\    shows #go:focus
    \\    shows #n "1"
    \\ann POST /pieces
    \\    -> pieces ok
    \\    shows #one "One"
    \\    shows li "One"
    \\    shows #Cancel "Cancel"
    \\    shows 1 .m
    \\    shows .m "Cast"
    \\    shows #box p "Cast"
    \\
;

const dead_test =
    \\test: a page that ends the program when it is asked
    \\
    \\ann opens /odd/dead
    \\    -> odd ok
    \\ann clicks "Arm"
    \\    -> nothing
    \\    shows "Arm"
    \\    shows #a
    \\    shows #b
    \\
    \\
;

const deep_test =
    \\test: a page nested too deep
    \\
    \\ann GET /odd/deep
    \\    -> odd ok
    \\    shows i "x"
    \\    shows body "x"
    \\    shows i
    \\
    \\
;

const slow_test =
    \\test: a selector that takes too long
    \\
    \\ann GET /odd/slow
    \\    -> odd ok
    \\    shows div:has(div div div div div div i)
    \\    shows div
    \\
    \\
;

const unanswered =
    \\failed: a page that ends the program when it is asked
    \\ --> tests/dead.test:8:11
    \\  |
    \\5 | ann clicks "Arm"
    \\6 |     -> nothing
    \\7 |     shows "Arm"
    \\8 |     shows #a
    \\  |           ^^ the program that runs the pages ended as it looked for this
    \\  |
    \\  = note: what it said as it ended, if anything, is above. The next test starts it anew
    \\
    \\failed: a page nested too deep
    \\ --> tests/deep.test:6:11
    \\  |
    \\3 | ann GET /odd/deep
    \\4 |     -> odd ok
    \\5 |     shows i "x"
    \\6 |     shows body "x"
    \\  |           ^^^^ the page is nested too deep to look for an element in it
    \\  |
    \\  = note: it is thousands of elements deep, one inside the other: more than a selector is followed
    \\
    \\failed: a selector that takes too long
    \\ --> tests/slow.test:5:11
    \\  |
    \\3 | ann GET /odd/slow
    \\4 |     -> odd ok
    \\5 |     shows div:has(div div div div div div i)
    \\  |           ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ the page did not answer this selector in 30 seconds
    \\  |
    \\  = note: it looks through everything inside everything on a deep page: name the element by its `id`
    \\
    \\3 of 4 tests failed
    \\
;

/// Each way a line that looks for an element fails, with what was found
/// instead. The first is of a request: the call its failure names is run
/// again by `tests_failing`.
const failing = [_]Failing{
    .{
        .written =
        \\test: an element of a request's answer
        \\
        \\ann POST /items/$lamp {"name": "Lamp"}
        \\    -> create_item ok
        \\    shows #item-$lamp "Lamp"
        \\    shows 1 li
        \\    shows #items li "Shade"
        \\
        ,
        .shown =
        \\failed: an element of a request's answer
        \\ --> {file}:7:21
        \\  |
        \\3 | ann POST /items/$lamp {"name": "Lamp"}
        \\4 |     -> create_item ok
        \\5 |     shows #item-$lamp "Lamp"
        \\6 |     shows 1 li
        \\7 |     shows #items li "Shade"
        \\  |                     ^^^^^^^ the element that matches does not say it
        \\  |
        \\  = note: it says: Lamp
        \\  = page:
        \\      Lamp
        \\      { name : , message : Added Lamp. }
        \\  = this step wrote:
        \\      INSERT OR IGNORE INTO items (id, name, created_at) VALUES ($lamp, 'Lamp', 1767225600000)
        \\
        ,
    },
    .{
        .written =
        \\test: an element that is there, in another state
        \\
        \\ann opens /has
        \\    -> has ok
        \\    shows button:disabled "Pay"
        \\
        ,
        .shown =
        \\failed: an element that is there, in another state
        \\ --> {file}:5:11
        \\  |
        \\3 | ann opens /has
        \\4 |     -> has ok
        \\5 |     shows button:disabled "Pay"
        \\  |           ^^^^^^^^^^^^^^^ no element of the page matches
        \\  |
        \\  = note: without `:disabled` it matches <button id="pay" class="primary">Pay</button>
        \\  = page:
        \\      Status: open
        \\      Pay
        \\      Cancel
        \\      Email
        \\      Red
        \\      Blue
        \\
        ,
    },
    .{
        .written =
        \\test: fewer elements than the number says
        \\
        \\ann opens /has
        \\    -> has ok
        \\    shows 3 #rooms li
        \\
        ,
        .shown =
        \\failed: fewer elements than the number says
        \\ --> {file}:5:11
        \\  |
        \\3 | ann opens /has
        \\4 |     -> has ok
        \\5 |     shows 3 #rooms li
        \\  |           ^ there are 2
        \\  |
        \\  = page:
        \\      Status: open
        \\      Pay
        \\      Cancel
        \\      Email
        \\      Red
        \\      Blue
        \\
        ,
    },
    .{
        .written =
        \\test: more elements than the number says
        \\
        \\ann opens /has
        \\    -> has ok
        \\    shows 1 #rooms li
        \\
        ,
        .shown =
        \\failed: more elements than the number says
        \\ --> {file}:5:11
        \\  |
        \\3 | ann opens /has
        \\4 |     -> has ok
        \\5 |     shows 1 #rooms li
        \\  |           ^ there are 2
        \\  |
        \\  = page:
        \\      Status: open
        \\      Pay
        \\      Cancel
        \\      Email
        \\      Red
        \\      Blue
        \\
        ,
    },
    .{
        .written =
        \\test: an element that should be gone
        \\
        \\ann opens /has
        \\    -> has ok
        \\    hides #cancel
        \\
        ,
        .shown =
        \\failed: an element that should be gone
        \\ --> {file}:5:11
        \\  |
        \\3 | ann opens /has
        \\4 |     -> has ok
        \\5 |     hides #cancel
        \\  |           ^^^^^^^ the page has it
        \\  |
        \\  = note: <button id="cancel">Cancel</button>
        \\  = page:
        \\      Status: open
        \\      Pay
        \\      Cancel
        \\      Email
        \\      Red
        \\      Blue
        \\
        ,
    },
    .{
        .written =
        \\test: an element that says something else
        \\
        \\ann opens /has
        \\    -> has ok
        \\    shows #status "Status: paid"
        \\
        ,
        .shown =
        \\failed: an element that says something else
        \\ --> {file}:5:19
        \\  |
        \\3 | ann opens /has
        \\4 |     -> has ok
        \\5 |     shows #status "Status: paid"
        \\  |                   ^^^^^^^^^^^^^^ the element that matches does not say it
        \\  |
        \\  = note: it says: Status: open
        \\  = page:
        \\      Status: open
        \\      Pay
        \\      Cancel
        \\      Email
        \\      Red
        \\      Blue
        \\
        ,
    },
    .{
        .written =
        \\test: several elements, none of which says it
        \\
        \\ann opens /has
        \\    -> has ok
        \\    shows #rooms li "Green"
        \\
        ,
        .shown =
        \\failed: several elements, none of which says it
        \\ --> {file}:5:21
        \\  |
        \\3 | ann opens /has
        \\4 |     -> has ok
        \\5 |     shows #rooms li "Green"
        \\  |                     ^^^^^^^ none of the 2 elements that match says it
        \\  |
        \\  = note:
        \\      they say:
        \\      Red
        \\      Blue
        \\  = page:
        \\      Status: open
        \\      Pay
        \\      Cancel
        \\      Email
        \\      Red
        \\      Blue
        \\
        ,
    },
    .{
        .written =
        \\test: a number of elements that say it
        \\
        \\ann opens /has
        \\    -> has ok
        \\    shows 2 #rooms li "Red"
        \\
        ,
        .shown =
        \\failed: a number of elements that say it
        \\ --> {file}:5:11
        \\  |
        \\3 | ann opens /has
        \\4 |     -> has ok
        \\5 |     shows 2 #rooms li "Red"
        \\  |           ^ 1 of the 2 that match say it
        \\  |
        \\  = page:
        \\      Status: open
        \\      Pay
        \\      Cancel
        \\      Email
        \\      Red
        \\      Blue
        \\
        ,
    },
    .{
        .written =
        \\test: an element that should not say it
        \\
        \\ann opens /has
        \\    -> has ok
        \\    hides #status "open"
        \\
        ,
        .shown =
        \\failed: an element that should not say it
        \\ --> {file}:5:19
        \\  |
        \\3 | ann opens /has
        \\4 |     -> has ok
        \\5 |     hides #status "open"
        \\  |                   ^^^^^^ an element that matches says it
        \\  |
        \\  = note: <p id="status">Status: open</p>
        \\  = page:
        \\      Status: open
        \\      Pay
        \\      Cancel
        \\      Email
        \\      Red
        \\      Blue
        \\
        ,
    },
    .{
        .written =
        \\test: an element the page has and does not show
        \\
        \\ann opens /has
        \\    -> has ok
        \\    shows #rooms li:nth-child(3)
        \\
        ,
        .shown =
        \\failed: an element the page has and does not show
        \\ --> {file}:5:11
        \\  |
        \\3 | ann opens /has
        \\4 |     -> has ok
        \\5 |     shows #rooms li:nth-child(3)
        \\  |           ^^^^^^^^^^^^^^^^^^^^^^ the element that matches is hidden
        \\  |
        \\  = note: <li hidden>Green</li>
        \\  = page:
        \\      Status: open
        \\      Pay
        \\      Cancel
        \\      Email
        \\      Red
        \\      Blue
        \\
        ,
    },
    .{
        .written =
        \\test: an update asked of the page around it
        \\
        \\ann POST /pieces
        \\    -> pieces ok
        \\    shows body #box
        \\
        ,
        .shown =
        \\failed: an update asked of the page around it
        \\ --> {file}:5:11
        \\  |
        \\3 | ann POST /pieces
        \\4 |     -> pieces ok
        \\5 |     shows body #box
        \\  |           ^^^^^^^^^ an update does not say what is around an element
        \\  |
        \\  = note: its 3 pieces are each asked alone, with nothing around them. Open the page to ask of it
        \\  = page:
        \\      One
        \\      Late
        \\      Cast
        \\      Cancel
        \\
        ,
    },
    .{
        .written =
        \\test: an update asked to deny what is around an element
        \\
        \\ann GET /
        \\    -> list_items ok
        \\    shows #items li
        \\ann POST /pieces
        \\    -> pieces ok
        \\    shows li "One"
        \\    hides #items li
        \\
        ,
        .shown =
        \\failed: an update asked to deny what is around an element
        \\ --> {file}:9:11
        \\  |
        \\6 | ann POST /pieces
        \\7 |     -> pieces ok
        \\8 |     shows li "One"
        \\9 |     hides #items li
        \\  |           ^^^^^^^^^ an update does not say what is around an element
        \\  |
        \\  = note: its 3 pieces are each asked alone, with nothing around them. Open the page to ask of it
        \\  = page:
        \\      One
        \\      Late
        \\      Cast
        \\      Cancel
        \\
        ,
    },
    .{
        .written =
        \\test: an update asked to count what is around an element
        \\
        \\ann POST /pieces
        \\    -> pieces ok
        \\    shows #box p "Cast"
        \\    shows 1 #box p
        \\
        ,
        .shown =
        \\failed: an update asked to count what is around an element
        \\ --> {file}:6:13
        \\  |
        \\3 | ann POST /pieces
        \\4 |     -> pieces ok
        \\5 |     shows #box p "Cast"
        \\6 |     shows 1 #box p
        \\  |             ^^^^^^ an update does not say what is around an element
        \\  |
        \\  = note: its 3 pieces are each asked alone, with nothing around them. Open the page to ask of it
        \\  = page:
        \\      One
        \\      Late
        \\      Cast
        \\      Cancel
        \\
        ,
    },
    .{
        .written =
        \\test: an id in other letters, in an update
        \\
        \\ann POST /pieces
        \\    -> pieces ok
        \\    shows #cancel "Cancel"
        \\
        ,
        .shown =
        \\failed: an id in other letters, in an update
        \\ --> {file}:5:11
        \\  |
        \\3 | ann POST /pieces
        \\4 |     -> pieces ok
        \\5 |     shows #cancel "Cancel"
        \\  |           ^^^^^^^ no element of the page matches
        \\  |
        \\  = note: the answer is an update: its 3 pieces are each asked alone. Open the page to ask of it
        \\  = page:
        \\      One
        \\      Late
        \\      Cast
        \\      Cancel
        \\
        ,
    },
    .{
        .written =
        \\test: a value with a quote in it
        \\
        \\ann POST /items/$a {"name": "x\"],[y=\""}
        \\    -> create_item ok
        \\let quote = SELECT name FROM items WHERE id = $a
        \\ann POST /items/$b {"name": "Blue Room"}
        \\    -> create_item ok
        \\let room = SELECT name FROM items WHERE id = $b
        \\ann GET /odd/page
        \\    -> odd ok
        \\    shows [title="$room"]
        \\    hides [title="$quote"]
        \\
        ,
        .shown =
        \\failed: a value with a quote in it
        \\  --> {file}:12:11
        \\   |
        \\ 9 | ann GET /odd/page
        \\10 |     -> odd ok
        \\11 |     shows [title="$room"]
        \\12 |     hides [title="$quote"]
        \\   |           ^^^^^^^^^^^^^^^^ the page has it
        \\   |
        \\   = note: <b id="x"],[y="" title="x"],[y="">x"],[y="</b>
        \\   = page:
        \\       Three orders
        \\       Upper
        \\       Size
        \\       Small
        \\       Large
        \\       SeenUnseen
        \\       2
        \\       Children
        \\       7
        \\       Parent
        \\       Late
        \\       Cast
        \\       (6 more lines)
        \\
        ,
    },
    .{
        .written =
        \\test: a value with a space in it
        \\
        \\ann POST /items/$a {"name": "one"}
        \\    -> create_item ok
        \\let one = SELECT name FROM items WHERE id = $a
        \\ann POST /items/$b {"name": "Blue Room"}
        \\    -> create_item ok
        \\let room = SELECT name FROM items WHERE id = $b
        \\ann opens /odd/page
        \\    -> odd ok
        \\    shows #$one
        \\    hides #$room
        \\
        ,
        .shown =
        \\failed: a value with a space in it
        \\  --> {file}:12:11
        \\   |
        \\ 9 | ann opens /odd/page
        \\10 |     -> odd ok
        \\11 |     shows #$one
        \\12 |     hides #$room
        \\   |           ^^^^^^ the page has it
        \\   |
        \\   = note: <b id="Blue Room" title="Blue Room">Blue Room</b>
        \\   = page:
        \\       Upper
        \\       Size
        \\       Small
        \\       Seen
        \\       2
        \\       Children
        \\       7
        \\       Parent
        \\       Cast
        \\       Go
        \\       0
        \\       one
        \\       (3 more lines)
        \\
        ,
    },
    .{
        .written =
        \\test: the page's own element, and a choice of a list
        \\
        \\ann GET /odd/page
        \\    -> odd ok
        \\    shows html.dark
        \\    shows #size option[value="l"]
        \\ann opens /odd/page
        \\    -> odd ok
        \\    hides #size option[value="l"]
        \\
        ,
        .shown =
        \\failed: the page's own element, and a choice of a list
        \\ --> {file}:9:11
        \\  |
        \\7 | ann opens /odd/page
        \\8 |     -> odd ok
        \\9 |     hides #size option[value="l"]
        \\  |           ^^^^^^^^^^^^^^^^^^^^^^^ the page has it
        \\  |
        \\  = note: <option value="l">Large</option>
        \\  = page:
        \\      Upper
        \\      Size
        \\      Small
        \\      Seen
        \\      2
        \\      Children
        \\      7
        \\      Parent
        \\      Cast
        \\      Go
        \\      0
        \\
        ,
    },
    .{
        .written =
        \\test: the page's own element on an open page
        \\
        \\ann GET /odd/page
        \\    -> odd ok
        \\    shows html.dark
        \\ann opens /odd/page
        \\    -> odd ok
        \\    hides html.dark
        \\
        ,
        .shown =
        \\failed: the page's own element on an open page
        \\ --> {file}:8:11
        \\  |
        \\6 | ann opens /odd/page
        \\7 |     -> odd ok
        \\8 |     hides html.dark
        \\  |           ^^^^^^^^^ the page has it
        \\  |
        \\  = note: <html lang="en" class="dark" style>Three orders Upper Seen Cast Go0</html>
        \\  = page:
        \\      Upper
        \\      Size
        \\      Small
        \\      Seen
        \\      2
        \\      Children
        \\      7
        \\      Parent
        \\      Cast
        \\      Go
        \\      0
        \\
        ,
    },
    .{
        .written =
        \\test: what a request's answer hides
        \\
        \\ann GET /odd/page
        \\    -> odd ok
        \\    shows "Late"
        \\    shows #box .m:nth-child(2) "Late"
        \\
        ,
        .shown =
        \\failed: what a request's answer hides
        \\ --> {file}:6:11
        \\  |
        \\3 | ann GET /odd/page
        \\4 |     -> odd ok
        \\5 |     shows "Late"
        \\6 |     shows #box .m:nth-child(2) "Late"
        \\  |           ^^^^^^^^^^^^^^^^^^^^ the element that matches is hidden
        \\  |
        \\  = note: <p class="m" hidden>Late</p>
        \\  = page:
        \\      Three orders
        \\      Upper
        \\      Size
        \\      Small
        \\      Large
        \\      SeenUnseen
        \\      2
        \\      Children
        \\      7
        \\      Parent
        \\      Late
        \\      Cast
        \\      (2 more lines)
        \\
        ,
    },
    .{
        .written =
        \\test: a child that is seen in what is not
        \\
        \\ann GET /odd/page
        \\    -> odd ok
        \\    shows #seen "Seen"
        \\ann opens /odd/page
        \\    -> odd ok
        \\    hides #seen "Seen"
        \\
        ,
        .shown =
        \\failed: a child that is seen in what is not
        \\ --> {file}:8:17
        \\  |
        \\6 | ann opens /odd/page
        \\7 |     -> odd ok
        \\8 |     hides #seen "Seen"
        \\  |                 ^^^^^^ an element that matches says it
        \\  |
        \\  = note: <b id="seen" style="visibility:visible">Seen</b>
        \\  = page:
        \\      Upper
        \\      Size
        \\      Small
        \\      Seen
        \\      2
        \\      Children
        \\      7
        \\      Parent
        \\      Cast
        \\      Go
        \\      0
        \\
        ,
    },
    .{
        .written =
        \\test: a live page after the server told it
        \\
        \\bob opens /watch
        \\    -> watch ok
        \\ann POST /items/$lamp {"name": "Lamp"}
        \\    -> create_item ok
        \\bob sees
        \\    shows #item-$lamp "Lamp"
        \\    shows 2 #items li
        \\
        ,
        .shown =
        \\failed: a live page after the server told it
        \\ --> {file}:9:11
        \\  |
        \\7 | bob sees
        \\8 |     shows #item-$lamp "Lamp"
        \\9 |     shows 2 #items li
        \\  |           ^ there is 1
        \\  |
        \\  = page: Lamp
        \\
        ,
    },
};
