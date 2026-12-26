// What the sidecar answers a CALL with, built from what a handler's
// code produced: the route result and queries of a two-trip prefetch,
// and the status, writes, dispatches and render's items of a handle. Also what a
// CALL carries for the handler: the operation's context (its time and
// who is asking), and the rows a handle_render CALL carries, read for
// `handle` and `render`.
//
// Every limit a developer can meet is checked where their code made
// the thing that meets it: a write at `db.execute`, a query at
// `db.query` in a prefetch, a dispatch at `worker.<name>` (worker.ts).
// The error is thrown from that call, so its stack points at their
// line. The server checks the same limits again
// (src/framework/server.zig). The encoders here assert what was
// checked at the call, and refuse what can only be known once it is
// encoded: a page, or a whole answer, that does not fit. Nothing is
// cut and nothing wraps: what does not fit fails the request.

import {
  frame_max, sql_max, writes_max, dispatches_per_handle_max, worker_name_max, worker_args_max,
  queries_max, declarations_max, cell_value_max, page_max, operation_context_size,
  items_max, ItemKind,
} from "./protocol_generated.js";
import type { RenderItem } from "./items.js";
import { checkedMake, checkedPrototype } from "./rows.js";
import { readRowSet, valueRefusal, writeParams, writeText16 } from "./serde.js";
import { invariant as assert, type DispatchOrder } from "./types.js";
import { random_seed_size } from "./random.js";
import type { Dispatch } from "./worker.js";
import type { CapturedQuery } from "./prefetch_capture.js";
import { limitError, unreadableError } from "./failure.js";

const encoder = new TextEncoder();

/// The bytes before an item's own: its kind and its length (protocol.zig,
/// `item_header_size`).
const item_header_size = 1 + 4;

/// Parameters of one statement: a write, a prefetch query, a worker's
/// query. The wire carries their count in one byte (the server reads
/// it as a `u8`), so 255 is the most it can say; SQLite's own limit
/// (32,766) is far above it. One more is refused at the call that
/// made the statement: narrowed, 256 parameters would be sent as 0.
/// Checked by this SDK only: the server cannot see past the byte.
export const params_max = 0xFF;

/// The longest data `route` may return, in bytes of JSON, whatever the
/// project's limit: the route result carries its length in two bytes.
export const route_body_max = 0xFFFF;

/// Refuse the data `route` returned when it is longer than the project's
/// limit: `bodyMax`, the project's `body_max` in `.tigerweb` (or the
/// framework's default, `body_max_default`), which is the server's
/// `App.body_max`. On two trips the body crosses to the server, which
/// refuses a longer one; on one trip it does not, and is refused here
/// all the same, so that whether a request is served never depends on
/// how many trips it took. Thrown, failing the request.
export function routeBodyCheck(operation: string, bodyBytes: number, bodyMax: number): void {
  assert(bodyMax > 0 && bodyMax <= route_body_max, "the body limit fits its two-byte length");
  if (bodyBytes > bodyMax) {
    throw limitError(new Error(
      `[route] .${operation}: route returned data of ${bodyBytes} bytes of JSON; ` +
      `the most is ${bodyMax} (raise it with body_max in .tigerweb, at most ${route_body_max})`));
  }
}

/// The longest name a prefetch query is returned under, in bytes: its
/// length is one byte in the route result.
export const prefetch_key_max = 0xFF;

/// Why a statement is refused: the words, and whether it is a limit of
/// the wire's (class `limit`, failure.ts) or a value SQL cannot be given
/// (a throw).
export interface StatementRefusal {
  text: string;
  limit: boolean;
}

