// `esc`, the SDK's HTML escape: the same five characters as the
// framework's `html.escaped` (src/framework/html.zig), so a value is
// safe in an element's text and in an attribute's value in either
// quote.
//
// Run: npx tsx packages/ts/test/esc_test.ts

import { esc } from "../src/types.ts";

let passed = 0;

function assertEq(actual: unknown, expected: unknown, msg: string): void {
  if (actual !== expected) {
    console.error(`FAIL: ${msg}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
    process.exit(1);
  }
  passed += 1;
}

// The cases of html.zig's tests.
assertEq(esc("<b>\"a&b\"</b>"), "&lt;b&gt;&quot;a&amp;b&quot;&lt;/b&gt;", "< > & \"");
assertEq(esc("hello world"), "hello world", "no special characters");
assertEq(esc("x');alert('1"), "x&#39;);alert(&#39;1", "the single quote");

// Each character once, and nothing else changed.
assertEq(esc("&"), "&amp;", "&");
assertEq(esc("<"), "&lt;", "<");
assertEq(esc(">"), "&gt;", ">");
assertEq(esc("\""), "&quot;", "\"");
assertEq(esc("'"), "&#39;", "'");
assertEq(esc("`=/é"), "`=/é", "other characters are kept");
// Escaped once: an entity in the text is text.
assertEq(esc("&amp;"), "&amp;amp;", "not escaped twice, not unescaped");

console.log(`esc_test: ${passed} assertions passed`);
