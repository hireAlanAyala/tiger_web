// What a render writes (items.ts): the pieces `page.html`, `page.sig`
// and `page.run` add to a page's list, in order, the page sealed when the
// render returns (`pageSeal`), and the pieces as the handle answer
// encodes them (answer.ts, `handleAnswerEncode`), protocol 19. Each
// piece the SDK makes is one the server takes (sidecar_answer.zig,
// `item_check`): the JSON one line, no control byte, no `<`, nested at
// most `json_depth_max` deep; what it would refuse throws here first, at
// the call that wrote it.
//
// Run: npx tsx packages/ts/test/items_test.ts

import { readFileSync } from "node:fs";
import { pageMake, pageSeal, value, type Page, type RenderItem } from "../src/items.ts";
import { handleAnswerEncode } from "../src/answer.ts";
import {
  ItemKind, items_max, json_depth_max, page_max, selector_max,
} from "../src/protocol_generated.ts";

let passed = 0;

function check(condition: boolean, msg: string, detail: unknown = ""): void {
  if (!condition) {
    console.error(`FAIL: ${msg} ${JSON.stringify(detail)}`);
    process.exit(1);
  }
  passed += 1;
}

function throws(run: () => unknown, words: string, msg: string): void {
  try {
    run();
  } catch (e: any) {
    check(String(e?.message).includes(words), msg, e?.message);
    return;
  }
  check(false, `${msg}: it did not throw`);
}

/// The one piece `write` puts on a fresh page.
function one(write: (page: Page) => void): RenderItem {
  const page = pageMake();
  write(page);
  const items = pageSeal(page);
  check(items.length === 1, "one piece", items.length);
  return items[0];
}
const html = (markup: string) => one((page) => page.html(markup));
const js = (code: string, values?: Record<string, unknown>) => one((page) => page.run(code, values));
const signals = (values: Record<string, boolean | number | string>) =>
  one((page) => page.sig(values));

// --- html
check(html("<p>a</p>").kind === "html" && html("<p>a</p>").text === "<p>a</p>", "html: as given");
check(html("a\tb\nc\r").text === "a\tb\nc\r", "html: tab, line feed and carriage return kept");
throws(() => html("a\x00b"), "control character U+0000 at 1", "html: NUL refused");
throws(() => html("\x7f"), "U+007F", "html: DEL refused");
throws(() => html(5 as any), "page.html(markup): markup is a number; it is a string", "html: not a string");

// --- js
const run = js("document.getElementById(id).scrollIntoView()", { id: "m-</script>" });
check(run.kind === "js", "js: kind");
check(run.text === '{"code":"document.getElementById(id).scrollIntoView()",' +
  '"values":{"id":"m-\\u003c/script>"}}', "js: one line, < escaped", run.text);
check(!run.text.includes("<"), "js: no <");
check(JSON.parse(run.text).values.id === "m-</script>", "js: reads back as given");
check(js("x()").text === '{"code":"x()","values":{}}', "js: values default to {}");
const separators = js("a<b\u2028\u2029\x7f\n");
check(separators.text === '{"code":"a\\u003cb\\u2028\\u2029\\u007f\\n","values":{}}',
  "js: line separators, DEL escaped", separators.text);
throws(() => js(1 as any), "page.run(code, values): code is a number; it is a string", "js: code not a string");
throws(() => js("x", [] as any), "values is an array", "js: values an array");
throws(() => js("x", new Date() as any), "values is an object; it is a plain object",
  "js: values of a class");
throws(() => js("x", { toJSON: () => 1 } as any), "plain object", "js: values with toJSON");
throws(() => js("x", { s: "\ud800" }), "lone surrogate (U+D800)", "js: a lone surrogate");
check(js("x", { s: "😀" }).text.includes("😀"), "js: a pair is kept");
// Nested to the limit: the item's object 1, values 2, then 14 more.
let deep: unknown = 1;
for (let i = 0; i < json_depth_max - 2; i++) deep = [deep];
check(js("x", { deep }).kind === "js", "js: nested to the limit");
throws(() => js("x", { deep: [deep] }), `nests more than ${json_depth_max} deep`,
  "js: one level more");

throws(() => js("x(total)", { total: undefined } as any), "page.run(code, values): values' total " +
  "is undefined, which JSON cannot carry; write null if empty is meant", "js: undefined");
throws(() => js("x(o)", { o: { rate: NaN } }), "values' o.rate is NaN", "js: NaN");

// --- signals
check(signals({ draft: "", count: -2.5, open: true }).text ===
  '{"draft":"","count":-2.5,"open":true}', "signals: one line");
