#!/usr/bin/env -S npx tsx
// tigerweb-codegen — reads scanner manifest and generates handler dispatch code.
//
// Usage: tigerweb-codegen <manifest.json> <output.ts> [operations.json] [operations.ts]
// Called by the .tigerweb build hook.

import { runCodegen } from "../codegen.ts";

const manifestPath = process.argv[2];
const outputPath = process.argv[3];
const opsRegistryPath = process.argv[4];
const opsOutputPath = process.argv[5];

if (!manifestPath || !outputPath) {
  console.error("Usage: tigerweb-codegen <manifest.json> <output.ts> [operations.json] [operations.ts]");
  process.exit(1);
}

// Codegen runs after the build has checked every handler, so whatever
// it refuses is the build's own files disagreeing: a fault of the
// framework, not of the developer's code. Said as such, with its cause,
// without a stack the developer cannot act on.
try {
  runCodegen({ manifestPath, outputPath, opsRegistryPath, opsOutputPath });
} catch (error) {
  const message = error instanceof Error ? error.message : String(error);
  console.error(
    "error: the framework failed to write your project's generated files. This is a fault " +
      "in the framework, not in your code; please report it with the cause below.\n" +
      `  cause: ${message}`,
  );
  process.exit(1);
}
