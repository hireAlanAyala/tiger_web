// rows.ts: a row and `ctx.prefetched` refuse a name they do not have,
// and are ordinary objects to everything else that reads them.
//
// The rows are read by `readRowSet` from the bytes the server writes, as
// a handler's and a worker's are. That each of them reaches a handler, a
// render and a worker is tested with the whole sidecar
// (sidecar_limits_test.ts) and the worker host (worker_host_test.ts).
//
// Run: npx tsx packages/ts/test/rows_test.ts

import nodeAssert from "node:assert";
import { Console } from "node:console";
import { Writable } from "node:stream";
import { inspect, isDeepStrictEqual } from "node:util";
import { prefetchedRead } from "../src/answer.ts";
import { pageMake, pageSeal } from "../src/items.ts";
import { columns_max, TypeTag } from "../src/protocol_generated.ts";
import { checkedIs, checkedPrototype } from "../src/rows.ts";
import { readRowSet } from "../src/serde.ts";

let failed = 0;
function check(name: string, ok: boolean, detail: unknown = ""): void {
  if (ok) {
    console.log(`  ${name}: OK`);
  } else {
    failed += 1;
    console.error(`  ${name}: FAILED ${detail}`);
  }
}

type Cell = null | number | string;

/** A row set as the server writes it (the top of serde.ts, readRowSet). */
function rowSet(columns: string[], rows: Cell[][]): Buffer {
  const parts: Buffer[] = [];
  const u16 = (n: number) => { const b = Buffer.alloc(2); b.writeUInt16BE(n); parts.push(b); };
  u16(columns.length);
  for (const name of columns) { u16(Buffer.byteLength(name)); parts.push(Buffer.from(name)); }
  const count = Buffer.alloc(4);
  count.writeUInt32BE(rows.length);
  parts.push(count);
  for (const row of rows) for (const cell of row) {
    if (cell === null) {
      parts.push(Buffer.from([TypeTag.null]));
    } else if (typeof cell === "number") {
      const b = Buffer.alloc(9);
      b[0] = TypeTag.integer;
      b.writeBigInt64LE(BigInt(cell), 1);
      parts.push(b);
    } else {
      parts.push(Buffer.from([TypeTag.text]));
      u16(Buffer.byteLength(cell));
      parts.push(Buffer.from(cell));
    }
  }
  return Buffer.concat(parts);
}

function read(columns: string[], rows: Cell[][], what?: string): any[] {
  const bytes = rowSet(columns, rows);
  return readRowSet(new DataView(bytes.buffer, bytes.byteOffset, bytes.length), 0, what).result.rows;
}

function thrown(run: () => unknown): Error | null {
  try { run(); } catch (e: any) { return e; }
  return null;
}

const make = (): any => read(["id", "maybe"], [[7, null]], 'the row of "order"')[0];
const row = make();
const plain = { id: 7, maybe: null };

// --- What is refused ---
{
  const words = 'the row of "order" has no column "idd"; it has id, maybe';
  const error = thrown(() => row.idd);
  check("a column that is not there: the words", error?.message === words, error?.message);
  check("its stack begins at the line that read it",
    /^\s+at .*rows_test\.ts/.test(error?.stack?.split("\n")[1] ?? ""), error?.stack);
  check("read with brackets", thrown(() => row["idd"])?.message === words);
  check("in an if", thrown(() => { if (row.idd) return 1; })?.message === words);
  check("with ?. and ??", thrown(() => row?.idd ?? 1)?.message === words);
  check("destructured", thrown(() => { const { idd } = row; return idd; })?.message === words);
  check("destructured with a default",
    thrown(() => { const { idd = 1 } = row; return idd; })?.message === words);
  check("a number", /has no column "0"/.test(thrown(() => row[0])?.message ?? ""));
  check("again, once made: the error is not a one-off", thrown(() => row.idd) !== null);
  const list = read(["id"], [[1], [2]], 'a row of "items"');
  check("every row of a list", list.every((item) =>
    thrown(() => item.total)?.message === 'a row of "items" has no column "total"; it has id'));
  const wide = read(Array.from({ length: columns_max }, (_, i) => `a_column_of_a_long_name_${i}`),
    [Array(columns_max).fill(1)]);
  const long = thrown(() => wide[0].nope)?.message ?? "";
  check("a long list of columns is cut, and fits the server's log line",
    long.endsWith("...") && long.length < 600 && long.includes("a_column_of_a_long_name_0, "), long);
}

// --- What is not ---
check("a column", row.id === 7);
check("a NULL column is null", row.maybe === null);
check("`in` asks without reading", !("idd" in row) && "id" in row && "maybe" in row);
check("Object.hasOwn too", !Object.hasOwn(row, "idd") && Object.hasOwn(row, "maybe"));
check("Object.keys, values, entries",
  isDeepStrictEqual([Object.keys(row), Object.values(row), Object.entries(row)],
    [["id", "maybe"], [7, null], [["id", 7], ["maybe", null]]]));
{
  const names: string[] = [];
  for (const name in row) names.push(name);
  check("for in: its columns only", isDeepStrictEqual(names, ["id", "maybe"]));
}
check("JSON.stringify", JSON.stringify({ row, rows: [row] }) ===
  '{"row":{"id":7,"maybe":null},"rows":[{"id":7,"maybe":null}]}');
check("a copy by spread is an ordinary object",
  isDeepStrictEqual({ ...row, more: 1 }, { ...plain, more: 1 }) && ({ ...row } as any).idd === undefined);