check(signals({ "<a": "<b>" }).text === '{"\\u003ca":"\\u003cb>"}', "signals: < escaped");
throws(() => signals({ n: NaN }), '"n" is NaN; a signal is a boolean', "signals: NaN");
throws(() => signals({ n: Infinity }), "Infinity", "signals: Infinity");
throws(() => signals({ n: null } as any), '"n" is null', "signals: null");
throws(() => signals({ n: {} } as any), '"n" is an object', "signals: an object");
throws(() => signals([] as any), "page.sig(values): values is an array", "signals: an array");

// --- the page: one list, in the order written, sealed when the render
// returns
const ordered = pageMake();
ordered.sig({ a: 1 });
ordered.html("<p id=x>x</p>");
ordered.run("y()");
ordered.html("<p id=z>z</p>");
const list = pageSeal(ordered);
check(list.map((each) => each.kind).join(",") === "signals,html,js,html", "in the order written",
  list.map((each) => each.kind));
check(Object.isFrozen(list), "the list is sealed");
throws(() => ordered.html("<p>"), "page.html(markup): called after the render returned",
  "a call after the seal");
throws(() => ordered.sig({ a: 2 }), "page.sig(values): called after the render returned",
  "set after the seal");
throws(() => ordered.run("x()"), "page.run(code, values): called after the render returned",
  "run after the seal");
throws(() => pageSeal(ordered), "sealed already", "sealed twice");
throws(() => pageSeal(pageMake()), "the render wrote nothing on page", "an empty page");
check(Object.isFrozen(pageMake()), "a page's methods cannot be replaced");
// The limit on pieces, at the call that passes it.
const full = pageMake();
for (let i = 0; i < items_max; i++) full.html("a");
throws(() => full.sig({ a: 1 }), `page.sig(values): piece ${items_max + 1} of the page; a ` +
  `render writes at most ${items_max} pieces`, "one piece more, at its call");
// Caught by the render, the page stays refused.
throws(() => pageSeal(full), `piece ${items_max + 1} of the page`, "refused at the seal");
const many = pageMake();
for (let i = 0; i < items_max; i++) many.run("x()");
check(pageSeal(many).length === items_max, "items_max pieces");
// The page's markup is held to page_max at the call.
const big = pageMake();
big.html("a".repeat(page_max - 1));
throws(() => big.html("é"), `the page's markup would be ${page_max + 1} bytes; the most a ` +
  `response carries is ${page_max}`, "markup over page_max at its call, in UTF-8 bytes");
throws(() => pageSeal(big), `${page_max + 1} bytes`, "page_max refused at the seal");
const exact = pageMake();
exact.html("a".repeat(page_max - 2));
exact.html("é");
check(pageSeal(exact).length === 2, "markup of page_max bytes");
// A document is the only markup of its page.
const documented = pageMake();
documented.html("<!DOCTYPE html><p>");
documented.run("x()");
documented.sig({});
check(pageSeal(documented).length === 3, "a document beside run and set");
throws(() => { const p = pageMake(); p.html("<p>"); p.html("  <HTML lang=en>"); },
  "a whole document", "a document after markup");
throws(() => { const p = pageMake(); p.html("\n<!doctype html>"); p.html("<p>"); },
  "a whole document", "markup after a document");
// A refused piece is not written: the list holds what was before it.
const kept = pageMake();
kept.html("<p>");
throws(() => kept.html("a\x01"), "control character U+0001", "a control character");
check(pageSeal(kept).length === 1, "the refused piece is not on the list");

// --- handleAnswerEncode: the items after the dispatches.
const buf = new Uint8Array(1024);
const dv = new DataView(buf.buffer);
function encode(items: readonly RenderItem[]): Uint8Array {
  const end = handleAnswerEncode(buf, dv, 0, "op", "ok", { kind: "none" }, false, [], [], items);
  return buf.slice(0, end);
}
// status_len(2) "ok"(2) session keep write_count dispatch_count.
const head = 2 + 2 + 4;
const none = encode([]);
check(none.length === head + 1 && none[head] === 0, "no items: the count alone", none.length);
const two = encode([html("é"), signals({ a: 1 })]);
const twoView = new DataView(two.buffer);
check(two[head] === 2, "two items: the count");
check(two[head + 1] === ItemKind.html && twoView.getUint32(head + 2, false) === 2,
  "an html item: its kind and its length in bytes");
check(two[head + 6] === 0xc3 && two[head + 7] === 0xa9, "its bytes, UTF-8");
check(two[head + 8] === ItemKind.signals && twoView.getUint32(head + 9, false) === 7,
  "a signals item: its kind and length");
