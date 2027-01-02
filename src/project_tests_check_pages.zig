//! Project tests: the pages of `kissly check` (`check_pages.zig`), end
//! to end, on a project as `kissly new` writes it. Its page
//! has a form, so the tests here open it, type in it and press its
//! button, with a second person's live page open beside it (the
//! scaffold's list, on a page these tests add); a page of odd
//! things is added for what the scaffold's page does not do, and a page
//! of hard things for what a page of `check` must not get wrong: a
//! script that never ends, a program that ends, a live page left open for
//! a day, what the page in node lacks and the page merely has.
//!
//! In a file of its own, imported by `project_tests.zig`: it uses its
//! helpers, and so is in its binary.

const std = @import("std");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const project_tests_check = @import("project_tests_check.zig");
const Shell = @import("shell.zig");

const Failing = project_tests_check.Failing;

/// Where `check` puts what runs a page, in a project with a test that
/// opens one (`check_pages_install.zig`).
const pages_path = "framework/pages";

test "scaffolded project: check runs a page's own code" {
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
    try dir.writeFile(.{ .sub_path = "src/odd.ts", .data = odd_page });
    try dir.writeFile(.{ .sub_path = "src/hard.ts", .data = hard_page });
    try dir.writeFile(.{ .sub_path = "src/watch.ts", .data = watch_page });

    // A project with no test that opens a page is given nothing for one.
    try dir.writeFile(.{ .sub_path = "tests/plain.test", .data = plain_test });
    const plain = [_][]const u8{"tests/plain.test"};
    try project_tests_check.check_tests_expect(shell, project, &plain, 0, .{
        .stdout = "1 test passed, 2 steps\n",
    });
    try std.testing.expectError(error.FileNotFound, dir.access(pages_path, .{}));

    // Nor is a test that opens none, run by its name beside tests that
    // do: where nothing can be installed, it still runs.
    try dir.writeFile(.{ .sub_path = "tests/form.test", .data = form_test });
    try dir.writeFile(.{ .sub_path = "tests/odd.test", .data = odd_test });
    try dir.writeFile(.{ .sub_path = "tests/hard.test", .data = hard_test });
    try dir.writeFile(.{ .sub_path = "tests/live.test", .data = live_test });
    try dir.writeFile(.{ .sub_path = "tests/many.test", .data = many_test });
    try project_tests_check.check_tests_expect(shell, project, &plain, 0, .{
        .stdout = "1 test passed, 2 steps\n",
    });
    try std.testing.expectError(error.FileNotFound, dir.access(pages_path, .{}));
    try dir.deleteFile("tests/plain.test");

    // With one, what runs a page is written and installed, once; and the
    // same twice.
    const passing = [_][]const u8{
        "tests/form.test", "tests/odd.test",  "tests/hard.test",
        "tests/live.test", "tests/many.test",
    };
    try project_tests_check.check_tests_expect(shell, project, &passing, 0, .{
        .stdout = "5 tests passed, 103 steps\n",
        .stderr = "working: installing what runs a page under `check` (jsdom, 23 MB, once)",
    });
    try project_tests_check.check_tests_expect(shell, project, &passing, 0, .{
        .stdout = "5 tests passed, 103 steps\n",
    });
    try dir.access(pages_path ++ "/node_modules/jsdom/package.json", .{});
    // The project's files are left as a build makes them: the tests ran
    // a copy in development, for what the engine reports.
    const arena = shell.arena.allocator();
    const client = try dir.readFileAlloc(arena, "framework/project.generated.js", 1 << 20);
    const production = "\nconst development = false\n";
    try std.testing.expect(std.mem.indexOf(u8, client, production) != null);

    // What stops the program of the pages fails its test, in words, and
    // not the tests after it: each of those starts the program anew.
    try dir.writeFile(.{ .sub_path = "tests/gone.test", .data = gone_test });
    try dir.writeFile(.{ .sub_path = "tests/loop.test", .data = loop_test });
    const stopping = [_][]const u8{ "tests/gone.test", "tests/loop.test", "tests/hard.test" };
    try project_tests_check.check_tests_expect(shell, project, &stopping, 1, .{
        .stdout = stopped,
    });

    for ([_][]const u8{ "odd", "hard", "live", "many", "gone", "loop" }) |name| {
        try dir.deleteFile(try shell.fmt("tests/{s}.test", .{name}));
    }
    try project_tests_check.tests_failing(shell, project, dir, &failing);
}