/// What is wrong with a statement, for the server's limits, or null.
/// `sql` is the statement as it is sent. A text or blob parameter is
/// at most `cell_value_max` bytes, the one limit of a value, read or
/// written (protocol.zig): what a write stores, a read returns. A value
/// SQL cannot be given as it is (`valueRefusal`: undefined, NaN, an
/// object) is refused by its place in the statement, `?2`, with the SQL.
export function statementRefusal(sql: string, params: unknown[]): StatementRefusal | null {
  const bytes = Buffer.byteLength(sql, "utf8");
  if (bytes === 0 || bytes > sql_max) {
    return { text: `the SQL is ${bytes} bytes; it is 1 to ${sql_max} (sql_max)`, limit: true };
  }
  if (params.length > params_max) {
    return {
      text: `${params.length} parameters; the most is ${params_max} (parameters_max)`,
      limit: true,
    };
  }
  for (let i = 0; i < params.length; i++) {
    const param = params[i];
    const refusal = valueRefusal(param);
    if (refusal !== null) {
      return { text: `?${i + 1} ${refusal}. The SQL: ${sqlShown(sql)}`, limit: false };
    }
    let size = 0;
    if (typeof param === "string") size = Buffer.byteLength(param, "utf8");
    else if (param instanceof Uint8Array) size = param.length;
    if (size > cell_value_max) {
      const kind = typeof param === "string" ? "text" : "a blob";
      return {
        text: `parameter ${i + 1} is ${kind} of ${size} bytes; the most is ${cell_value_max} ` +
          "(cell_value_max)",
        limit: true,
      };
    }
  }
  return null;
}

/// The error a statement's refusal is thrown as, from `call`: of class
/// `limit` when it is one.
export function statementRefused(
  prefix: string, refusal: StatementRefusal, call: Function,
): Error {
  const error = thrownAt(new Error(`${prefix}: ${refusal.text}`), call);
  return refusal.limit ? limitError(error) : error;
}

/// The most characters of a statement an error shows: enough to know
/// which it is, and short of the `failure_text_max` (1024 bytes) that
/// reaches the server's log, with the line that made it after it.
const sql_shown_max = 200;

/// A statement on one line, cut to `sql_shown_max`.
export function sqlShown(sql: string): string {
  const line = sql.replace(/\s+/g, " ").trim();
  return line.length <= sql_shown_max ? line : `${line.slice(0, sql_shown_max)}...`;
}

/// `error`, with its stack starting at whoever called `call`: the
/// developer's line, not the SDK's.
export function thrownAt<E extends Error>(error: E, call: Function): E {
  Error.captureStackTrace?.(error, call);
  return error;
}

/// The rows a write said it changes (`.expectRows`, protocol 18): a
/// whole number, "any", or unstated (a plain INSERT needs none).
export type Rows = number | "any" | undefined;

/// The most rows `.expectRows` can name: the wire's u32.
export const rows_max = 0xFFFF_FFFF;

/// One write a handle made: `db.execute(sql, ...params)`, returned to
/// the handle so that it can say how many rows the write changes:
/// `.expectRows(n)` or `.expectRows("any")`. The server compares the
/// count SQLite gives for the statement, in the transaction, and fails
/// the operation on a difference, nothing of it applied. The build
/// requires it on an UPDATE, a DELETE and an upsert
/// (`write_rows_unstated`).
export class Write {
  rows: Rows = undefined;
  constructor(readonly sql: string, readonly params: unknown[], private readonly name: string) {}

  expectRows(rows: unknown): void {
    if (this.rows !== undefined) {
      throw thrownAt(new Error(`${this.name}(...).expectRows: said twice`), this.expectRows);
    }
    const whole = typeof rows === "number" && Number.isInteger(rows) && rows >= 0 &&
      rows <= rows_max;
    if (!whole && rows !== "any") {
      throw thrownAt(new Error(
        `${this.name}(...).expectRows(${JSON.stringify(rows)}): it is a whole number ` +
        `from 0 to ${rows_max}, or "any"`), this.expectRows);
    }
    this.rows = rows as number | "any";
  }
}

/// Record a write of a handle, or refuse it: more than `writes_max`
/// writes, SQL that is empty or over `sql_max`, more than `params_max`
/// parameters, a parameter over `cell_value_max`. `call` names the call in the error ("db.execute") and
/// is the function the developer called, left off the error's stack.
export function writeRecord(
  writes: Write[], name: string, call: Function, sql: unknown, params: unknown[],
): Write {
  if (writes.length >= writes_max) {
    throw limitError(thrownAt(new Error(
      `${name}: a handle makes at most ${writes_max} writes (writes_max); this would be write ` +
      `${writes.length + 1}. Do the rest in a worker.`), call));
  }
  const text = String(sql);
  const refusal = statementRefusal(text, params);
  if (refusal !== null) throw statementRefused(name, refusal, call);
  const write = new Write(text, params, name);
  writes.push(write);
  return write;
}

