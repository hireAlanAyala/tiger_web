// What a render returns (items.ts): `html`, `js` and `signals`, the list
// `renderItems` makes of a render's return, and the items as the handle
// answer encodes them (answer.ts, `handleAnswerEncode`), protocol 19.
// Each item the SDK makes is one the server takes (sidecar_answer.zig,
// `item_check`): the JSON one line, no control byte, no `<`, nested at
// most `json_depth_max` deep; what it would refuse throws here first.
//
// Run: npx tsx packages/ts/test/items_test.ts

import { html, js, signals, value, renderItems, type RenderItem } from "../src/items.ts";
import { handleAnswerEncode } from "../src/answer.ts";
import { ItemKind, items_max, json_depth_max, page_max } from "../src/protocol_generated.ts";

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

// --- html
check(html("<p>a</p>").kind === "html" && html("<p>a</p>").text === "<p>a</p>", "html: as given");
check(html("a\tb\nc\r").text === "a\tb\nc\r", "html: tab, line feed and carriage return kept");
throws(() => html("a\x00b"), "control character U+0000 at 1", "html: NUL refused");
throws(() => html("\x7f"), "U+007F", "html: DEL refused");
throws(() => html(5 as any), "markup is a number; it is a string", "html: not a string");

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
throws(() => js(1 as any), "code is a number; it is a string", "js: code not a string");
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

// --- signals
check(signals({ draft: "", count: -2.5, open: true }).text ===
  '{"draft":"","count":-2.5,"open":true}', "signals: one line");
check(signals({ "<a": "<b>" }).text === '{"\\u003ca":"\\u003cb>"}', "signals: < escaped");
throws(() => signals({ n: NaN }), '"n" is NaN; a signal is a boolean', "signals: NaN");
throws(() => signals({ n: Infinity }), "Infinity", "signals: Infinity");
throws(() => signals({ n: null } as any), '"n" is null', "signals: null");
throws(() => signals({ n: {} } as any), '"n" is an object', "signals: an object");
throws(() => signals([] as any), "values is an array", "signals: an array");

// --- value: the encoder for a script, a signal's first value as JSON
check(value("a") === '"a"', "value: a string is a JSON string");
check(value(12.5) === "12.5", "value: a number");
check(value(-0) === "0", "value: minus zero is 0, as JSON writes it");
check(value(true) === "true" && value(false) === "false", "value: a boolean");
check(value("</script><!--x") === '"\\u003c/script>\\u003c!--x"',
  "value: no </script ends the script and no <!-- begins a comment", value("</script><!--x"));
check(value("a\u2028b\u2029c\x7f") === '"a\\u2028b\\u2029c\\u007f"',
  "value: U+2028, U+2029 and DEL escaped", value("a\u2028b\u2029c\x7f"));
check(value('q"\\\n') === '"q\\"\\\\\\n"', "value: JSON's own escapes, one line");
check(!value("a\nb").includes("\n"), "value: one line");
for (const given of ["</script>", "<!--", "\u2028", "x\u2029y", "{}", "a\x7f", "é😀"]) {
  check(JSON.parse(value(given)) === given, "value: reads back as given", given);
}
throws(() => value(null as any), "value(null)", "value: null is no signal's value");
throws(() => value({} as any), "value(an object)", "value: an object is no signal's value");
throws(() => value([] as any), "value(an array)", "value: an array is no signal's value");
throws(() => value(NaN), "value(NaN)", "value: NaN is no JSON number");
throws(() => value(Infinity), "value(Infinity)", "value: Infinity is no JSON number");
throws(() => value(undefined as any), "value(undefined)", "value: undefined");
// The same escaping as the items' JSON: one implementation.
check(signals({ s: "</script>\u2028" }).text === '{"s":' + value("</script>\u2028") + "}",
  "value: escapes as the items' JSON does");

// --- renderItems
const page = renderItems("<p>x</p>");
check(page.length === 1 && page[0].kind === "html" && page[0].text === "<p>x</p>",
  "a string is one html item");
throws(() => renderItems("a\x01"), "the page holds the control character U+0001",
  "a string with a control character");
throws(() => renderItems({}), "render returned object; a render returns the page, a string, or",
  "an object refused");
throws(() => renderItems(undefined), "render returned undefined", "undefined refused");
throws(() => renderItems(["<p>"]), "item 1 of the list render returned is a string",
  "a string in a list refused");
throws(() => renderItems([html("a"), { kind: "html", text: "b" }]),
  "item 2 of the list render returned is an object", "an object made by hand refused");
const many = Array.from({ length: items_max }, () => html("a"));
check(renderItems(many).length === items_max, "items_max items");
throws(() => renderItems([...many, html("a")]), `render returned ${items_max + 1} items; the ` +
  `most is ${items_max}`, "one more refused");
check(renderItems([]).length === 0, "an empty list");
check(renderItems([html("<!DOCTYPE html><p>"), js("x()"), signals({})]).length === 3,
  "a document beside js and signals");
throws(() => renderItems([html("<p>"), html("  <HTML lang=en>")]),
  "item 2 of the list render returned is a whole document", "a document beside html");
throws(() => renderItems([html("\n<!doctype html>"), html("<p>")]), "item 1",
  "a document first, beside html");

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
  [html("a".repeat(page_max - 1)), html("bb")]), `the page is ${page_max + 1} bytes`,
  "two html items over page_max together");
throws(() => encode([html("a".repeat(2000))]), "its items are 2005 bytes, and the answer has " +
  `room for ${1024 - head - 1}`, "items over the buffer");

console.log(`items_test: ${passed} assertions passed`);
