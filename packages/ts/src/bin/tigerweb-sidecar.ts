#!/usr/bin/env -S npx tsx
// tigerweb-sidecar — loads generated handler registry and starts the SHM sidecar.
//
// Usage: tigerweb-sidecar <shm-name> <socket-path>
// Called by the .tigerweb start hook: start = npx tigerweb-sidecar $SHM $SOCK

import { resolve } from "path";
import { createSidecar } from "../sidecar.ts";
import { generatedLoad } from "../dispatch.ts";
import { ambientInstall } from "../ambient.ts";
import { handlersFingerprint } from "../fingerprint.ts";

const shmName = process.argv[2];
const sockPath = process.argv[3];

if (!shmName) {
  console.error("Usage: tigerweb-sidecar <shm-name> <socket-path>");
  process.exit(1);
}

// Load the user's generated handler registry.
const genPath = resolve(process.cwd(), "tigerweb/handlers.generated.ts");

// Before the handler modules load: a reference one takes at load
// (`const now = Date.now`) is then the wrapper that refuses it in a
// phase (ambient.ts).
ambientInstall();

try {
  // The code this process answers with, said in its READY
  // (fingerprint.ts): once, before the handlers load, so it is what is
  // about to be loaded.
  const fingerprintStart = performance.now();
  const fingerprint = handlersFingerprint(process.cwd());
  console.log(`[shm] handlers ${(fingerprint >> 80n).toString(16).padStart(12, "0")} ` +
    `(fingerprint in ${(performance.now() - fingerprintStart).toFixed(1)} ms)`);
  // What is wrong with the generated module, if anything, is said by
  // `generatedLoad` in the line it throws.
  const registry = await generatedLoad(genPath);
  createSidecar(shmName, sockPath, registry, fingerprint);
} catch (e: any) {
  const message = String(e?.message ?? e);
  console.error(message.startsWith("error: ") ? message : `error: failed to load handlers: ${message}`);
  process.exit(1);
}
