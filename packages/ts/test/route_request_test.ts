// A request must give a handler the same id and data whether the
// sidecar ran its `route` in a route_prefetch CALL (2-RT) or in a
// handle_render CALL that carried the request (1-RT).
//
// Both paths use route_request.ts. On 2-RT the id and data then cross
// to the server and back as 16 bytes and JSON text; this test makes
// that crossing by hand and compares it with what 1-RT hands over
// directly.
//
// Run: npx tsx packages/ts/test/route_request_test.ts

import {
  idParse, methodNames, routedBody, routedBodyJson, routedId, runRoute,
  type RouteEntry, type RouteFunction, type RouteOutcome,
  expectedParams, prefetchParamsMatch, type PrefetchQuerySpec,
} from "../src/route_request.ts";
import { HandlerRandom } from "../src/random.ts";

// Routes shaped like the example app's (examples/ecommerce-ts/handlers),
// one per way a route can depart from "id is the path's :id, data is
// the request's". Written out here so this test needs no installed
// example project.
const create_product = {
  // The id comes from the request's body.
  route: ((req) => {
    const parsed = JSON.parse(req.body || "{}");
    const name = String(parsed.name || "");
    if (name.length === 0) return null;
    const id = String(parsed.id || "0".repeat(32));
    return {
      id,
      data: {
        id, name,
        description: String(parsed.description || ""),
        price_cents: Number(parsed.price_cents ?? 0),
        inventory: Number(parsed.inventory ?? 0),
      },
    };
  }) as RouteFunction,
};
const transfer_inventory = {
  // A data field comes from a path param.
  route: ((req) => {
    const parsed = JSON.parse(req.body || "{}");
    const quantity = Number(parsed.quantity ?? 0);
    if (quantity <= 0) return null;
    return { id: req.params.id, data: { target_id: req.params.sub_id, quantity } };
  }) as RouteFunction,
};
const list_products = {
  // Declines when the query string belongs to another operation.
  route: ((req) => (req.params.q ? null : {})) as RouteFunction,
};
const search_products = {
  // The data comes from the query string.
  route: ((req) => {
    const q = req.params.q || "";
    if (q.length === 0) return null;
    return { id: "0".repeat(32), data: { query: q } };
  }) as RouteFunction,
};

let passed = 0;

function assert(condition: boolean, msg: string): void {
  if (!condition) { console.error(`FAIL: ${msg}`); process.exit(1); }
  passed += 1;
}

function assertEq(actual: unknown, expected: unknown, msg: string): void {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a !== e) { console.error(`FAIL: ${msg}: expected ${e}, got ${a}`); process.exit(1); }
  passed += 1;
}

/** The 2-RT crossing: id as 16 LE bytes, data as JSON text, and back. */
function crossing(outcome: RouteOutcome, requestBody: string): { id: string; data: unknown } {
  const idHex = routedId(outcome);
  const bytes = new Uint8Array(16);
  for (let i = 0; i < 16; i++) bytes[i] = parseInt(idHex.substr((15 - i) * 2, 2), 16);
  let id = "";
  for (let i = 15; i >= 0; i--) id += bytes[i].toString(16).padStart(2, "0");
  const text = new TextDecoder().decode(new TextEncoder().encode((routedBodyJson as any)(outcome, requestBody)));
  return { id, data: JSON.parse(text) };
}

/** What 1-RT hands to `handle`. */
function direct(outcome: RouteOutcome, requestBody: string): { id: string; data: unknown } {
  return { id: routedId(outcome), data: (routedBody as any)(outcome, requestBody) };
}

// An operation's time, as a CALL gives it: milliseconds since the epoch.
const now = 1_765_000_000_123;
const now_us = 1_765_000_000_123_456;
/** The operation's context a CALL gave: its time, a visitor, and a
 *  user signed in. */
const visitor = "f123456789abcdef0123456789abcdef";
const user = "00000000000000000000000000000007";
const random = new HandlerRandom();
random.seedSet(new Uint8Array(32).fill(0x5e));
const context = { now, now_us, visitor, user, random };
const uuid_a = "aabbccdd11223344aabbccdd11223344";
const uuid_b = "0123456789abcdef0123456789abcdef";

