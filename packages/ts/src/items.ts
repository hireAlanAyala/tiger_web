// What a render returns: the page, a string, or a list of `html`, `js`
// and `signals` (protocol 19). The SDK encodes the list as the items of
// the handle answer (answer.ts, `handleAnswerEncode`); the server
// checks each before any write is applied (sidecar_answer.zig,
// `items_read`) and refuses the answer whole when one is not what it
// says. So each item is checked here first, where the developer made
// it: what the server would refuse throws, and the request fails in the
// render's name, nothing of it applied.
//
// - `html(markup)`: markup, valid UTF-8 (a string always is, once
//   encoded) with no control character but tab, line feed and carriage
//   return.
// - `js(code, values)`: one line of JSON, `{"code":...,"values":{...}}`.
// - `signals(values)`: one line of JSON, an object of names to a
//   boolean, a finite number or a string.
//
// The JSON is written by `JSON.stringify`, then every `<` as `\u003c`
// (a `<` would end the inert script the engine's document folds it
// into), U+2028, U+2029 and DEL escaped (no control byte reaches the
// server). It nests at most `json_depth_max` deep, the item's own object
// counted, and holds no lone surrogate: `JSON.stringify` writes one as
// an escape, which the server refuses as no JSON a browser reads alike.
//
// Only the engine's answers carry a js or signals item: to a request
// the page's script did not send (a navigation, a Datastar request) an
// answer with one fails, nothing of it applied (`items_undeliverable`).

import { ItemKind, items_max, json_depth_max } from "./protocol_generated.ts";

/// What makes an item one of these functions returned: a render's list
/// holds nothing else.
const itemBrand: unique symbol = Symbol("tigerweb.renderItem");

export type RenderItemKind = keyof typeof ItemKind;

/// One item of a render's list, as `html`, `js` or `signals` made it:
/// its kind and the text the answer carries.
export interface RenderItem {
  readonly [itemBrand]: true;
  readonly kind: RenderItemKind;
  readonly text: string;
}

function item(kind: RenderItemKind, text: string): RenderItem {
  return Object.freeze({ [itemBrand]: true as const, kind, text });
}

/// A control character markup may not hold: all of C0 but tab, line
/// feed and carriage return, and DEL.
const markupControl = /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/;

/// Markup, put in place by its elements' ids.
export function html(markup: string): RenderItem {
  if (typeof markup !== "string") {
    throw new Error(`html(markup): markup is ${describe(markup)}; it is a string`);
  }
  const refusal = markupRefusal(markup);
  if (refusal !== null) throw new Error(`html(markup): ${refusal}`);
  return item("html", markup);
}

/// JavaScript the browser runs when the answer is applied, with the
/// values beside it: each key of `values` a name the code reads. The
/// code is text fixed in the source; a server value goes in `values`.
export function js(code: string, values?: Record<string, unknown>): RenderItem {
  if (typeof code !== "string") {
    throw new Error(`js(code, values): code is ${describe(code)}; it is a string`);
  }
  const given = values === undefined ? {} : values;
  if (!plainObject(given)) {
    throw new Error(
      `js(code, values): values is ${describe(values)}; it is a plain object of the values ` +
      `the code reads, by name`);
  }
  return item("js", jsonLine("js(code, values)", { code, values: given }));
}

/// New values for signals, by name.
export function signals(values: Record<string, boolean | number | string>): RenderItem {
  if (!plainObject(values)) {
    throw new Error(
      `signals(values): values is ${describe(values)}; it is a plain object of names to ` +
      `a boolean, a finite number or a string`);
  }
  for (const [name, value] of Object.entries(values)) {
    const valid = typeof value === "boolean" || typeof value === "string" ||
      (typeof value === "number" && Number.isFinite(value));
    if (!valid) {
      throw new Error(
        `signals(values): ${JSON.stringify(name)} is ${describe(value)}; a signal is a ` +
        `boolean, a finite number or a string`);
    }
  }
  return item("signals", jsonLine("signals(values)", values));
}

/// What a render returned, as the list the answer carries: a string is
/// one html item; a list holds what `html`, `js` and `signals` return,
/// at most `items_max`, a whole document the only html item of it.
/// Throws, naming nothing but what is wrong: the caller names the
/// render. A render that is not run has no items: its caller passes none.
export function renderItems(returned: unknown): RenderItem[] {
  if (typeof returned === "string") {
    const refusal = markupRefusal(returned);
    if (refusal !== null) throw new Error(`the page ${refusal}`);
    return [item("html", returned)];
  }
  if (!Array.isArray(returned)) {
    throw new Error(
      `render returned ${returned === null ? "null" : typeof returned}; a render returns ` +
      `the page, a string, or a ` +
      `list of html(...), js(...) and signals(...)`);
  }
  if (returned.length > items_max) {
    throw new Error(`render returned ${returned.length} items; the most is ${items_max}`);
  }
  let htmlCount = 0;
  let documentAt = -1;
  for (let i = 0; i < returned.length; i++) {
    const candidate = returned[i];
    const branded = candidate !== null && typeof candidate === "object" &&
      (candidate as { [itemBrand]?: unknown })[itemBrand] === true;
    if (!branded) {
      throw new Error(
        `item ${i + 1} of the list render returned is ${describe(candidate)}; a list holds ` +
        `what html(...), js(...) and signals(...) return`);
    }
    const entry = candidate as RenderItem;
    if (entry.kind !== "html") continue;
    htmlCount += 1;
    if (documentIs(entry.text)) documentAt = i;
  }
  if (documentAt >= 0 && htmlCount > 1) {
    throw new Error(
      `item ${documentAt + 1} of the list render returned is a whole document (it begins ` +
      `with <!doctype or <html), and the list has another html item; a document is the only ` +
      `html item of its list`);
  }
  return returned as RenderItem[];
}

