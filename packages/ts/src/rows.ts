// The objects a handler and a worker read rows from: a row of a query,
// and `ctx.prefetched`, the results of a prefetch by name.
//
// Reading a name such an object does not have throws. In JavaScript a
// property that is not there reads as undefined, so a misspelt column
// went on as a value: a page that printed "undefined", an `if` that took
// the wrong branch. What columns a query returns is fixed by its SQL,
// and what a prefetch returns by its source, so a name that is not one
// of them is a mistake, never "no value": no value is null.
//
// The object itself is an ordinary one, its names its own properties. The
// check is its prototype, a Proxy: the language asks a prototype only
// for what an object does not have, so reading a column that exists
// never reaches it and costs nothing. What the prototype answers:
//
// - a name every object has (`toString`, `constructor`): Object's;
// - `then` and `toJSON`: undefined. `await` and a promise that resolves
//   with a row read the one, `JSON.stringify` the other, to learn
//   whether a value is of their kind;
// - a symbol: Object's. The language and its libraries ask by symbol
//   what an object is (`Symbol.iterator`, node's inspect);
// - anything else throws.
//
// `"name" in row` and `Object.hasOwn(row, "name")` ask without reading,
// and are how code that serves several queries says so. A copy
// (`{ ...row }`, `structuredClone`) is an ordinary object, unchecked.

/// The most prototypes kept, one for each list of names seen under each
/// title. A project has a few hundred queries at most; a worker may
/// build SQL as it runs, so there is a bound: past it they are all let
/// go, and made again as they are met.
const prototypes_max = 1024;
const prototypes = new Map<string, object>();
/// Every prototype made here, for `checkedIs`.
const prototypesMade = new WeakSet<object>();

/// The most characters of the names an error lists: with what names the
/// row before them, and the line after, within the `failure_text_max`
/// (1024 bytes) that reaches the server's log.
const names_shown_max = 400;

/// What an object of checked names is, for the error a wrong one gets.
export interface Checked {
  /// The object, as the error's first words: `the row of "order"`.
  what: string;
  /// What its names are: "column".
  noun: string;
}

/// Give `object`, an ordinary object whose own properties are `names`,
/// the prototype that refuses any other. The prototype is set once the
/// object is whole: a property added to an object asks its prototype
/// first, and a Proxy is slow to say. Objects of one query share a
/// prototype, so an engine sees one shape at a handler's `row.name`.
export function checkedMake(object: object, prototype: object): void {
  Object.setPrototypeOf(object, prototype);
}

/// The prototype of the objects `checked` describes, whose names are
/// `names`: kept, so that the next request's rows have the same one.
export function checkedPrototype(checked: Checked, names: readonly string[]): object {
  const key = `${checked.what}\n${names.join("\n")}`;
  const kept = prototypes.get(key);
  if (kept !== undefined) return kept;
  if (prototypes.size === prototypes_max) prototypes.clear();
  const made = prototypeMake(checked, names);
  prototypes.set(key, made);
  prototypesMade.add(made);
  return made;
}

/// Whether `value` is an object made here: ordinary in all but its
/// prototype. For what refuses an object of a class (`page.run`'s
/// values).
export function checkedIs(value: object): boolean {
  const prototype = Object.getPrototypeOf(value);
  return prototype !== null && prototypesMade.has(prototype);
}

function prototypeMake(checked: Checked, names: readonly string[]): object {
  const { what, noun } = checked;
  // Its target is Object's prototype, for what it has.
  const handler: ProxyHandler<object> = {
    get(target, name, receiver) {
      if (typeof name === "symbol" || name in target) return Reflect.get(target, name, receiver);
      if (name === "then" || name === "toJSON") return undefined;
      const error = new Error(
        `${what} has no ${noun} ${JSON.stringify(name)}; it has ${namesShown(names)}`);
      // The stack starts at the line that read it.
      Error.captureStackTrace?.(error, handler.get);
      throw error;
    },
    // Between the object and Object's prototype, as an ordinary object
    // has none: `row instanceof Object` is true.
    getPrototypeOf: () => Object.prototype,
  };
  return new Proxy(Object.prototype, handler);
}

function namesShown(names: readonly string[]): string {
  if (names.length === 0) return "none";
  const list = names.join(", ");
  return list.length <= names_shown_max ? list : `${list.slice(0, names_shown_max)}...`;
}