// --- methodNames match http.Method's wire values -----------------------
assertEq(methodNames, ["get", "put", "post", "delete"], "method wire values");

// --- runRoute: method, pattern, params, decline -------------------------
{
  const entry: RouteEntry = {
    method: "get", pattern: "/things/:id", operation: "get_thing", query_params: ["tab", "page"],
  };
  let seen: any = null;
  const accept: RouteFunction = (request) => { seen = request; return { id: request.params.id }; };

  assert(runRoute(entry, accept, "post", "/things/1", "", context) === null, "method mismatch → null");
  assert(seen === null, "route not called on method mismatch");
  assert(runRoute(entry, accept, "get", "/other/1", "", context) === null, "pattern mismatch → null");
  assert(seen === null, "route not called on pattern mismatch");

  const outcome = runRoute(entry, accept, "get", `/things/${uuid_a}?tab=stock&ignored=x`, "{}", context);
  assertEq(outcome, { id: uuid_a }, "route result returned");
  assertEq(seen.params, { id: uuid_a, tab: "stock" }, "path param + declared query param only");
  assertEq(seen.path, `/things/${uuid_a}?tab=stock&ignored=x`, "route sees the full request target");
  assertEq(seen.method, "get", "route sees the method");
  assertEq(seen.body, "{}", "route sees the raw body");
  assertEq(seen.now, now, "route sees the operation's time, a number of milliseconds");
  assertEq(seen.now_us, now_us, "and in microseconds");
  assertEq(seen.visitor, visitor, "route sees the visitor");
  assertEq(seen.user, user, "route sees the user");
  assert(seen.random === random, "route sees the operation's randomness");

  assert(runRoute(entry, () => null, "get", "/things/7", "", context) === null, "declined → null");
  assert(runRoute(entry, () => undefined, "get", "/things/7", "", context) === null, "undefined → null");
}

// --- Ids: an id `route` returns that is not one is a route that does
// not match. Never read as another id: not padded, not cut, no digit
// read as zero. The same rule as the server's for a path's `:id`
// (`id_parse`, src/framework/parse.zig).
{
  const entry: RouteEntry = {
    method: "get", pattern: "/things/:id", operation: "get_thing", query_params: [],
  };
  const pathId: RouteFunction = (request) => ({ id: request.params.id });
  const refused: unknown[] = [
    "-", "7", "ff", "a".repeat(31), "a".repeat(33), "a".repeat(64),
    uuid_a.toUpperCase(), uuid_a.slice(0, 31) + "g", uuid_a + " ", "x');alert(1);('",
    7, true, {}, [uuid_a],
  ];
  for (const id of refused) {
    assert(idParse(id) === null, `idParse refuses ${JSON.stringify(id)}`);
    const returned: RouteFunction = () => ({ id: id as string, data: { kept: 1 } });
    assert(runRoute(entry, returned, "get", "/things/x", "", context) === null,
      `route returning id ${JSON.stringify(id)} does not match`);
  }
  for (const path of ["/things/ff", `/things/${uuid_a.toUpperCase()}`, `/things/${uuid_a}0`]) {
    assert(runRoute(entry, pathId, "get", path, "", context) === null, `${path} does not match`);
  }
  // An absent id is the zero id, as it was (the owner's to decide:
  // docs/plans/developer-primitives.md, "Strict ids").
  const absent: RouteFunction = () => ({ data: {} });
  const none = runRoute(entry, absent, "get", "/things/x", "", context);
  assert(none !== null, "no id: the route matches");
  assertEq(routedId(none!), "0".repeat(32), "no id → zero");
  assertEq(routedId({ id: null as unknown as string }), "0".repeat(32), "null id → zero");
  const empty = runRoute(entry, () => ({ id: "" }), "get", "/things/x", "", context);
  assert(empty !== null, "an empty id is no id: the route matches");
  assertEq(routedId(empty!), "0".repeat(32), "empty id → zero");
  assertEq(routedId({ id: uuid_a }), uuid_a, "32 hex kept");
  assertEq(idParse("0".repeat(32)), "0".repeat(32), "the zero id written out is an id");
  const dashed = runRoute(entry, pathId, "get", "/things/aabbccdd-1122-3344-aabb-ccdd11223344", "", context);
  assert(dashed !== null, "an id with dashes matches");
  assertEq(routedId(dashed!), uuid_a, "dashes removed");
  let threw = false;
  try { routedId({ id: "ff" }); } catch { threw = true; }
  assert(threw, "routedId asserts: an outcome runRoute refused never reaches it");
}

