// What a render writes: `page`, its second parameter. Each call on it
// adds one piece to one ordered list, and the browser applies the list
// in the order it was written (docs/internal/decision-render-writes-to-
// page.md):
//
// - `page.html(markup)`: markup, put in place by its elements' ids;
//   valid UTF-8 (a string always is, once encoded) with no control
//   character but tab, line feed and carriage return.
// - `page.set(values)`: new values for signals, by name: one line of
//   JSON, an object of names to a boolean, a finite number or a string.
// - `page.run(code, values)`: code the browser runs, the text fixed in
//   the source, a server value beside it in `values`: one line of JSON,
//   `{"code":...,"values":{...}}`.
//
// The render returns nothing. The SDK encodes the list as the items of
// the handle answer (answer.ts, `handleAnswerEncode`, protocol 19); the
// server checks each before any write is applied (sidecar_answer.zig,
// `items_read`) and refuses the answer whole when one is not what it
// says. So each piece is checked here first, at the call that writes
// it: what the server would refuse throws there, and the request fails
// in the render's name, nothing of it applied. The limits are checked
// at the call too (`items_max` pieces, `page_max` bytes of markup): the
// call that passes one throws, and the page stays refused when the
// render catches it, so a render cannot send part of what it wrote.
//
// The JSON is written by `JSON.stringify`, then every `<` as `<`
// (a `<` would end the inert script the engine's document folds it
// into), U+2028, U+2029 and DEL escaped (no control byte reaches the
// server). It nests at most `json_depth_max` deep, the piece's own
// object counted, and holds no lone surrogate: `JSON.stringify` writes
// one as an escape, which the server refuses as no JSON a browser reads
// alike.
//
// Only the engine's answers carry a set or run piece: to a request the
// page's script did not send (a navigation of a page without the
// engine, a Datastar request) an answer with one fails, nothing of it
// applied (`items_undeliverable`).

import { ItemKind, items_max, json_depth_max, page_max } from "./protocol_generated.ts";

export type RenderItemKind = keyof typeof ItemKind;

/// One piece of a render's list: its kind and the text the answer
/// carries.
export interface RenderItem {
  readonly kind: RenderItemKind;
  readonly text: string;
}

/// What a render writes its answer on. Made fresh for each CALL
/// (`pageMake`), sealed when the render returns (`pageSeal`): a call
/// after that throws.
export interface Page {
  /// Markup, put in place by its elements' ids; a whole document (it
  /// begins with `<!doctype` or `<html`) is the only markup of its page.
  html(markup: string): void;
  /// New values for signals, by name.
  set(values: Record<string, boolean | number | string>): void;
  /// JavaScript the browser runs when its turn in the answer comes, with
  /// the values beside it: each key of `values` a name the code reads.
  /// The code is text fixed in the source; a server value goes in
  /// `values`.
  run(code: string, values?: Record<string, unknown>): void;
}

/// The list a page holds, and whether it may still be written. Kept
/// beside the page and not on it: a render sees only its methods.
interface PageState {
  readonly items: RenderItem[];
  /// The bytes of its markup, UTF-8, held to `page_max`.
  markupBytes: number;
  /// Whether one of its pieces is a whole document.
  document: boolean;
  /// Set when the render returns.
  sealed: boolean;
  /// The first limit a call passed: the page is refused with it, even
  /// when the render caught it.
  refused: Error | null;
}

const states = new WeakMap<Page, PageState>();