check(new TextDecoder().decode(two.subarray(head + 13)) === '{"a":1}', "nothing after it");
// The page is the html items together, held to page_max.
const large = new Uint8Array(page_max + 64);
const largeView = new DataView(large.buffer);
throws(() => handleAnswerEncode(large, largeView, 0, "op", "ok", { kind: "none" }, false, [], [],
  [{ kind: "html", text: "a".repeat(page_max - 1) }, { kind: "html", text: "bb" }]),
  `the page is ${page_max + 1} bytes`, "two html items over page_max together, at the encoder too");
throws(() => encode([html("a".repeat(2000))]), "its items are 2005 bytes, and the answer has " +
  `room for ${1024 - head - 1}`, "items over the buffer");

// --- placement and removal (protocol 23)
for (const kind of ["append", "prepend", "before", "after"] as const) {
  const item = one((page) => page.html("<li id=\"r\">x</li>", { [kind]: "#list" } as any));
  check(item.kind === kind && item.text === "#list\n<li id=\"r\">x</li>",
    `${kind}: its selector, a line feed, its markup`, item);
}
check(one((page) => page.remove("ul > li:last-child")).text === "ul > li:last-child",
  "remove: its selector alone");
const placedOrder = (() => {
  const page = pageMake();
  page.html("<b id=\"a\">a</b>");
  page.html("<i>n</i>", { append: "#a" });
  page.sig({ n: 1 });
  page.remove("#old");
  page.html("<hr>", { before: ".x" });
  return pageSeal(page).map((item) => item.kind);
})();
check(JSON.stringify(placedOrder) === '["html","append","signals","remove","before"]',
  "placements and removals keep their place in the order written", placedOrder);
throws(() => one((page) => page.html("x", { append: "" })), "the selector is empty",
  "placement: an empty selector");
throws(() => one((page) => page.remove("a\nb")), "control character U+000A",
  "remove: a line feed in the selector");
throws(() => one((page) => page.remove("x".repeat(selector_max + 1))),
  `the selector is ${selector_max + 1} bytes; a selector is at most ${selector_max}`,
  "remove: a selector past selector_max");
check(one((page) => page.remove("é".repeat(selector_max / 2))).kind === "remove",
  "remove: a selector of selector_max bytes, counted in UTF-8");
throws(() => one((page) => page.remove("\ud800")), "lone surrogate", "remove: a lone surrogate");
throws(() => one((page) => page.remove(7 as any)), "selector is a number", "remove: not a string");
throws(() => one((page) => page.html("x", { append: "#a", before: "#b" } as any)),
  'place has "append", "before"', "placement: two places");
throws(() => one((page) => page.html("x", { inside: "#a" } as any)), 'place has "inside"',
  "placement: a key that is no place");
throws(() => one((page) => page.html("x", "#a" as any)), "place is a string",
  "placement: a selector with no place");
throws(() => one((page) => page.html("<!doctype html><p>x</p>", { append: "#a" })),
  "is not placed", "placement: a whole document");
throws(() => one((page) => { page.html("<!doctype html><p>x</p>"); page.html("y", { append: "#a" }); }),
  "is the only markup of its page", "placement: beside a document");
// Its markup counts toward page_max; its selector does not.
throws(() => one((page) => { page.html("a".repeat(page_max)); page.html("b", { after: "#a" }); }),
  `the page's markup would be ${page_max + 1} bytes`, "placement: markup over page_max");
check(one((page) => page.html("a".repeat(page_max), { after: "#" + "s".repeat(200) })).kind === "after",
  "placement: page_max of markup beside its selector");
// The encoder counts its markup as the server does.
throws(() => handleAnswerEncode(large, largeView, 0, "op", "ok", { kind: "none" }, false, [], [],
  [{ kind: "html", text: "a".repeat(page_max - 1) }, { kind: "append", text: "#x\nbb" }]),
  `the page is ${page_max + 1} bytes`, "a placement's markup over page_max, at the encoder too");

// json_vectors.json (src/framework/wire_vectors.zig): a string as an SDK
// writes it in an item, `JSON.stringify`'s escapes and then `<`, U+2028,
// U+2029 and DEL (the Zig test reads each back, and puts it in a
// signals item the server's reader takes).
{
  const vectors = JSON.parse(readFileSync(
    new URL("../../vectors/json_vectors.json", import.meta.url), "utf-8"));
  for (const row of vectors.canonical) {
    check(value(row.string) === row.written, `json vector: ${row.name}`, value(row.string));
  }
  check(vectors.canonical.length >= 6, "json vectors: the canonical strings");
}

console.log(`items_test: ${passed} assertions passed`);
