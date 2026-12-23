#!/usr/bin/env -S npx tsx
// tigerweb-codegen — reads scanner manifest and generates handler dispatch code.
//
// Usage: tigerweb-codegen <manifest.json> <output.ts> [operations.json] [operations.ts]
// Called by the .tigerweb build hook.

import { codegenFailureSay, runCodegen } from "../codegen.ts";

const manifestPath = process.argv[2];
const outputPath = process.argv[3];
const opsRegistryPath = process.argv[4];
const opsOutputPath = process.argv[5];

if (!manifestPath || !outputPath) {
  console.error("Usage: tigerweb-codegen <manifest.json> <output.ts> [operations.json] [operations.ts]");
  process.exit(1);
}

// What fails is said once, without a stack: the developer's setup (a
// path in `build =` in `.tigerweb`) plainly, with what to do, and
// anything else as the framework's fault, with its cause
// (`codegenFailureSay`).
try {
  runCodegen({ manifestPath, outputPath, opsRegistryPath, opsOutputPath });
} catch (error) {
  console.error(codegenFailureSay(error));
  process.exit(1);
}
