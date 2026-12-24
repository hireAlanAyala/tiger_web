// How the loader the copy runs under (tsx, as this lockfile pins it)
// resolves a relative import: measured, and kept as vectors
// (packages/vectors/import_resolution.json) that the build's own
// resolver is tested against (src/client_closure.zig). The build reads
// the files a handler imports by these rules, so a file the loader
// would run and the build did not read is a build error, not a page
// nobody checked.
//
// Run: npx tsx packages/ts/test/import_resolution_test.ts
//   checks that the loader still resolves every case as the vectors say
// Write: npx tsx packages/ts/test/import_resolution_test.ts --write
//   after a change of the cases or of the pinned loader

import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const vectorsPath = join(here, "../../vectors/import_resolution.json");

// The files of the project the cases are asked in. Each says its own
// path when loaded.
const files = [
  "src/a.ts", "src/b.js", "src/c.mts", "src/d.mjs", "src/e.cts", "src/f.cjs", "src/g.tsx",
  "src/dir/index.ts", "src/both.ts", "src/both.js", "src/both/index.ts", "src/h.ts",
  "src/h.mts", "src/d2/index.js", "src/k.json", "src/p.ts", "src/p.tsx", "src/q.tsx",
  "src/q.js", "src/r.js", "src/r.jsx", "src/r2.js", "src/r2/index.ts", "src/s.jsx",
  "src/m/index.tsx", "src/m/index.js", "src/n/index.mts", "src/t.ts", "src/t.js",
  "src/t.jsx", "src/t.tsx", "src/u.mts", "src/u.mjs", "src/v.d.ts", "src/w/index.jsx",
  "src/w/index.js", "src/x.json.ts", "lib/y.ts", "lib/z/index.js",
];

// Written in src/importer.ts.
// One text, not a list of quoted paths: tidy reads every quoted
// relative path in a .ts file as an import of this repository's.
const specifiers = `
  ./a.ts ./a.js ./a ./a.mjs ./a.cjs ./a.jsx ./a.mts ./b.js ./b.ts ./b ./b.jsx ./c.mts ./c.mjs
  ./c ./c.js ./c.ts ./d.mjs ./d ./d.mts ./d.js ./e.cts ./e.cjs ./e ./f.cjs ./f ./f.cts ./g.tsx
  ./g.jsx ./g ./g.js ./g.ts ./dir ./dir/ ./dir/index ./dir/index.js ./dir/index.ts ./both
  ./both.js ./both.ts ./both/ ./both/index.js ./h ./h.js ./h.mjs ./h.mts ./d2 ./d2/ ./k.json ./k
  ./p ./p.js ./p.jsx ./q ./q.js ./q.jsx ./r ./r.js ./r.jsx ./r2 ./r2.js ./r2/ ./s ./s.js ./s.jsx
  ./m ./m/ ./n ./n/index.mjs ./t ./t.js ./t.jsx ./u.mjs ./u.mts ./u ./v ./v.d ./v.js ./v.d.ts
  ./w ./x.json ./missing ./missing.js ./A.ts ../lib/y ../lib/y.js ../lib/z ../lib/z/ ../lib
  ./dir/../a.ts .//a.ts ./a.ts/
`.trim().split(/\s+/);

const importer = `
const specifiers = JSON.parse(process.argv[2]);
const found = [];
for (const specifier of specifiers) {
  try {
    const module = await import(specifier);
    found.push(module.who ?? module.default?.who ?? "loaded, and says nothing");
  } catch {
    found.push(null);
  }
}
console.log(JSON.stringify(found));
`;

function measure(): { loader: string, files: string[], cases: { specifier: string, loads: string | null }[] } {
  const directory = mkdtempSync(join(tmpdir(), "tiger-resolution-"));
  try {
    writeFileSync(join(directory, "package.json"), "{\"type\":\"module\"}\n");
    for (const file of files) {
      mkdirSync(dirname(join(directory, file)), { recursive: true });
      const says = JSON.stringify(file);
      const content = file.endsWith(".json") ? `{"who":${says}}\n`
        : file.endsWith(".cjs") || file.endsWith(".cts") ? `module.exports = { who: ${says} };\n`
        : `export const who = ${says};\n`;
      writeFileSync(join(directory, file), content);
    }
    writeFileSync(join(directory, "src/importer.ts"), importer);
    const run = spawnSync(process.execPath, [
      "--import", "tsx", join(directory, "src/importer.ts"), JSON.stringify(specifiers),
    ], { encoding: "utf8" });
    if (run.status !== 0) throw new Error(`the importer failed:\n${run.stderr}`);
    const found: (string | null)[] = JSON.parse(run.stdout);
    const require = createRequire(import.meta.url);
    const version: string = require("tsx/package.json").version;
    return {
      loader: `tsx ${version}`,
      files: [...files, "src/importer.ts"],
      cases: specifiers.map((specifier, index) => ({ specifier, loads: found[index] })),
    };
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}

const measured = JSON.stringify(measure(), null, 1) + "\n";
if (process.argv.includes("--write")) {
  writeFileSync(vectorsPath, measured);
  console.log(`wrote ${vectorsPath}`);
} else {
  const kept = readFileSync(vectorsPath, "utf8");
  if (kept !== measured) {
    const a = JSON.parse(kept), b = JSON.parse(measured);
    if (a.loader !== b.loader) console.error(`FAIL: the vectors are ${a.loader}'s, this is ${b.loader}`);
    for (const [index, now] of b.cases.entries()) {
      const then = a.cases[index];
      if (then?.specifier !== now.specifier || then?.loads !== now.loads) {
        console.error(`FAIL: ${now.specifier}: the loader loads ${now.loads}, the vectors say ` +
          `${then?.loads} (of ${then?.specifier})`);
      }
    }
    console.error("FAIL: the loader resolves otherwise than packages/vectors/" +
      "import_resolution.json says: the build's resolver (src/client_closure.zig) follows " +
      "the vectors. Write them again (--write) and make the resolver's test pass.");
    process.exit(1);
  }
  console.log(`import resolution: ${specifiers.length} cases resolve as the vectors say`);
}