/// The kind byte of a write's rows on the wire (protocol.zig, `RowsKind`).
const rowsKind = { unstated: 0, exactly: 1, any: 2 } as const;

/// A handle's session change, as the wire carries it (protocol.zig,
/// `SessionByte`): none, sign out, sign in as `user`, revoke `user`
/// (every cookie of it issued up to now names nobody, on every
/// browser), or revoke `user` and sign this browser in as it; `user`
/// the id's 16 bytes little-endian, never zero. Read from what the
/// handle returned by `sessionRead`.
export type SessionAnswer =
  | { kind: "none" }
  | { kind: "signOut" }
  | { kind: "signIn"; user: Uint8Array }
  | { kind: "revoke"; user: Uint8Array }
  | { kind: "revokeSignIn"; user: Uint8Array };

const sessionNone: SessionAnswer = { kind: "none" };
const sessionSignOut: SessionAnswer = { kind: "signOut" };
const sessionIdPattern = /^[0-9a-fA-F]{32}$/;
const sessionByte = { none: 0, signIn: 1, signOut: 2, revoke: 3, revokeSignIn: 4 } as const;
const sessionShapes =
  `{ signIn: id }, { signIn: id, revoke: true }, { revoke: id } or "signOut", ` +
  `id the user's 32 hex characters, not all zero`;

/// A user id as a handle writes it, 32 hex characters not all zero, in
/// the wire's 16 bytes little-endian; null for anything else.
function sessionUser(id: unknown): Uint8Array | null {
  if (typeof id !== "string" || !sessionIdPattern.test(id) || /^0+$/.test(id)) return null;
  const user = new Uint8Array(16);
  for (let i = 0; i < 16; i++) user[i] = parseInt(id.substring((15 - i) * 2, (16 - i) * 2), 16);
  return user;
}

/// The change an object `session` names, or null when it is none of
/// the shapes: exactly `{ signIn }`, `{ signIn, revoke: true }` or
/// `{ revoke }`.
function sessionObjectRead(session: object): SessionAnswer | null {
  const keys = Object.keys(session).sort().join(",");
  const fields = session as { signIn?: unknown; revoke?: unknown };
  if (keys === "signIn") {
    const user = sessionUser(fields.signIn);
    return user === null ? null : { kind: "signIn", user };
  }
  if (keys === "revoke,signIn") {
    if (fields.revoke !== true) return null;
    const user = sessionUser(fields.signIn);
    return user === null ? null : { kind: "revokeSignIn", user };
  }
  if (keys === "revoke") {
    const user = sessionUser(fields.revoke);
    return user === null ? null : { kind: "revoke", user };
  }
  return null;
}

/// The status a handle returned: a string, or the `status` of an
/// object. Throws, failing the operation, for anything else (nothing, a
/// number, an empty string, an object with none): the status is the
/// handle's answer, and `ok` is never read into its absence. The build
/// refuses a handle that can end without one (`handle_return_missing`);
/// this is for what gets past it.
export function statusRead(returned: unknown): string {
  const status = returned !== null && typeof returned === "object"
    ? (returned as Record<string, unknown>).status : returned;
  if (typeof status === "string" && status.length > 0) return status;
  const isObject = returned !== null && typeof returned === "object";
  const what = returned === undefined ? "nothing"
    : status === "" ? "an empty status"
    : isObject ? "an object with no status" : `${returned === null ? "null" : typeof returned}`;
  throw new Error(`handle returned ${what}; it returns its status: "ok", or ` +
    `{ status: "ok", ... }`);
}

/// The most characters of a status the build did not read that are sent
/// to the server, which refuses it and records its beginning
/// (`status_shown_max`, sidecar_answer.zig): one longer than an answer
/// holds would fail as that instead.
export const status_unknown_max = 256;