/// A page for one render: empty, open.
export function pageMake(): Page {
  const state: PageState = {
    items: [], markupBytes: 0, document: false, sealed: false, refused: null,
  };
  const page: Page = Object.freeze({
    html(markup: string): void {
      if (typeof markup !== "string") {
        throw new Error(`page.html(markup): markup is ${describe(markup)}; it is a string`);
      }
      const refusal = markupRefusal(markup);
      if (refusal !== null) throw new Error(`page.html(markup): ${refusal}`);
      const document = documentIs(markup);
      const markupAny = state.items.some((each) => each.kind === "html");
      if (document && markupAny || state.document) {
        throw refuse(state, new Error(
          `page.html(markup): a whole document (markup that begins with <!doctype or <html) ` +
          `is the only markup of its page, and this page has other markup`));
      }
      const bytes = state.markupBytes + Buffer.byteLength(markup, "utf8");
      if (bytes > page_max) {
        throw refuse(state, new Error(
          `page.html(markup): the page's markup would be ${bytes} bytes; the most a response ` +
          `carries is ${page_max}. Paginate, or render less`));
      }
      push(state, "html", markup, "page.html(markup)");
      state.markupBytes = bytes;
      state.document = document;
    },
    set(values: Record<string, boolean | number | string>): void {
      if (!plainObject(values)) {
        throw new Error(
          `page.set(values): values is ${describe(values)}; it is a plain object of names ` +
          `to a boolean, a finite number or a string`);
      }
      for (const [name, value] of Object.entries(values)) {
        const valid = typeof value === "boolean" || typeof value === "string" ||
          (typeof value === "number" && Number.isFinite(value));
        if (!valid) {
          throw new Error(
            `page.set(values): ${JSON.stringify(name)} is ${describe(value)}; a signal is a ` +
            `boolean, a finite number or a string`);
        }
      }
      push(state, "signals", jsonLine("page.set(values)", values), "page.set(values)");
    },
    run(code: string, values?: Record<string, unknown>): void {
      if (typeof code !== "string") {
        throw new Error(`page.run(code, values): code is ${describe(code)}; it is a string`);
      }
      const given = values === undefined ? {} : values;
      if (!plainObject(given)) {
        throw new Error(
          `page.run(code, values): values is ${describe(values)}; it is a plain object of ` +
          `the values the code reads, by name`);
      }
      const text = jsonLine("page.run(code, values)", { code, values: given });
      push(state, "js", text, "page.run(code, values)");
    },
  });
  states.set(page, state);
  return page;
}

/// The page's list, sealed: no call on it is taken after this. Throws
/// when a call passed a limit (the render caught it), or when the render
/// wrote nothing: an answer with no piece shows the visitor nothing and
/// is always a mistake. The caller names the render.
export function pageSeal(page: Page): readonly RenderItem[] {
  const state = states.get(page);
  if (state === undefined) throw new Error("pageSeal: not a page pageMake made");
  if (state.sealed) throw new Error("pageSeal: the page is sealed already");
  state.sealed = true;
  if (state.refused !== null) throw state.refused;
  if (state.items.length === 0) {
    throw new Error(
      `the render wrote nothing on page; every branch of a render writes its answer: ` +
      `page.html(markup), page.set(values) or page.run(code, values)`);
  }
  return Object.freeze(state.items.slice());
}

/// A piece as given, past the checks of the methods, for the client's
/// stand-in server (packages/client/test), whose tests send the engine
/// pieces the SDK never makes. Not exported from the package.
export function pagePushUnchecked(page: Page, kind: RenderItemKind, text: string): void {
  const state = states.get(page);
  if (state === undefined) throw new Error("pagePushUnchecked: not a page pageMake made");
  push(state, kind, text, `a ${kind} piece`);
}

function push(state: PageState, kind: RenderItemKind, text: string, what: string): void {
  if (state.sealed) {
    throw new Error(
      `${what}: called after the render returned; a render writes its answer while it runs, ` +
      `and the page is sealed when it returns`);
  }
  if (state.refused !== null) throw state.refused;
  if (state.items.length === items_max) {
    throw refuse(state, new Error(
      `${what}: piece ${items_max + 1} of the page; a render writes at most ${items_max} ` +
      `pieces`));
  }
  state.items.push(Object.freeze({ kind, text }));
}

function refuse(state: PageState, error: Error): Error {
  if (state.refused === null) state.refused = error;
  return error;
}

/// A control character markup may not hold: all of C0 but tab, line
/// feed and carriage return, and DEL.
const markupControl = /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/;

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
          `${what}: its JSON nests more than ${json_depth_max} deep, the piece's own object ` +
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
/// SDK's JSON for a page: `value` and the pieces' JSON.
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
