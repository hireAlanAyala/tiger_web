// What is said when a handler file does not load (src/load_failure.ts):
// the real loader's failures, each with the developer's own file and line.
//
// Each case is a project in a directory of its own, as a build leaves it:
// the handlers, their copy in tigerweb/run/, and the generated module that
// imports the copy, loaded by a process of its own (a module that failed
// stays failed in the process that loaded it).
//
// Run: npx tsx packages/ts/test/load_failure_test.ts
//   npx tsx packages/ts/test/load_failure_test.ts load <genPath>
//   is what each case runs: the line the sidecar would say.

import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { generatedLoad } from "../src/dispatch.js";
import { load_failure_size_max, startFailureSay } from "../src/load_failure.js";

if (process.argv[2] === "load") {
  try {
    await generatedLoad(process.argv[3]);
    startFailureSay("loaded");
  } catch (e: any) {
    startFailureSay(e.message);
  }
  process.exit(0);
}

let failed = 0;
function check(name: string, ok: boolean, got: string) {
  console.log(`  ${name}: ${ok ? "OK" : `FAIL\n${got}`}`);
  if (!ok) failed += 1;
}

const self = fileURLToPath(import.meta.url);
// A path from one file to another, built: tidy reads a quoted relative
// path in a .ts file as an import of this repository's.
const here = "." + "/";

interface Case {
  /** The handler file, src/a.ts. */
  source: string;
  /** Other files, from the project's directory; those in src/ and lib/
   *  are copied too. */
  files?: Record<string, string>;
  /** After the copy is made. */
  after?: (project: string) => void;
}