const plain_test =
    \\test: an item made is listed
    \\
    \\ann POST /items/$item {"name": "Lamp"}
    \\    -> create_item ok
    \\ann GET /
    \\    -> list_items ok
    \\    shows "Lamp"
    \\
;

/// One person on the scaffold's page, whose action sends back the list, and
/// one on a live page: what the first adds, the other's page shows with
/// nothing asked of it.
const form_test =
    \\test: the form adds an item, on its page and on a live one
    \\
    \\bob opens /watch
    \\    -> watch ok
    \\    shows "No items yet."
    \\ann opens /
    \\    -> list_items ok
    \\ann types "Lamp" in "Name"
    \\ann clicks "Add"
    \\    -> create_item ok
    \\    shows "Added Lamp."
    \\    shows "Lamp"
    \\    hides "No items yet."
    \\bob sees
    \\    shows "Lamp"
    \\    hides "No items yet."
    \\ann clicks "Add"
    \\    -> create_item name_missing
    \\    shows "Give the item a name."
    \\expect SELECT name FROM items
    \\    -> Lamp
;

/// A page's own script, with no request; a press that sends two; a timer,
/// which fires when the test lets its time pass; a link.
const odd_test =
    \\test: a page's own script, its timer and its link
    \\
    \\ann opens /odd
    \\    -> odd ok
    \\    shows "count: 0"
    \\ann clicks "Up"
    \\    -> nothing
    \\    shows "count: 1"
    \\ann clicks "Same" in #two
    \\    -> nothing
    \\    shows "count: 2"
    \\ann clicks "Two"
    \\    -> create_item ok
    \\    -> create_item name_missing
    \\    shows "Give the item a name."
    \\let first = SELECT name FROM items
    \\ann types "$first" in "Note"
    \\ann clicks "Wait"
    \\    -> nothing
    \\    shows "late: not yet"
    \\after 1s
    \\ann sees
    \\    shows "late: not yet"
    \\after 1s
    \\ann sees
    \\    shows "late: now"
    \\ann clicks "Home"
    \\    -> list_items ok
    \\    shows "First"
    \\    hides "count:"
;

/// What the page in node lacks, on a page that only has it: the page is
/// tested. A paragraph its own style hides; the page's clock after time
/// passed with no timer set; a line written with `console.error`, which
/// is no throw; random numbers wider than a byte; a link to the page's
/// own address, which loads it again.
const hard_test =
    \\test: a page that has what the page of check lacks, and uses none of it
    \\
    \\ann opens /hard
    \\    -> hard ok
    \\    hides "Secret"
    \\after 1h
    \\ann clicks "Now"
    \\    -> nothing
    \\    shows "passed: 60"
    \\ann clicks "Tell"
    \\    -> nothing
    \\    shows "Secret"
    \\ann clicks "Log"
    \\    -> nothing
    \\    shows "said: logged"
    \\ann clicks "Draw"
    \\    -> nothing
    \\    shows "said: drew 2"
    \\ann clicks "Again"
    \\    -> hard ok
    \\    shows "passed: 0"
    \\ann clicks "Blue at 18:00"
    \\    -> nothing
    \\    shows "said: Blue"
    \\
;