// --- routedBody ---------------------------------------------------------
// `ctx.data` is what `route` returned, and nothing else: no data is
// `{}`, never the request's body.
assertEq(routedBody({}), {}, "no route data → {}");
assertEq(routedBody({ data: { b: 2 } }), { b: 2 }, "route data");
{
  // What JSON cannot carry looks the same on both paths.
  const outcome: RouteOutcome = { data: { kept: 1, dropped: undefined, when: new Date(0) } };
  const one = direct(outcome, "") as any;
  assert(!("dropped" in one.data), "undefined field absent on 1-RT, as after the crossing");
  assertEq(one.data.when, "1970-01-01T00:00:00.000Z", "Date is text on 1-RT, as after the crossing");
  assertEq(one, crossing(outcome, ""), "non-JSON values: 1-RT equals 2-RT");
}
// --- Keys: a route's result holds only the keys a phase reads ----------
{
  const entry: RouteEntry = {
    method: "get", pattern: "/things/:id", operation: "get_thing", query_params: [],
  };
  const refusal = (returned: object): string => {
    try {
      runRoute(entry, () => returned as RouteOutcome, "get", `/things/${uuid_a}`, "", context);
    } catch (e: any) {
      return String(e.message);
    }
    return "";
  };
  // The two it reads, together and alone.
  assertEq(refusal({ id: uuid_a, data: { a: 1 } }), "", "id and data");
  assertEq(refusal({ id: uuid_a }), "", "id alone");
  assertEq(refusal({ data: {} }), "", "data alone");
  // `params`, deleted: a route passes on its id and data, nothing else.
  assertEq(refusal({ id: uuid_a, params: { tab: "x" } }),
    "[route] .get_thing: route returned `params`, which nothing reads: a route returns " +
    "`id`, `data`", "params refused");
  assertEq(refusal({}), "", "none");
  // `body`, the key's old name: told that a route returns `data`.
  assertEq(refusal({ id: uuid_a, body: { a: 1 } }),
    "[route] .get_thing: route returned `body`: a route returns the action's data as " +
    "`data` (`req.body` is the request's own)", "body refused, naming data");
  // A misspelling: the key, and the keys that are read.
  assertEq(refusal({ id: uuid_a, Data: { a: 1 } }),
    "[route] .get_thing: route returned `Data`, which nothing reads: a route returns " +
    "`id`, `data`", "Data refused, naming the keys read");
  // `data` is an object, or left out: anything else is refused.
  assertEq(refusal({ data: undefined }), "", "data left out as undefined");
  assertEq(refusal({ data: Object.create(null) }), "", "data with no prototype");
  for (const [what, data] of [
    ["null", null], ["an array", [1]], ["a string", "x"], ["a number", 0],
    ["false", false], ["a Date", new Date(0)],
  ] as Array<[string, unknown]>) {
    const said = refusal({ data });
    assert(said.startsWith("[route] .get_thing: route returned `data` that is not an object"),
      `data ${what} refused: ${said}`);
  }
  // A key it inherits is not its own: not refused.
  assertEq(refusal(Object.create({ inherited: 1 })), "", "an inherited key is not the route's");
}