function said({ source, files = {}, after }: Case, env: Record<string, string> = {}): string {
  const project = mkdtempSync(join(tmpdir(), "tigerweb-load-test-"));
  const write = (path: string, text: string) => {
    mkdirSync(dirname(join(project, path)), { recursive: true });
    writeFileSync(join(project, path), text);
  };
  try {
    write("package.json", JSON.stringify({ type: "module", dependencies: { listed: "1" } }));
    for (const [path, text] of Object.entries({ "src/a.ts": source, ...files })) {
      write(path, text);
      if (/^(src|lib)\//.test(path)) write(`tigerweb/run/${path}`, text);
    }
    write("tigerweb/handlers.generated.ts", `import { a } from "${here}run/src/a.ts";\nexport { a };\n`);
    after?.(project);
    const run = spawnSync(process.execPath, [
      "--import", "tsx", self, "load", join(project, "tigerweb/handlers.generated.ts"),
    ], { encoding: "utf8", env: { ...process.env, TIGERWEB_START_FAILURE: undefined, ...env } });
    return run.stderr;
  } finally {
    rmSync(project, { recursive: true });
  }
}

const why_whole = " = why: the process that runs your handlers loads every file they are in " +
  "before it answers a request, so one that does not load stops them all\n";
const why_thrown = " = why: code outside a file's functions runs once, as the file loads, " +
  "before any request is answered; what it throws stops all your handlers\n" +
  "PAD = help: give it what it needs (an environment variable, a file), or move it into the " +
  "function that uses it\n";

/** The text is `expected`, whole. `PAD` is the last place's margin. */
function is(name: string, of: Case, expected: string, pad = "  ") {
  const got = said(of);
  const want = expected.replaceAll("PAD", pad.slice(1));
  check(name, got === want, `--- got\n${got}--- expected\n${want}`);
}

// A type and an interface above, which the loader takes out: the line is
// the source's, not the compiled code's.
const above = "export interface Row {\n  id: string;\n}\nexport const a = 1;\n";

console.log("a syntax error the build's parser takes:");
is("declared twice", { source: `${above}const count = 1;\nconst count = 2;\n` },
  'error: a handler file is not valid JavaScript: The symbol "count" has already been declared\n' +
  " --> src/a.ts:6:7\n  |\n5 | const count = 1;\n6 | const count = 2;\n" +
  '  |       ^ The symbol "count" has already been declared\n  |\n' + "PAD" + why_whole +
  "PAD = help: fix it there and save. The build reads each statement by itself, so an error " +
  "such as this one is found only when the file loads\n", "  ");
{
  const got = said({ source: `${above}export const r = /(/;\n` });
  check("a regular expression, which only the engine refuses",
    got.startsWith("error: a handler file is not valid JavaScript: Invalid regular expression") &&
    got.includes(" --> src/a.ts:5:18\n") && got.includes("  |                  ^^^ does not compile\n"),
    got);
}

console.log("an import:");
is("a package that is not installed", {
  source: `${above}// import x from "left-pad-not";\nimport pad from "left-pad-not/sub";\nconsole.log(pad);\n`,
}, "error: a handler file imports a package that is not installed: left-pad-not\n" +
  ' --> src/a.ts:6:17\n  |\n5 | // import x from "left-pad-not";\n' +
  '6 | import pad from "left-pad-not/sub";\n' +
  "  |                 ^^^^^^^^^^^^^^^^^^ `left-pad-not` is not in node_modules/\n  |\nPAD" + why_whole +
  "PAD = help: run `npm install left-pad-not` in the project's directory; if the name is " +
  "misspelt, correct the import\n");
{
  const got = said({ source: `${above}import x from "listed";\nconsole.log(x);\n` });
  check("one package.json lists: npm install",
    got.includes(" --> src/a.ts:5:15\n") && got.includes("run `npm install` in the project's"), got);

  const builtin = said({ source: `${above}import x from "node:fss";\nconsole.log(x);\n` });
  check("a module Node does not have",
    builtin.startsWith("error: a handler file imports a module Node does not have: node:fss\n") &&
    builtin.includes(" --> src/a.ts:5:15\n"), builtin);

  const name = said({
    source: `${above}import {\n  gone } from "${here}b.ts";\nconsole.log(gone);\n`,
    files: { "src/b.ts": "export const b = 1;\n" },
  });
  check("a name its module does not export",
    name.startsWith("error: a handler file imports a name its module does not export: gone\n") &&
    name.includes(" --> src/a.ts:6:3\n") && name.includes("\n  |   ^^^^ The requested"), name);

  const inside = said({
    source: `${above}import "outer";\n`,
    files: {
      "node_modules/outer/package.json": '{"type":"module","main":"i.js"}',
      "node_modules/outer/i.js": 'import "inner-not";\n',
    },
  });
  check("an import inside a package: the project's import of it",
    inside.includes("Cannot find package 'inner-not'") &&
    inside.includes(" --> src/a.ts:5:8\n"), inside);

  const copy = said({
    source: `${above}import { b } from "${here}b.ts";\nconsole.log(b);\n`,
    files: { "src/b.ts": "export const b = 1;\n" },
    after: (project) => rmSync(join(project, "tigerweb/run/src/b.ts")),
  });
  check("a file no longer in the copy",
    copy.startsWith("error: a handler file's import cannot be loaded: Cannot find module " +
      "'src/b.ts' imported from src/a.ts\n") && copy.includes(" --> src/a.ts:5:19\n"), copy);
}

console.log("a throw:");
is("in the file's own code", {
  source: `${above}\n\n\n\n\nthrow new Error("DATABASE_KEY is not set");\n`,
}, "error: a handler file threw as it loaded: Error: DATABASE_KEY is not set\n" +
  '  --> src/a.ts:10:7\n   |\n10 | throw new Error("DATABASE_KEY is not set");\n' +
  "   |       ^ thrown here\n   |\nPAD" + why_thrown, "   ");
is("in a helper, called as the file loads", {
  source: `import { boom } from "${here}../lib/b.ts";\n${above}boom();\n`,
  files: { "lib/b.ts": "export function boom() {\n  throw new TypeError(\"no\");\n}\n" },
}, "error: a handler file threw as it loaded: TypeError: no\n" +
  ' --> lib/b.ts:2:9\n  |\n1 | export function boom() {\n2 |   throw new TypeError("no");\n' +
  "  |         ^ thrown here\n  |\n" +
  " --> src/a.ts:6:1\n  |\n5 | export const a = 1;\n6 | boom();\n" +
  "  | ^ called from here, as the file loads\n  |\nPAD" + why_thrown);
{
  const value = said({
    source: `import "${here}b.ts";\n${above}`,
    files: { "src/b.ts": "throw 5;\n" },
  });
  check("no Error, so no line: the file that threw it, not its importer",
    value.startsWith("error: a handler file threw as it loaded: 5, not an Error\n --> src/b.ts\n"),
    value);

  const inside = said({
    source: `${above}import "bad";\n`,
    files: {
      "node_modules/bad/package.json": '{"type":"module","main":"i.js"}',
      "node_modules/bad/i.js": 'throw new Error("inner");\n',
    },
  });
  check("inside a package: the project's import of it",
    inside.includes(" --> src/a.ts:5:8\n") &&
    inside.includes("thrown as this package loaded, at node_modules/bad/i.js:1:7\n"), inside);

  const lines = said({
    source: `${above}throw new Error("one\\ntwo", { cause: new Error("three") });\n`,
  });
  check("a message of two lines, and a cause: both whole",
    lines.startsWith("error: a handler file threw as it loaded: Error: one\n") &&
    lines.includes("\n  = thrown: one\n    two\n  = cause: Error: three\n"), lines);

  const long = said({ source: `${above}throw new Error("é".repeat(1e6) + "\\n" + "é".repeat(1e6));\n` });
  check("a message of megabytes: cut",
    Buffer.byteLength(long) <= load_failure_size_max + 1 && long.includes(" [cut]") &&
    !long.includes("\ufffd") && long.includes(" --> src/a.ts:5:7\n"), long.slice(0, 500));
}

console.log("the project's file is not the copy's:");
{
  // Written over in the copy, the project's own as old as it was.
  const source = `${above}throw new Error("x");\n`;
  const rewritten = said({
    source,
    after: (project) => {
      writeFileSync(join(project, "tigerweb/run/src/a.ts"), `${above}throw new Error( "x");\n`);
      utimesSync(join(project, "src/a.ts"), 1, 1);
    },
  });
  check("a line the build rewrote: the place, and no line of source",
    rewritten.includes("\n --> src/a.ts:5: thrown here\n") && !rewritten.includes("5 |"), rewritten);

  // Until the next build is done the same failure reads the same.
  const saved = said({
    source,
    after: (project) => {
      writeFileSync(join(project, "src/a.ts"), `${above}// saved since\n`);
      utimesSync(join(project, "src/a.ts"), 4e9, 4e9);
    },
  });
  check("saved since the build: what was loaded", saved === said({ source }) &&
    saved.includes('5 | throw new Error("x");\n'), saved);

  // A save in place, read between its truncation and its time: empty,
  // as old as it was. Not a line the build rewrote.
  const saving = said({
    source,
    after: (project) => {
      writeFileSync(join(project, "src/a.ts"), "");
      utimesSync(join(project, "src/a.ts"), 1, 1);
    },
  });
  check("being saved: what was loaded", saving === said({ source }), saving);

  const alone = said({
    source: `${above}throw new Error("x");\n`,
    after: (project) => rmSync(join(project, "src"), { recursive: true }),
  });
  check("not there (a server's image): the copy's line",
    alone.includes('\n --> src/a.ts:5:7\n') && alone.includes('5 | throw new Error("x");\n'), alone);
}

console.log("where it is said:");
{
  const directory = mkdtempSync(join(tmpdir(), "tigerweb-load-said-"));
  const path = join(directory, "said");
  const source = `${above}throw new Error("x");\n`;
  const missing = said({ source }, { TIGERWEB_START_FAILURE: path });
  check("the server's file is not there: printed", missing.startsWith("error: "), missing);
  writeFileSync(path, "");
  const printed = said({ source }, { TIGERWEB_START_FAILURE: path });
  const left = readFileSync(path, "utf8");
  rmSync(directory, { recursive: true });
  check("the server's file: written there, not printed",
    printed === "" && `${left}\n` === missing, printed + left);
}

if (failed > 0) {
  console.error(`load_failure_test: ${failed} failed`);
  process.exit(1);
}
console.log("load_failure_test: all passed");