/// The session change a handle returned beside its status, `session`
/// of `{ status, session }`: left out, `"signOut"`, `{ signIn: id }`,
/// `{ signIn: id, revoke: true }` or `{ revoke: id }`, with `id` the 32
/// hex characters of a user id that is not zero. `browser` is false for
/// an operation a worker submits and a cron's run, which have none: a change of
/// a browser's session from them is refused, a plain revoke is not.
/// Throws, failing the request, for anything else, as the server would
/// refuse the answer whole. `sessionAction`, the name before sessions,
/// is refused by name: a handle that still returns it would otherwise
/// sign nobody in.
export function sessionRead(
  operation: string, answer: Record<string, unknown>, browser: boolean,
): SessionAnswer {
  if (Object.hasOwn(answer, "sessionAction")) {
    throw new Error(
      `[handle] .${operation}: \`sessionAction\` is gone; return ` +
      `\`session: { signIn: id }\` or \`session: "signOut"\``);
  }
  if (!Object.hasOwn(answer, "session")) return sessionNone;
  const session = answer.session;
  // Written, and undefined: a name misspelt, most likely. Read as no
  // change it would sign nobody in, and say nothing.
  if (session === undefined) {
    throw new Error(
      `[handle] .${operation}: session is undefined; leave it out for no change, or it is ` +
      sessionShapes);
  }
  let read: SessionAnswer | null = null;
  if (session === "signOut") {
    read = sessionSignOut;
  } else if (session !== null && typeof session === "object" && !Array.isArray(session)) {
    read = sessionObjectRead(session);
  }
  if (read === null) {
    throw new Error(
      `[handle] .${operation}: session is ${JSON.stringify(session)}; it is ${sessionShapes}`);
  }
  if (!browser && read.kind !== "revoke") {
    throw new Error(
      `[handle] .${operation}: an action a worker submits or a cron has no browser, ` +
      `and cannot sign in or out; it can revoke a user: { revoke: id }`);
  }
  return read;
}

/// Whether a handle's refusal keeps its writes and dispatches: `keep`
/// of `{ status, keep: true }` (protocol 17). A status that is not
/// `"ok"` is a refusal, and a refusal changes nothing unless it says
/// so; the server fails one that writes and does not
/// (`sidecar_answer.zig`). Throws, failing the request, for a `keep`
/// that is not `true`, and for one beside `"ok"`, whose writes commit
/// anyway; the build refuses both (`keep_without_write`).
export function keepRead(
  operation: string, answer: Record<string, unknown>, status: string,
): boolean {
  if (!Object.hasOwn(answer, "keep")) return false;
  if (answer.keep !== true) {
    throw new Error(
      `[handle] .${operation}: keep is ${JSON.stringify(answer.keep)}; it is true or left out`);
  }
  if (status === "ok") {
    throw new Error(
      `[handle] .${operation}: keep: true beside "ok"; the writes of "ok" are kept anyway`);
  }
  return true;
}