/// A live page left open while a quarter of an hour passes, and a day:
/// what another person then adds is on it. That it never says that it
/// gets no updates is held by the last of `failing`: no test can show
/// that text, so none can say `hides` of it.
const live_test =
    \\test: a live page left open hears from the server while time passes
    \\
    \\bob opens /watch
    \\    -> watch ok
    \\after 15m
    \\after 24h
    \\ann POST /items/$item {"name": "Lamp"}
    \\    -> create_item ok
    \\bob sees
    \\    shows "Lamp"
    \\
;

/// More streams opened in one test than the server keeps open at once,
/// beside one that stays: each takes a connection that is free.
const many_test =
    "test: a live page opened more often than the server has places\n\n" ++
    "bob opens /watch\n    -> watch ok\n" ++
    "ann opens /watch\n    -> watch ok\n" ** 70;

const gone_test =
    \\test: a program of the pages that ends
    \\
    \\ann opens /hard
    \\    -> hard ok
    \\ann clicks "Gone"
    \\    -> nothing
    \\
;

const loop_test =
    \\test: a press that never ends
    \\
    \\ann opens /hard
    \\    -> hard ok
    \\ann clicks "Loop"
    \\    -> nothing
    \\
;

const stopped =
    "failed: a program of the pages that ends\n" ++
    " --> tests/gone.test:5:1\n" ++
    "  |\n" ++
    "5 | ann clicks \"Gone\"\n" ++
    "  | ^^^ the program that runs the pages ended in this step\n" ++
    "  |\n" ++
    "  = note: what it said as it ended, if anything, is above. Most often a script of " ++
    "the page used more memory than node gives. The next test starts it anew\n" ++
    "\n" ++
    "failed: a press that never ends\n" ++
    " --> tests/loop.test:5:1\n" ++
    "  |\n" ++
    "5 | ann clicks \"Loop\"\n" ++
    "  | ^^^ a page's script did not end in 30 seconds\n" ++
    "  |\n" ++
    "  = note: most often this is a loop that does not end, in a script of the page or " ++
    "in what a press runs\n" ++
    "\n" ++
    "2 of 3 tests failed\n";

/// The scaffold's list on a live page: the scaffold's own is not.
pub const watch_page =
    \\import type { RouteRequest, RouteResult, HandleContext } from "kissly";
    \\import type { PrefetchContext, PrefetchDb } from "kissly";
    \\import type { RenderContext, Page } from "kissly";
    \\import { item_list } from "./list_items.js";
    \\
    \\// [route] .watch
    \\// match GET /watch
    \\// live
    \\export function route(_req: RouteRequest): RouteResult | null {
    \\  return {};
    \\}
    \\
    \\// [prefetch] .watch
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  return { items: db.queryAll("SELECT id, name FROM items ORDER BY id LIMIT 50", []) };
    \\}
    \\
    \\// [handle] .watch
    \\export function handle(_ctx: HandleContext): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .watch
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  page.html(`<!DOCTYPE html>
    \\<html lang="en">
    \\<head><meta charset="utf-8"><title>Watch</title></head>
    \\<body>${item_list(ctx.prefetched.items)}</body>
    \\</html>`, {});
    \\}
;