check("the rest of a destructuring", (() => {
  const { id, ...rest } = row;
  return id === 7 && isDeepStrictEqual(rest, { maybe: null });
})());
check("destructuring with a default, of a column",
  (() => { const { id = 1, maybe = 2 } = row; return id === 7 && maybe === null; })());
check("structuredClone", isDeepStrictEqual(structuredClone(row), plain));
check("Object.assign", isDeepStrictEqual(Object.assign({}, row), plain));
check("a method every object has", row.toString() === "[object Object]" &&
  row.hasOwnProperty("id") && row.constructor === Object && `${row}` === "[object Object]");
check("instanceof Object", row instanceof Object);
check("symbols", row[Symbol.iterator] === undefined && row[Symbol.toStringTag] === undefined &&
  row[Symbol("own")] === undefined);
check("spread as a list is still the language's refusal",
  thrown(() => [...row]) instanceof TypeError);
check("inspect", inspect(row) === inspect(plain) && inspect([row], { showHidden: true }) !== "");
{
  let text = "";
  const out = new Writable({ write(chunk, _e, done) { text += chunk; done(); } });
  const logged = new Console(out);
  logged.log(row); logged.log("%o %O %j %s", row, row, row, row); logged.dir(row); logged.table([row]);
  check("console.log, dir, table", text.startsWith("{ id: 7, maybe: null }\n"), text);
}
check("assert.deepEqual, both ways", thrown(() => {
  nodeAssert.deepEqual(row, plain); nodeAssert.deepEqual(plain, row);
  nodeAssert.deepEqual(row, make()); nodeAssert.deepStrictEqual(row, make());
}) === null);
check("assert.deepEqual sees a difference",
  thrown(() => nodeAssert.deepEqual(row, { id: 8, maybe: null })) instanceof nodeAssert.AssertionError);
{
  const same = await row;
  check("await", same === row);
  check("a promise resolved with it", await Promise.resolve(row) === row &&
    await (async () => row)() === row);
}
check("a name given to it is read after",
  (() => { const own = make(); own.label = "x"; return own.label === "x" && own.id === 7; })());
check("a column may be deleted, and is then not there",
  (() => { const own = make(); delete own.maybe; return thrown(() => own.maybe) !== null; })());
check("frozen and sealed", Object.isFrozen(Object.freeze(make())));
{
  // A column named as something every object has is the column.
  const names = ["constructor", "toString", "__proto__", "then", "toJSON", "hasOwnProperty"];
  const [odd] = read(names, [[1, 2, 3, 4, 5, 6]]);
  check("columns named like an object's own", names.every((name, i) => odd[name] === i + 1) &&
    isDeepStrictEqual(Object.keys(odd), names));
  check("and a misspelt one beside them", thrown(() => odd.nope) !== null);
  check("JSON.stringify of them", JSON.stringify(odd).includes('"__proto__":3'));
}

// --- What the SDK takes a row for ---
{
  const page = pageMake();
  page.run("console.log(id)", row);
  page.sig(read(["count"], [[3]])[0]);
  const items = JSON.stringify(pageSeal(page));
  check("page.run and page.sig take a row as their values",
    items.includes('\\"id\\":7') && items.includes('\\"count\\":3'), items);
  check("an object of a class is still not a row", !checkedIs(new Date()) && !checkedIs(plain) &&
    !checkedIs(Object.create(null)));
}

// --- ctx.prefetched ---
{
  const args = Buffer.concat([
    Buffer.from([3]), rowSet(["id"], [[1]]), rowSet(["id"], []), rowSet(["id"], [[1], [2]]),
  ]);
  const prefetched: any = prefetchedRead(args, 0, "save", [
    { key: "order", mode: "query" }, { key: "gone", mode: "query" }, { key: "lines", mode: "queryAll" },
  ]);
  check("its queries", prefetched.order.id === 1 && prefetched.gone === null &&
    prefetched.lines.length === 2);
  const words = 'ctx.prefetched has no query "ordr"; it has order, gone, lines';
  check("a query that is not there", thrown(() => prefetched.ordr)?.message === words,
    thrown(() => prefetched.ordr)?.message);
  check("in an if", thrown(() => { if (!prefetched.ordr) return "not_found"; })?.message === words);
  check("the row it holds, named by its query",
    thrown(() => prefetched.order.idd)?.message === 'the row of "order" has no column "idd"; it has id');
  check("a row of a list, named by its query", thrown(() => prefetched.lines[1].idd)?.message ===
    'a row of "lines" has no column "idd"; it has id');
  const none: any = prefetchedRead(Buffer.from([0]), 0, "save", []);
  check("a prefetch of no query", thrown(() => none.order)?.message ===
    'ctx.prefetched has no query "order"; it has none');
}

// --- One prototype for one query's rows ---
check("the rows of one query share a prototype",
  Object.getPrototypeOf(make()) === Object.getPrototypeOf(make()));
{
  const names = ["id"];
  const first = checkedPrototype({ what: "the row of a query of its own", noun: "column" }, names);
  for (let i = 0; i < 3000; i++) checkedPrototype({ what: `q${i}`, noun: "column" }, names);
  const again = checkedPrototype({ what: "the row of a query of its own", noun: "column" }, names);
  check("they are bounded: let go and made again", first !== again);
  check("a row of one let go still refuses", thrown(() => row.idd) !== null && checkedIs(row));
}

if (failed > 0) {
  console.error(`${failed} FAILED`);
  process.exit(1);
}
console.log("rows: all passed");