/// Write a handle's answer at `start` in `buf`:
///   [status_len:2 BE][status][session:1][user:16, but for none and sign out]
///   [keep:1][write_count:1][rows: write_count x (kind:1, rows:4 BE)][writes...]
///   [dispatch_count:1][dispatches...]
///   [item_count:1] then per item [kind:1][len:4 BE][bytes] (protocol 19)
/// and return where it ends. `items` is the render's list (items.ts,
/// `pageSeal`), none for a render that is not run. Throws, failing
/// the request, when the page (the html items' bytes together) is over
/// what a response carries (`page_max`), or the answer does not fit `buf`.
export function handleAnswerEncode(
  buf: Uint8Array, dv: DataView, start: number, operation: string,
  status: string, session: SessionAnswer, keep: boolean, writes: Write[], dispatches: Dispatch[],
  items: readonly RenderItem[],
): number {
  assert(buf.length <= frame_max, "an answer is built in a buffer the slot can hold");
  assert(dv.buffer === buf.buffer, "dv is a view of buf");
  assert(dv.byteOffset === buf.byteOffset, "dv is a view of buf");
  // Checked at the call (writeRecord, worker.ts).
  assert(writes.length <= writes_max, "writes are counted where they are made");
  assert(dispatches.length <= dispatches_per_handle_max, "dispatches are counted where made");
  assert(!keep || status !== "ok", "keep is never beside ok (keepRead)");
  // Checked at the call that wrote each (items.ts, `pageMake`).
  assert(items.length <= items_max, "pieces are counted where the render writes them");
  let pos = start;
  try {
    pos = writeText16(dv, pos, status, "status");
    dv.setUint8(pos, sessionByte[session.kind]); pos += 1;
    if (session.kind !== "none" && session.kind !== "signOut") {
      assert(session.user.length === 16, "a user id is 16 bytes (sessionRead)");
      buf.set(session.user, pos); pos += 16;
    }
    dv.setUint8(pos, keep ? 1 : 0); pos += 1;
    dv.setUint8(pos, writes.length); pos += 1;
    for (const write of writes) {
      const rows = write.rows;
      const kind = rows === undefined ? rowsKind.unstated :
        rows === "any" ? rowsKind.any : rowsKind.exactly;
      dv.setUint8(pos, kind); pos += 1;
      dv.setUint32(pos, typeof rows === "number" ? rows : 0, false); pos += 4;
    }
    for (const write of writes) {
      pos = statementEncode(dv, pos, write.sql, write.params, "write SQL");
    }
    dv.setUint8(pos, dispatches.length); pos += 1;
    for (const dispatch of dispatches) {
      const argsLength = dispatch.id.length + dispatch.body.length;
      assert(dispatch.name.length >= 1, "a worker has a name");
      assert(dispatch.name.length <= worker_name_max, "a worker's name is checked when called");
      assert(argsLength <= worker_args_max, "a worker's body is checked when called");
      dv.setUint8(pos, dispatch.name.length); pos += 1;
      buf.set(dispatch.name, pos); pos += dispatch.name.length;
      dv.setUint16(pos, argsLength, false); pos += 2;
      buf.set(dispatch.id, pos); pos += dispatch.id.length;
      buf.set(dispatch.body, pos); pos += dispatch.body.length;
    }
    dv.setUint8(pos, items.length); pos += 1;
  } catch (e) {
    if (!(e instanceof RangeError)) throw e;
    throw limitError(new Error(
      `[handle] .${operation}: its writes and dispatches are more than the ` +
      `${buf.length - start} bytes an answer has room for (frame_max)`));
  }
  return itemsEncode(buf, dv, pos, operation, items);
}

/// The render's items, each `[kind:1][len:4 BE][bytes]`, encoded where
/// they go, from `start`, just past their count. Returns where they
/// end. The markup of the html items and the placements together is
/// the page, held to `page_max`.
function itemsEncode(
  buf: Uint8Array, dv: DataView, start: number, operation: string,
  items: readonly RenderItem[],
): number {
  const room = buf.length - start;
  let pos = start;
  let pageBytes = 0;
  for (const entry of items) {
    // `read` short of the text's length is an item that did not fit
    // what is left; so is a header that does not.
    const header = pos;
    pos += item_header_size;
    const { read, written } = pos <= buf.length
      ? encoder.encodeInto(entry.text, buf.subarray(pos))
      : { read: 0, written: 0 };
    if (entry.kind === "html") pageBytes += read < entry.text.length
      ? Buffer.byteLength(entry.text, "utf8") : written;
    // A placement's markup is past its selector and line feed (items.ts).
    if (placementIs(entry.kind)) {
      const markup = entry.text.slice(entry.text.indexOf("\n") + 1);
      pageBytes += Buffer.byteLength(markup, "utf8");
    }
    if (pageBytes > page_max) throw pageOverLimit(operation, pageBytes);
    if (pos > buf.length || read < entry.text.length) {
      let needed = 0;
      for (const each of items) needed += item_header_size + Buffer.byteLength(each.text, "utf8");
      throw limitError(new Error(
        `[render] .${operation}: its items are ${needed} bytes, and the answer has room for ` +
        `${room} after its writes and dispatches (frame_max)`));
    }
    dv.setUint8(header, ItemKind[entry.kind]);
    dv.setUint32(header + 1, written, false);
    pos += written;
  }
  return pos;
}

function placementIs(kind: RenderItem["kind"]): boolean {
  return kind === "append" || kind === "prepend" || kind === "before" || kind === "after";
}