// --- Routes like the example app's: 1-RT input equals 2-RT input ---------
function sameOnBothPaths(
  name: string, entry: RouteEntry, routeFn: RouteFunction,
  method: string, path: string, body: string, expected: { id: string; data: unknown } | null,
): void {
  const outcome = runRoute(entry, routeFn, method, path, body, context);
  if (expected === null) {
    assert(outcome === null, `${name}: declined`);
    return;
  }
  assert(outcome !== null, `${name}: accepted`);
  assertEq(direct(outcome!, body), expected, `${name}: handler input`);
  assertEq(direct(outcome!, body), crossing(outcome!, body), `${name}: 1-RT equals 2-RT`);
}

// A route that returns no `data`: `ctx.data` is `{}`, not the request's
// body (the request body is passed on to the helpers, so a fallback to
// it, put back, fails here).
sameOnBothPaths(
  "no data, a body sent", { method: "post", pattern: "/things/:id", operation: "touch",
    query_params: [] },
  ((req) => ({ id: req.params.id })) as RouteFunction,
  "post", `/things/${uuid_a}`, "{\"name\":\"sent\"}", { id: uuid_a, data: {} },
);

// create_product takes its id from the request's body, not the path.
sameOnBothPaths(
  "create_product",
  { method: "post", pattern: "/products", operation: "create_product", query_params: [] },
  create_product.route as RouteFunction,
  "post", "/products", JSON.stringify({ id: uuid_a, name: "Widget", price_cents: 100 }),
  { id: uuid_a, data: { id: uuid_a, name: "Widget", description: "", price_cents: 100, inventory: 0 } },
);
sameOnBothPaths(
  "create_product without a name",
  { method: "post", pattern: "/products", operation: "create_product", query_params: [] },
  create_product.route as RouteFunction,
  "post", "/products", JSON.stringify({ id: uuid_a }), null,
);

// transfer_inventory builds a data field from a path param.
sameOnBothPaths(
  "transfer_inventory",
  {
    method: "post", pattern: "/products/:id/transfer-inventory/:sub_id",
    operation: "transfer_inventory", query_params: [],
  },
  transfer_inventory.route as RouteFunction,
  "post", `/products/${uuid_a}/transfer-inventory/${uuid_b}`, JSON.stringify({ quantity: 3 }),
  { id: uuid_a, data: { target_id: uuid_b, quantity: 3 } },
);
sameOnBothPaths(
  "transfer_inventory of nothing",
  {
    method: "post", pattern: "/products/:id/transfer-inventory/:sub_id",
    operation: "transfer_inventory", query_params: [],
  },
  transfer_inventory.route as RouteFunction,
  "post", `/products/${uuid_a}/transfer-inventory/${uuid_b}`, JSON.stringify({ quantity: 0 }), null,
);

// GET /products is two operations; the query string decides.
const list_entry: RouteEntry = {
  method: "get", pattern: "/products", operation: "list_products", query_params: ["q", "cursor"],
};
const search_entry: RouteEntry = {
  method: "get", pattern: "/products", operation: "search_products", query_params: ["q"],
};
sameOnBothPaths(
  "list_products", list_entry, list_products.route as RouteFunction,
  "get", "/products", "", { id: "0".repeat(32), data: {} },
);
sameOnBothPaths(
  "list_products with ?q=", list_entry, list_products.route as RouteFunction,
  "get", "/products?q=widget", "", null,
);
sameOnBothPaths(
  "search_products", search_entry, search_products.route as RouteFunction,
  "get", "/products?q=widget", "", { id: "0".repeat(32), data: { query: "widget" } },
);
sameOnBothPaths(
  "search_products without ?q=", search_entry, search_products.route as RouteFunction,
  "get", "/products", "", null,
);

// --- The server's own prefetch is refused when `route` calls for other parameters ---
//
// The server builds its parameters in Zig (assemble_query_params in
// framework/server.zig). `serverParamsFor` writes the same bytes by
// hand, from the layout in the protocol guide, so that this test does
// not compare the function under test with itself.

const text = (value: string): number[] =>
  [0x03, value.length >> 8, value.length & 0xff, ...new TextEncoder().encode(value)];