/// Markup that is a whole document: it begins, after whitespace, with
/// `<!doctype` or `<html`, in any case.
const documentStart = /^\s*<(?:!doctype|html)/i;

function documentIs(markup: string): boolean {
  return documentStart.test(markup);
}

function markupRefusal(markup: string): string | null {
  const found = markupControl.exec(markup);
  if (found === null) return null;
  const code = found[0].charCodeAt(0).toString(16).padStart(4, "0").toUpperCase();
  return `holds the control character U+${code} at ${found.index}; markup holds none but ` +
    `tab, line feed and carriage return`;
}

/// An object of its own keys alone: not null, not an array, of no class,
/// with no `toJSON` of its own, so that `JSON.stringify` writes it as
/// the object it is.
function plainObject(value: unknown): value is Record<string, unknown> {
  if (value === null || typeof value !== "object" || Array.isArray(value)) return false;
  const prototype = Object.getPrototypeOf(value);
  if (prototype !== Object.prototype && prototype !== null) return false;
  return typeof (value as { toJSON?: unknown }).toJSON !== "function";
}

/// `value` as one line of JSON the server reads (see the top of this
/// file), or a throw naming `what`.
function jsonLine(what: string, value: object): string {
  const text = JSON.stringify(value);
  // Walk the text JSON.stringify wrote: its escapes are its own, so a
  // `\u` escape of a surrogate is one it wrote for a lone one.
  let depth = 0;
  let inString = false;
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (inString) {
      if (code === 0x22) inString = false;
      if (code !== 0x5c) continue;
      if (text.charCodeAt(i + 1) !== 0x75) {
        i += 1;
        continue;
      }
      const unit = parseInt(text.substring(i + 2, i + 6), 16);
      if (unit >= 0xd800 && unit <= 0xdfff) {
        throw new Error(
          `${what}: a string holds a lone surrogate (U+${unit.toString(16).toUpperCase()}), ` +
          `which JSON a browser reads cannot carry`);
      }
      i += 5;
    } else if (code === 0x22) {
      inString = true;
    } else if (code === 0x7b || code === 0x5b) {
      depth += 1;
      if (depth > json_depth_max) {
        throw new Error(
          `${what}: its JSON nests more than ${json_depth_max} deep, the item's own object ` +
          `counted`);
      }
    } else if (code === 0x7d || code === 0x5d) {
      depth -= 1;
    }
  }
  return scriptSafe(text);
}

/// JSON text as it may stand inside a script element: every `<` as
/// `\u003c` (so no `</script` ends the element and no `<!--` changes how
/// the browser reads the rest of it), U+2028 and U+2029 escaped (line
/// terminators to an older JavaScript), and DEL (no control byte reaches
/// the server). Each is in a string, the one place JSON holds them, and
/// the escape reads back as the character. The one escaping of the
/// SDK's JSON for a page: `value` and the items' JSON.
function scriptSafe(json: string): string {
  return json.replace(/</g, "\\u003c").replace(/\u2028/g, "\\u2028")
    .replace(/\u2029/g, "\\u2029").replace(/\x7f/g, "\\u007f");
}

/// The encoder for a script: a server value as the first value of a
/// signal, `sig body = ${value(note.body)};` (client-light-state.md).
/// A signal is a boolean, a finite number or a string; its first value is
/// written as JSON on one line, safe inside the signals script, as the
/// engine reads it (`JSON.parse`). Anything else throws: `null`, an
/// object or an array is no signal's value.
export function value(given: boolean | number | string): string {
  const valid = typeof given === "boolean" || typeof given === "string" ||
    (typeof given === "number" && Number.isFinite(given));
  if (!valid) {
    throw new Error(
      `value(${describe(given)}): a signal's first value is a boolean, a finite number or a ` +
      `string`);
  }
  return scriptSafe(JSON.stringify(given));
}

function describe(value: unknown): string {
  if (value === null) return "null";
  if (Array.isArray(value)) return "an array";
  if (typeof value === "object") return "an object";
  if (typeof value === "string") return "a string";
  if (typeof value === "number") return Number.isFinite(value) ? "a number" : String(value);
  return typeof value;
}