/// A page over what one response carries: `page_max`, the page of one
/// line every form of answer delivers from the server's large response
/// buffer, the smallest of their budgets (130,320 bytes, the engine's
/// live document: `http_response.answer_page_max`). The server refuses
/// the same at the RESULT, as a broken protocol. A page within it the
/// server may still refuse as the render's failure: one of many lines
/// whose framing does not fit, or a live page's over a stream's event.
function pageOverLimit(operation: string, bytes: number): Error {
  return limitError(new Error(
    `[render] .${operation}: the page is ${bytes} bytes; the most a response ` +
    `carries is ${page_max} (page_max). Paginate, or render less`));
}

const routeIdPattern = /^[0-9a-f]{32}$/;

/// Write a two-trip route result in `buf` from its start:
///   [operation:2 BE][id:16 LE][body_len:2 BE][body_json]
///   [query_count:1][queries: [mode:1][sql_len:2 BE][sql][param_count:1][params...]]
///   [key_count:1][keys: [key_len:1][key][mode:1]...]
/// and return its length. Throws, failing the request, when the body is
/// over the project's limit (`routeBodyCheck`), a name is longer than
/// its length can say, or the declarations (the
/// queries and keys) are more than `declarations_max` bytes: what the
/// server holds of them while the request waits, and refuses past.
/// Known only once encoded: a parameter's size is its encoding's.
export function routeAnswerEncode(
  buf: Uint8Array, dv: DataView, operation: string, operationValue: number, idHex: string,
  bodyJson: Uint8Array, bodyMax: number, queries: CapturedQuery[], keys: string[],
): number {
  assert(buf.length <= frame_max, "an answer is built in a buffer the slot can hold");
  assert(dv.buffer === buf.buffer, "dv is a view of buf");
  assert(dv.byteOffset === buf.byteOffset, "dv is a view of buf");
  // Checked when they were declared (prefetch_capture.ts).
  assert(queries.length === keys.length, "every query is returned under a name");
  assert(queries.length <= queries_max, "the queries of a prefetch are counted where declared");
  // The id `route` returned, read when it ran (`routedId`): a client's
  // id that is not one never reaches an encoder.
  assert(routeIdPattern.test(idHex), "the id is 32 lowercase hex digits");
  routeBodyCheck(operation, bodyJson.length, bodyMax);
  // The route result's own part always fits: the longest body is far
  // short of the buffer, and the declarations' limit fits after it.
  const declarationsAt = 2 + 16 + 2 + bodyJson.length;
  assert(declarationsAt + declarations_max <= buf.length, "declarations fit after any body");
  let pos = 0;
  dv.setUint16(pos, operationValue, false); pos += 2;
  for (let i = 0; i < 16; i++) {
    dv.setUint8(pos + i, parseInt(idHex.substr((15 - i) * 2, 2), 16));
  }
  pos += 16;
  dv.setUint16(pos, bodyJson.length, false); pos += 2;
  buf.set(bodyJson, pos); pos += bodyJson.length;
  assert(pos === declarationsAt, "the route result's fixed part and body");
  return declarationsEncode(buf, dv, pos, operation, queries, keys);
}