const integer = (value: number): number[] => {
  const bytes = new Uint8Array(8);
  new DataView(bytes.buffer).setBigInt64(0, BigInt(value), true);
  return [0x01, ...bytes];
};
const serverParams = (...queries: number[][][]): Uint8Array =>
  new Uint8Array([queries.length, ...queries.flatMap((query) => [query.length, ...query.flat()])]);

const scratch = new Uint8Array(1024);
const product_id = "aabbccdd11223344aabbccdd11223344";
/** The message a handler's own prefetch is given, at the operation's time. */
const routed = (id: string, data: unknown) => ({ id, data, ...context });
const by_id: PrefetchQuerySpec[] = [{ params: [{ source: "id" }] }];

// The id is the path's: what the server used is what `route` returned.
assert(
  prefetchParamsMatch(by_id, routed(product_id, {}), serverParams([text(product_id)]), scratch),
  "prefetch params: id from the path matches",
);
// `route` took the id from the body; the server used the path's (zero).
assert(
  !prefetchParamsMatch(by_id, routed(product_id, {}), serverParams([text("0".repeat(32))]), scratch),
  "prefetch params: a different id is refused",
);
// A literal and a body field, over two queries.
const two_queries: PrefetchQuerySpec[] = [
  { params: [{ source: "id" }, { source: "literal_int", value: 50 }] },
  { params: [{ source: "body_field", field: "target_id" }] },
];
assert(
  prefetchParamsMatch(
    two_queries, routed(product_id, { target_id: "t1" }),
    serverParams([text(product_id), integer(50)], [text("t1")]), scratch,
  ),
  "prefetch params: literal and body field match",
);
// `route` renamed the field: the server found nothing under that name
// in the request and stopped, so it sent one parameter fewer.
assert(
  !prefetchParamsMatch(
    two_queries, routed(product_id, { target_id: "t1" }),
    serverParams([text(product_id), integer(50)], []), scratch,
  ),
  "prefetch params: a parameter the server could not find is refused",
);
// The server binds a body field as text; a number in `route`'s data is
// an integer to the handler's own prefetch. Different rows in SQLite.
assert(
  !prefetchParamsMatch(
    two_queries, routed(product_id, { target_id: 7 }),
    serverParams([text(product_id), integer(50)], [text("7")]), scratch,
  ),
  "prefetch params: text where the handler would pass a number is refused",
);
// A field `route` did not return is undefined to the handler's prefetch,
// which `db.query` refuses. The NULL the server sent for it is no match:
// the prefetch runs, and says so. So is an object, which SQL has no
// value for. A field that `route` gave as null is NULL.
const nulled = serverParams([text(product_id), integer(50)], [[0x05]]);
for (const [what, data, matches] of [
  ["a missing body field", {}, false],
  ["an object", { target_id: {} }, false],
  ["null", { target_id: null }, true],
] as const) {
  assertEq(prefetchParamsMatch(two_queries, routed(product_id, data), nulled, scratch), matches,
    `prefetch params: the server's NULL for ${what}`);
}
// An array of ids, as JSON text.
const by_items: PrefetchQuerySpec[] = [
  { params: [{ source: "body_json_array", field: "items", subfield: "product_id" }] },
];
assert(
  prefetchParamsMatch(
    by_items, routed("0".repeat(32), { items: [{ product_id: "a" }, { product_id: "b" }] }),
    serverParams([text('["a","b"]')]), scratch,
  ),
  "prefetch params: JSON array of a subfield matches",
);
// The operation's time, `ctx.now`: the server wrote it as an integer,
// the number the handler's prefetch passes. Any other time is refused:
// the rows would be for another moment.
const by_now: PrefetchQuerySpec[] = [{ params: [{ source: "now" }] }];
assert(
  prefetchParamsMatch(by_now, routed(product_id, {}), serverParams([integer(now)]), scratch),
  "prefetch params: the operation's time matches",
);
assert(
  !prefetchParamsMatch(by_now, routed(product_id, {}), serverParams([integer(now - 1)]), scratch),
  "prefetch params: another time is refused",
);
// Who is asking, `ctx.visitor` and `ctx.user`: the server wrote each as
// text, the 32 hex characters; nobody signed in is NULL.
const by_identity: PrefetchQuerySpec[] = [{ params: [{ source: "visitor" }, { source: "user" }] }];
assert(
  prefetchParamsMatch(
    by_identity, routed(product_id, {}), serverParams([text(visitor), text(user)]), scratch,
  ),
  "prefetch params: the visitor and the user match",
);
assert(
  prefetchParamsMatch(
    by_identity, { id: product_id, data: {}, now, visitor, user: null },
    serverParams([text(visitor), [0x05]]), scratch,
  ),
  "prefetch params: nobody signed in is NULL",
);
assert(
  !prefetchParamsMatch(
    by_identity, routed(product_id, {}), serverParams([text(visitor), [0x05]]), scratch,
  ),
  "prefetch params: another user is refused",
);
// No queries at all: one byte, the count.
assert(
  prefetchParamsMatch([], routed(product_id, {}), serverParams(), scratch),
  "prefetch params: an operation with no queries matches",
);
// Truncated or over-long server bytes never match.
assert(
  !prefetchParamsMatch(by_id, routed(product_id, {}), serverParams([text(product_id)]).subarray(0, 20), scratch),
  "prefetch params: truncated parameters are refused",
);
// Parameters that do not fit the scratch buffer are refused, not cut.
assert(
  expectedParams(by_id, routed(product_id, {}), new Uint8Array(8)) === -1,
  "prefetch params: an expected list that does not fit is a difference",
);