const hard_page =
    \\import type { RouteRequest, RouteResult, HandleContext } from "kissly";
    \\import type { RenderContext, Page } from "kissly";
    \\
    \\// [route] .hard
    \\// match GET /hard
    \\export function route(_req: RouteRequest): RouteResult | null {
    \\  return {};
    \\}
    \\
    \\// [prefetch] .hard
    \\export function prefetch() {
    \\  return {};
    \\}
    \\
    \\// [handle] .hard
    \\export function handle(_ctx: HandleContext): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .hard
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.html(`<!DOCTYPE html>
    \\<html lang="en">
    \\<head><meta charset="utf-8"><title>Odd</title></head>
    \\<body>
    \\<script type="kissly">
    \\sig passed = 0;
    \\sig said = "";
    \\const opened = Date.now();
    \\function clock() { passed = Math.round((Date.now() - opened) / 60000); }
    \\function loop() { for (;;) { passed = passed + 1; } }
    \\function gone() { fetch.constructor("return process")().exit(3); }
    \\function tell() { document.getElementById("secret").style.display = ""; }
    \\function log() { console.error("the list is long"); said = "logged"; }
    \\function draw() { said = "drew " + crypto.getRandomValues(new Uint32Array(2)).length; }
    \\function ask() { if (confirm("Sure?")) { said = "sure"; } }
    \\function pick(room) { said = room; }
    \\async function send() {
    \\  const note = new File(["a note"], "note.txt", { type: "text/plain" });
    \\  await action.create_item(genId(), { name: pack(note, { public: false }) });
    \\}
    \\</script>
    \\<p>passed: {{passed}}</p>
    \\<p>said: {{said}}</p>
    \\<p id="secret" style="display: none">Secret</p>
    \\<button onclick="clock()">Now</button>
    \\<button onclick="loop()">Loop</button>
    \\<button onclick="gone()">Gone</button>
    \\<button onclick="tell()">Tell</button>
    \\<button onclick="log()">Log</button>
    \\<button onclick="draw()">Draw</button>
    \\<button onclick="ask()">Delete</button>
    \\<button onclick="send()">Send a file</button>
    \\<a href="/terms" target="_blank">Terms</a>
    \\<a href="/hard">Again</a>
    \\<label for="photo">Photo</label>
    \\<input type="file" id="photo">
    \\<input aria-label="Code" maxlength="3">
    \\<button aria-label="Red at 18:00" onclick="pick('Red')">free</button>
    \\<button aria-label="Blue at 18:00" onclick="pick('Blue')">free</button>
    \\</body>
    \\</html>`, {});
    \\}
;

const odd_page =
    \\import type { RouteRequest, RouteResult, HandleContext } from "kissly";
    \\import type { RenderContext, Page } from "kissly";
    \\
    \\// [route] .odd
    \\// match GET /odd
    \\export function route(_req: RouteRequest): RouteResult | null {
    \\  return {};
    \\}
    \\
    \\// [prefetch] .odd
    \\export function prefetch() {
    \\  return {};
    \\}
    \\
    \\// [handle] .odd
    \\export function handle(_ctx: HandleContext): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .odd
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.html(`<!DOCTYPE html>
    \\<html lang="en">
    \\<head><meta charset="utf-8"><title>Odd</title></head>
    \\<body>
    \\<script type="kissly">
    \\sig count = 0;
    \\sig late = "not yet";
    \\sig message = "";
    \\function more() { count = count + 1; }
    \\function broken() { nothing.here(); }
    \\function keep() { count = document.body.offsetWidth; }
    \\function wait() { setTimeout(() => { late = "now"; }, 2000); }
    \\async function twice() {
    \\  await action.create_item(genId(), { name: "First" });
    \\  await action.create_item(genId(), { name: "" });
    \\}
    \\</script>
    \\<p>count: {{count}}</p>
    \\<p>late: {{late}}</p>
    \\<p id="message">{{message}}</p>
    \\<button onclick="more()">Up</button>
    \\<button onclick="broken()">Bad</button>
    \\<button onclick="keep()">Keep</button>
    \\<button onclick="wait()">Wait</button>
    \\<button onclick="twice()">Two</button>
    \\<button disabled>Off</button>
    \\<ul id="items"></ul>
    \\<a href="/">Home</a>
    \\<div id="one"><button onclick="more()">Same</button></div>
    \\<div id="two"><button onclick="more()">Same</button></div>
    \\<label for="note">Note</label>
    \\<input id="note">
    \\</body>
    \\</html>`, {});
    \\}
;