/// Write a prefetch's declarations in `buf` at `start`:
///   [query_count:1][queries: [mode:1][sql_len:2 BE][sql][param_count:1][params...]]
///   [key_count:1][keys: [key_len:1][key][mode:1]...]
/// and return where they end: the end of a route result, and the whole
/// of a submitted_prefetch's answer. Throws, failing the CALL, when a
/// name is longer than its length can say or the declarations are more
/// than `declarations_max` bytes (see `routeAnswerEncode`).
export function declarationsEncode(
  buf: Uint8Array, dv: DataView, start: number, operation: string,
  queries: CapturedQuery[], keys: string[],
): number {
  assert(buf.length <= frame_max, "an answer is built in a buffer the slot can hold");
  assert(dv.buffer === buf.buffer, "dv is a view of buf");
  assert(dv.byteOffset === buf.byteOffset, "dv is a view of buf");
  assert(queries.length === keys.length, "every query is returned under a name");
  assert(queries.length <= queries_max, "the queries of a prefetch are counted where declared");
  assert(start + declarations_max <= buf.length, "declarations fit after the start");
  let pos = start;
  try {
    dv.setUint8(pos, queries.length); pos += 1;
    for (const query of queries) {
      dv.setUint8(pos, query.mode === "query" ? 0x00 : 0x01); pos += 1;
      pos = statementEncode(dv, pos, query.sql, query.params, "prefetch SQL");
    }
    dv.setUint8(pos, keys.length); pos += 1;
    for (let i = 0; i < keys.length; i++) {
      const keyBytes = encoder.encode(keys[i]);
      if (keyBytes.length > prefetch_key_max) {
        throw limitError(new Error(
          `[prefetch] .${operation}: a query is returned under a name of ` +
          `${keyBytes.length} bytes; the most is ${prefetch_key_max}`));
      }
      dv.setUint8(pos, keyBytes.length); pos += 1;
      buf.set(keyBytes, pos); pos += keyBytes.length;
      dv.setUint8(pos, queries[i].mode === "query" ? 0x00 : 0x01); pos += 1;
    }
  } catch (e) {
    if (!(e instanceof RangeError)) throw e;
    // Past the end of the buffer: more than the limit, by far.
    throw limitError(new Error(
      `[prefetch] .${operation}: its declarations (queries and names) are more than ` +
      `${buf.length - start} bytes; the most is ${declarations_max} (declarations_max)`));
  }
  const declarationsLength = pos - start;
  if (declarationsLength > declarations_max) {
    throw limitError(new Error(
      `[prefetch] .${operation}: its declarations (queries and names) are ` +
      `${declarationsLength} bytes; the most is ${declarations_max} (declarations_max)`));
  }
  return pos;
}

/// [sql_len:2 BE][sql][param_count:1][params...] at `pos`; returns the
/// position after it. The statement was checked when it was made.
function statementEncode(
  dv: DataView, pos: number, sql: string, params: unknown[], what: string,
): number {
  assert(params.length <= params_max, "parameters are counted where the statement is made");
  const sqlStart = pos + 2;
  pos = writeText16(dv, pos, sql, what);
  assert(pos - sqlStart >= 1, "SQL is checked where the statement is made");
  assert(pos - sqlStart <= sql_max, "SQL is checked where the statement is made");
  dv.setUint8(pos, params.length); pos += 1;
  return pos + writeParams(dv, pos, params);
}

/// The operation's context, which the args of every CALL of an
/// operation begin with (src/framework/protocol.zig,
/// `operation_context_size`): [now_ms: u64 BE][visitor: 16 LE]
/// [user: 16 LE][seed: 32][dispatch page: 16 LE][dispatch order: u32 BE],
/// the same in every CALL of one operation.
///
/// `now`: milliseconds since the Unix epoch, what `Date.now()` returns,
/// given to each phase as `now`. `visitor` and `user`: who is asking,
/// as 32 lowercase hex characters, the way ids are given; zero is
/// null. A request always has a visitor, and has a user when someone
/// is signed in; an operation a worker submits and a cron's run have
/// neither.
/// `seed`: the operation's randomness, 32 bytes, from which `random`
/// draws (random.ts); a view of the args, to be copied before they are
/// reused.
/// `dispatch`: the order of dispatch a call from the browser's engine
/// stated (protocol 20): the page that called, as 32 lowercase hex
/// characters, and the call's place among its calls, from 1; null when
/// there is none (a navigation, a form, a cron's run, a submitted
/// operation, a live page rendered again).
///
/// Throws, failing the CALL, when the args are too short to hold it,
/// the time is zero or past what a number holds exactly (2^53 ms, the
/// year 287,396), a user comes with no visitor, the seed is all zeros,
/// a page of dispatch comes without an order or an order without a
/// page, or an order of dispatch with no visitor: the server sends none of them, and a context read wrongly is
/// worse than none.
export interface OperationContext {
  now: number;
  visitor: string | null;
  user: string | null;
  seed: Uint8Array;
  dispatch: DispatchOrder | null;
}

// Time (8), visitor and user (16 each), seed, then the order of
// dispatch: its page (16) and order (4).
assert(8 + 16 + 16 + random_seed_size + 16 + 4 === operation_context_size,
  "the operation's context is its time, visitor, user, seed and order of dispatch");