// A count the server cannot write in its one byte is not what it sent:
// 256 parameters are a difference, never a count of 0.
assert(
  expectedParams([{ params: new Array(256).fill({ source: "literal_int", value: 1 }) }],
    routed(product_id, {}), new Uint8Array(4096)) === -1,
  "prefetch params: 256 parameters of one query are a difference, not a count of 0",
);
assert(
  expectedParams(new Array(256).fill({ params: [] }), routed(product_id, {}), new Uint8Array(4096)) === -1,
  "prefetch params: 256 queries are a difference, not a count of 0",
);

// The room a text parameter takes is its UTF-8 bytes, exactly: a value
// that fits the buffer to the byte is written, one byte more is not.
// [query_count][param_count][tag][length: u16] is 5 bytes before it.
const by_name: PrefetchQuerySpec[] = [{ params: [{ source: "body_field", field: "name" }] }];
const textUtf8 = (value: string): number[] => {
  const bytes = new TextEncoder().encode(value);
  return [0x03, bytes.length >> 8, bytes.length & 0xff, ...bytes];
};
for (const [what, name, bytes] of [
  ["ASCII", "a".repeat(1000), 1000],
  // Two bytes a character, and a lone surrogate, which the writer
  // (a TextEncoder) encodes as U+FFFD: 3 bytes.
  ["two-byte characters and a lone surrogate", "\u00e9".repeat(300) + "\ud800", 603],
] as const) {
  const expected = serverParams([textUtf8(name)]);
  assertEq(expected.length, 5 + bytes, `prefetch params: ${what}: the bytes counted by hand`);
  const exact = new Uint8Array(5 + bytes);
  assertEq(expectedParams(by_name, routed(product_id, { name }), exact), 5 + bytes,
    `prefetch params: ${what} that fits the buffer exactly is written`);
  assertEq([...exact], [...expected], `prefetch params: ${what}: the bytes the server writes`);
  assert(prefetchParamsMatch(by_name, routed(product_id, { name }), expected, exact),
    `prefetch params: ${what} that fits the buffer exactly matches`);
  assertEq(expectedParams(by_name, routed(product_id, { name }), new Uint8Array(4 + bytes)), -1,
    `prefetch params: ${what} one byte over the buffer is a difference`);
}
// Text longer than its length can say is never what the server sent.
assertEq(expectedParams(by_name, routed(product_id, { name: "a".repeat(0x10000) }),
  new Uint8Array(0x10000 + 16)), -1, "prefetch params: text of 65536 bytes is a difference");

console.log(`route_request_test: ${passed} assertions passed`);