/// Every way a step on a page fails, each with what the page showed,
/// what it sent and what the engine reported.
const failing = [_]Failing{
    .{
        .written =
        \\test: a press sends another status
        \\
        \\ann opens /
        \\    -> list_items ok
        \\ann clicks "Add"
        \\    -> create_item ok
        \\
        ,
        .shown = @embedFile("testdata/check_page_press_failed.txt"),
    },
    .{
        .written =
        \\test: a press that sends, where the test says nothing
        \\
        \\ann opens /
        \\    -> list_items ok
        \\ann clicks "Add"
        \\    -> nothing
        \\
        ,
        .shown =
        \\failed: a press that sends, where the test says nothing
        \\ --> {file}:6:8
        \\  |
        \\5 | ann clicks "Add"
        \\6 |     -> nothing
        \\  |        ^^^^^^^ the page sent a request
        \\  |
        \\  = note: say each request the step sends on a line of its own under it: `-> <action> <status>`
        \\  = page:
        \\      Items
        \\      Name
        \\      Add
        \\      Give the item a name.
        \\      No items yet.
        \\  = sent: ann POST /items/6661a6e95835a8a772de33647e595636 {"name":""} -> create_item name_missing
        \\
        ,
    },
    .{
        .written =
        \\test: a press that sends nothing
        \\
        \\ann opens /odd
        \\    -> odd ok
        \\ann clicks "Up"
        \\    -> create_item ok
        \\
        ,
        .shown =
        \\failed: a press that sends nothing
        \\ --> {file}:6:8
        \\  |
        \\5 | ann clicks "Up"
        \\6 |     -> create_item ok
        \\  |        ^^^^^^^^^^^ the page sent no request
        \\  |
        \\  = note: for a press that sends none: `-> nothing`
        \\  = page:
        \\      count: 1
        \\      late: not yet
        \\      Up
        \\      Bad
        \\      Keep
        \\      Wait
        \\      Two
        \\      Off
        \\      Home
        \\      Same
        \\      Same
        \\      Note
        \\
        ,
    },
    .{
        .written =
        \\test: a typed text that sends nothing
        \\
        \\ann opens /
        \\    -> list_items ok
        \\ann types "Lamp" in "Name"
        \\    -> create_item ok
        \\
        ,
        .shown =
        \\failed: a typed text that sends nothing
        \\ --> {file}:6:8
        \\  |
        \\5 | ann types "Lamp" in "Name"
        \\6 |     -> create_item ok
        \\  |        ^^^^^^^^^^^ the page sent no request
        \\  |
        \\  = note: for a press that sends none: `-> nothing`
        \\  = page:
        \\      Items
        \\      Name
        \\      Lamp
        \\      Add
        \\      No items yet.
        \\
        ,
    },
    .{
        .written =
        \\test: a press sends one request, and not two
        \\
        \\ann opens /
        \\    -> list_items ok
        \\ann clicks "Add"
        \\    -> create_item name_missing
        \\    -> list_items ok
        \\
        ,
        .shown =
        \\failed: a press sends one request, and not two
        \\ --> {file}:7:8
        \\  |
        \\5 | ann clicks "Add"
        \\6 |     -> create_item name_missing
        \\7 |     -> list_items ok
        \\  |        ^^^^^^^^^^ the page sent no more requests
        \\  |
        \\  = page:
        \\      Items
        \\      Name
        \\      Add
        \\      Give the item a name.
        \\      No items yet.
        \\  = sent: ann POST /items/6661a6e95835a8a772de33647e595636 {"name":""} -> create_item name_missing
        \\
        ,
    },
    .{
        .written =
        \\test: the page still says it
        \\
        \\ann opens /odd
        \\    -> odd ok
        \\ann clicks "Up"
        \\    -> nothing
        \\    hides "count: 1"
        \\ann clicks "Up"
        \\    -> nothing
        \\    shows "count: 1"
        \\
        ,
        .shown =
        \\failed: the page still says it
        \\ --> {file}:7:11
        \\  |
        \\5 | ann clicks "Up"
        \\6 |     -> nothing
        \\7 |     hides "count: 1"
        \\  |           ^^^^^^^^^^ the page says it
        \\  |
        \\  = page:
        \\      count: 1
        \\      late: not yet
        \\      Up
        \\      Bad
        \\      Keep
        \\      Wait
        \\      Two
        \\      Off
        \\      Home
        \\      Same
        \\      Same
        \\      Note
        \\
        ,
    },
    .{
        .written =
        \\test: another person's page is not redrawn so
        \\
        \\bob opens /watch
        \\    -> watch ok
        \\ann POST /items/$item {"name": "Lamp"}
        \\    -> create_item ok
        \\bob sees
        \\    shows "Lamp"
        \\    shows "No items yet."
        \\
        ,
        .shown =
        \\failed: another person's page is not redrawn so
        \\ --> {file}:9:11
        \\  |
        \\7 | bob sees
        \\8 |     shows "Lamp"
        \\9 |     shows "No items yet."
        \\  |           ^^^^^^^^^^^^^^^ the page does not say it
        \\  |
        \\  = page: Lamp
        \\
        ,
    },
    .{
        .written =
        \\test: no such button
        \\
        \\ann opens /odd
        \\    -> odd ok
        \\ann clicks "Less"
        \\    -> nothing
        \\
        ,
        .shown =
        \\failed: no such button
        \\ --> {file}:5:12
        \\  |
        \\5 | ann clicks "Less"
        \\  |            ^^^^^^ no button or link says this
        \\  |
        \\  = note: the page offers: "Up", "Bad", "Keep", "Wait", "Two", "Off", "Home", "Same", "Note"
        \\  = page:
        \\      count: 0
        \\      late: not yet
        \\      Up
        \\      Bad
        \\      Keep
        \\      Wait
        \\      Two
        \\      Off
        \\      Home
        \\      Same
        \\      Same
        \\      Note
        \\
        ,
    },
    .{
        .written =
        \\test: two such buttons
        \\
        \\ann opens /odd
        \\    -> odd ok
        \\ann clicks "Same"
        \\    -> nothing
        \\
        ,
        .shown =
        \\failed: two such buttons
        \\ --> {file}:5:12
        \\  |
        \\5 | ann clicks "Same"
        \\  |            ^^^^^^ 2 buttons or links say this
        \\  |
        \\  = note:
        \\      say which with `in #<id>` after the step, an id of its own or of what it is in
        \\      they are: "<button> in #one", "<button> in #two"
        \\  = page:
        \\      count: 0
        \\      late: not yet
        \\      Up
        \\      Bad
        \\      Keep
        \\      Wait
        \\      Two
        \\      Off
        \\      Home
        \\      Same
        \\      Same
        \\      Note
        \\
        ,
    },
    .{
        .written =
        \\test: no such id
        \\
        \\ann opens /odd
        \\    -> odd ok
        \\ann clicks "Same" in #three
        \\    -> nothing
        \\
        ,
        .shown =
        \\failed: no such id
        \\ --> {file}:5:23
        \\  |
        \\5 | ann clicks "Same" in #three
        \\  |                       ^^^^^ the page has no element of this id
        \\  |
        \\  = page:
        \\      count: 0
        \\      late: not yet
        \\      Up
        \\      Bad
        \\      Keep
        \\      Wait
        \\      Two
        \\      Off
        \\      Home
        \\      Same
        \\      Same
        \\      Note
        \\
        ,
    },
    .{
        .written =
        \\test: a button that is disabled
        \\
        \\ann opens /odd
        \\    -> odd ok
        \\ann clicks "Off"
        \\    -> nothing
        \\
        ,
        .shown =
        \\failed: a button that is disabled
        \\ --> {file}:5:12
        \\  |
        \\5 | ann clicks "Off"
        \\  |            ^^^^^ it is disabled: a person cannot press it
        \\  |
        \\  = page:
        \\      count: 0
        \\      late: not yet
        \\      Up
        \\      Bad
        \\      Keep
        \\      Wait
        \\      Two
        \\      Off
        \\      Home
        \\      Same
        \\      Same
        \\      Note
        \\
        ,
    },
    .{
        .written =
        \\test: no such field
        \\
        \\ann opens /odd
        \\    -> odd ok
        \\ann types "x" in "Notes"
        \\
        ,
        .shown =
        \\failed: no such field
        \\ --> {file}:5:18
        \\  |
        \\5 | ann types "x" in "Notes"
        \\  |                  ^^^^^^^ no field has this name
        \\  |
        \\  = note: the page's fields: "Note"
        \\  = page:
        \\      count: 0
        \\      late: not yet
        \\      Up
        \\      Bad
        \\      Keep
        \\      Wait
        \\      Two
        \\      Off
        \\      Home
        \\      Same
        \\      Same
        \\      Note
        \\
        ,
    },
    .{
        .written =
        \\test: a script that throws
        \\
        \\ann opens /odd
        \\    -> odd ok
        \\ann clicks "Bad"
        \\    -> nothing
        \\
        ,
        .shown =
        \\failed: a script that throws
        \\ --> {file}:5:1
        \\  |
        \\5 | ann clicks "Bad"
        \\  | ^^^ ann's page's script threw
        \\  |
        \\  = note: kissly: a handler threw (at src/odd.ts:43:18) ReferenceError: nothing is not defined
        \\  = reports: ann: a handler threw (at src/odd.ts:43:18): ReferenceError: nothing is not defined
        \\
        ,
    },
    .{
        .written =
        \\test: what the page of check does not have
        \\
        \\ann opens /odd
        \\    -> odd ok
        \\ann clicks "Keep"
        \\    -> nothing
        \\
        ,
        .shown = @embedFile("testdata/check_page_not_tested.txt"),
    },
    .{
        .written =
        \\test: a timer that has not fired
        \\
        \\ann opens /odd
        \\    -> odd ok
        \\ann clicks "Wait"
        \\    -> nothing
        \\after 1s
        \\ann sees
        \\    shows "late: now"
        \\
        ,
        .shown =
        \\failed: a timer that has not fired
        \\ --> {file}:9:11
        \\  |
        \\8 | ann sees
        \\9 |     shows "late: now"
        \\  |           ^^^^^^^^^^^ the page does not say it
        \\  |
        \\  = page:
        \\      count: 0
        \\      late: not yet
        \\      Up
        \\      Bad
        \\      Keep
        \\      Wait
        \\      Two
        \\      Off
        \\      Home
        \\      Same
        \\      Same
        \\      Note
        \\
        ,
    },
    .{
        .written =
        \\test: a box the person must answer
        \\
        \\ann opens /hard
        \\    -> hard ok
        \\ann clicks "Delete"
        \\    -> nothing
        \\
        ,
        .shown = "failed: a box the person must answer\n" ++
            " --> {file}:5:1\n" ++
            "  |\n" ++
            "5 | ann clicks \"Delete\"\n" ++
            "  | ^^^ not tested here: ann's page uses what the page of `check` does not have\n" ++
            "  |\n" ++
            "  = note: `confirm()`: a box the person must answer, and no step of a test " ++
            "answers one. A press that asks cannot be played in a page test: test what it " ++
            "sends with a request step (`ann POST ...`)\n",
    },
    .{
        .written =
        \\test: a file the page sends
        \\
        \\ann opens /hard
        \\    -> hard ok
        \\ann clicks "Send a file"
        \\    -> nothing
        \\
        ,
        .shown =
        \\failed: a file the page sends
        \\ --> {file}:5:1
        \\  |
        \\5 | ann clicks "Send a file"
        \\  | ^^^ not tested here: ann's page uses what the page of `check` does not have
        \\  |
        \\  = note: a file a page sends (`pack(...)`): no step of a test chooses a file
        \\
        ,
    },
    .{
        .written =
        \\test: a link that opens another window
        \\
        \\ann opens /hard
        \\    -> hard ok
        \\ann clicks "Terms"
        \\    -> nothing
        \\
        ,
        .shown =
        \\failed: a link that opens another window
        \\ --> {file}:5:1
        \\  |
        \\5 | ann clicks "Terms"
        \\  | ^^^ not tested here: ann's page uses what the page of `check` does not have
        \\  |
        \\  = note: a link that opens another window (`target`): pressed
        \\
        ,
    },
    .{
        .written =
        \\test: a file to choose
        \\
        \\ann opens /hard
        \\    -> hard ok
        \\ann clicks "Photo"
        \\    -> nothing
        \\
        ,
        .shown =
        \\failed: a file to choose
        \\ --> {file}:5:1
        \\  |
        \\5 | ann clicks "Photo"
        \\  | ^^^ not tested here: ann's page uses what the page of `check` does not have
        \\  |
        \\  = note: a file to choose: pressed, and no step of a test chooses a file
        \\
        ,
    },
    .{
        .written =
        \\test: more than a field takes
        \\
        \\ann opens /hard
        \\    -> hard ok
        \\ann types "abcdef" in "Code"
        \\
        ,
        .shown =
        \\failed: more than a field takes
        \\ --> {file}:5:11
        \\  |
        \\5 | ann types "abcdef" in "Code"
        \\  |           ^^^^^^^^ the field takes 3 characters at most (`maxlength`): a person cannot type this
        \\  |
        \\  = page:
        \\      passed: 0
        \\      said:
        \\      Now
        \\      Loop
        \\      Gone
        \\      Tell
        \\      Log
        \\      Draw
        \\      Delete
        \\      Send a file
        \\      Terms Again
        \\      Photo
        \\      (5 more lines)
        \\
        ,
    },
    .{
        .written =
        \\test: two buttons that say the same, each with a name of its own
        \\
        \\ann opens /hard
        \\    -> hard ok
        \\ann clicks "free"
        \\    -> nothing
        \\
        ,
        .shown = "failed: two buttons that say the same, each with a name of its own\n" ++
            " --> {file}:5:12\n" ++
            "  |\n" ++
            "5 | ann clicks \"free\"\n" ++
            "  |            ^^^^^^ 2 buttons or links say this\n" ++
            "  |\n" ++
            "  = note:\n" ++
            "      say which with `in #<id>` after the step, an id of its own or of what it is " ++
            "in, or by what it is called\n" ++
            "      they are: \"<button>, under no id, called Red at 18:00\", " ++
            "\"<button>, under no id, called Blue at 18:00\"\n" ++
            "  = page:\n" ++
            "      passed: 0\n" ++
            "      said:\n" ++
            "      Now\n" ++
            "      Loop\n" ++
            "      Gone\n" ++
            "      Tell\n" ++
            "      Log\n" ++
            "      Draw\n" ++
            "      Delete\n" ++
            "      Send a file\n" ++
            "      Terms Again\n" ++
            "      Photo\n" ++
            "      (5 more lines)\n",
    },
    // The whole of what a live page says that was left open while a quarter
    // of an hour passed, and a day: the server's signs of life reach it, so
    // it does not say that it gets no updates.
    .{
        .written =
        \\test: a live page left open hears from the server while time passes
        \\
        \\bob opens /watch
        \\    -> watch ok
        \\after 15m
        \\after 24h
        \\bob sees
        \\    shows "Lamp"
        \\
        ,
        .shown =
        \\failed: a live page left open hears from the server while time passes
        \\ --> {file}:8:11
        \\  |
        \\7 | bob sees
        \\8 |     shows "Lamp"
        \\  |           ^^^^^^ the page does not say it
        \\  |
        \\  = page: No items yet.
        \\
        ,
    },
};