const contextDispatchAt = 8 + 16 + 16 + random_seed_size;

export function operationContextRead(args: Uint8Array): OperationContext {
  if (args.length < operation_context_size) {
    throw unreadableError(new Error(
      `a CALL of ${args.length} bytes of args has no context (${operation_context_size})`));
  }
  const dv = new DataView(args.buffer, args.byteOffset, operation_context_size);
  const nowMs = dv.getBigUint64(0, false);
  if (nowMs === 0n || nowMs > BigInt(Number.MAX_SAFE_INTEGER)) {
    throw unreadableError(
      new Error(`a CALL's time is ${nowMs} ms, not a time this SDK can give a handler`));
  }
  const visitor = idRead(args, 8);
  const user = idRead(args, 24);
  if (visitor === null && user !== null) {
    throw unreadableError(new Error(`a CALL names user ${user} with no visitor`));
  }
  const seed = args.subarray(40, 40 + random_seed_size);
  if (seed.every((byte) => byte === 0)) {
    throw unreadableError(new Error("a CALL's seed is all zeros: no operation's"));
  }
  const page = idRead(args, contextDispatchAt);
  const order = dv.getUint32(contextDispatchAt + 16, false);
  if ((page === null) !== (order === 0)) {
    throw unreadableError(new Error(
      `a CALL's order of dispatch is page ${page} and order ${order}: both or neither`));
  }
  if (page !== null && visitor === null) {
    throw unreadableError(new Error("a CALL states an order of dispatch with no visitor"));
  }
  const dispatch = page === null ? null : Object.freeze({ page, order });
  return { now: Number(nowMs), visitor, user, seed, dispatch };
}

const hexDigits: string[] = Array.from({ length: 256 }, (_, i) => i.toString(16).padStart(2, "0"));

/// The id of 16 bytes little-endian at `pos`, as 32 hex characters, or
/// null when it is zero.
function idRead(args: Uint8Array, pos: number): string | null {
  let id = "";
  let zero = true;
  for (let i = 15; i >= 0; i--) {
    const byte = args[pos + i];
    if (byte !== 0) zero = false;
    id += hexDigits[byte];
  }
  return zero ? null : id;
}

/// What a key of a prefetch names, and whether it is one row or all.
export interface PrefetchedKey {
  key: string;
  mode: "query" | "queryAll";
}

/// The rows a handle_render CALL carries, from `pos` in `args`:
///   [row_set_count:1][row_sets...]
/// named by `keys` (the build's list for the operation). Throws,
/// failing the request, when they are not one row set for each key,
/// or one cannot be read: a handler given some of its rows would take
/// the missing ones for rows that do not exist, and may write on that.
export function prefetchedRead(
  args: Uint8Array, pos: number, operation: string, keys: PrefetchedKey[],
): Record<string, unknown> {
  if (pos >= args.length) {
    throw unreadableError(
      new Error(`.${operation}: the CALL ends before its row sets (${args.length} bytes)`));
  }
  const count = args[pos]; pos += 1;
  if (count !== keys.length) {
    throw unreadableError(new Error(
      `.${operation}: the server sent ${count} row sets for the ${keys.length} queries ` +
      `of its prefetch`));
  }
  const prefetched: Record<string, unknown> = {};
  const names: string[] = [];
  for (let i = 0; i < count; i++) {
    const info = keys[i];
    let rows: Record<string, unknown>[];
    try {
      const dv = new DataView(args.buffer, args.byteOffset + pos, args.byteLength - pos);
      const read = readRowSet(
        dv, 0, `${info.mode === "query" ? "the row" : "a row"} of ${JSON.stringify(info.key)}`);
      rows = read.result.rows;
      pos += read.offset;
    } catch (e: any) {
      throw unreadableError(new Error(
        `.${operation}: the rows of "${info.key}" (row set ${i + 1} of ${count}) could ` +
        `not be read: ${e?.message ?? e}`));
    }
    prefetched[info.key] = info.mode === "query" ? (rows.length > 0 ? rows[0] : null) : rows;
    names.push(info.key);
  }
  checkedMake(prefetched, checkedPrototype({ what: "ctx.prefetched", noun: "query" }, names));
  return prefetched;
}
