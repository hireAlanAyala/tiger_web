#!/usr/bin/env -S node --import tsx
// tigerweb-sidecar — loads generated handler registry and starts the SHM sidecar.
//
// Usage: tigerweb-sidecar <shm-name> <socket-path>
// Called by the .tigerweb start hook:
//   start = exec node --import tsx node_modules/tigerweb-node/src/bin/tigerweb-sidecar.ts $SHM $SOCK
// node itself, with the TypeScript loader in it: no npx and no tsx
// process around it, and `exec` so that the hook's shell becomes it.
// The server pairs only the process it started (contract clause P9),
// and refuses, and stops, when a process it started started this one.
//
// What the process is, the server says in the environment, beside SHM
// and SOCK, so the start line is the same for both: TIGERWEB_ROLE=requests
// runs the request sidecar, TIGERWEB_ROLE=worker the worker host
// (worker_host.ts), which runs one worker's run at a time. The server
// always sets it (supervisor.zig, under `tiger-web dev` too), so unset is an
// error: a start wrapper that dropped the environment would otherwise
// make every worker process a request process the server refuses, and
// its runs would wait without a word. The name is the framework's own,
// not one a developer's wrapper uses for something else. Beside it,
// TIGERWEB_PROCESS, the id the server started the process with.

import { resolve } from "path";
import { createSidecar, processIdDraw, processIdFromEnvironment } from "../sidecar.js";
import { createWorkerHost } from "../worker_host.js";
import { generatedLoad } from "../dispatch.js";
import { ambientInstall } from "../ambient.js";
import { handlersFingerprint } from "../fingerprint.js";
import { startFailureSay } from "../load_failure.js";

const shmName = process.argv[2];
const sockPath = process.argv[3];

if (!shmName) {
  console.error("Usage: tigerweb-sidecar <shm-name> <socket-path>");
  process.exit(1);
}

const role = process.env.TIGERWEB_ROLE;
if (role === undefined) {
  console.error("error: TIGERWEB_ROLE is not set; the server sets it to \"requests\" or " +
    "\"worker\" when it starts this process. A start hook that clears the environment must " +
    "pass it on, as it passes on SHM and SOCK.");
  process.exit(1);
}
if (role !== "requests" && role !== "worker") {
  console.error(`error: TIGERWEB_ROLE is ${JSON.stringify(role)}; it is "requests" or "worker"`);
  process.exit(1);
}

// The id the server started this process with (TIGERWEB_PROCESS), which
// READY says: a server that starts its sidecars pairs no process it did
// not start, and asks a kill by this id (protocol 22). A worker process
// is started only so: a server pairs one only if it can kill it. A
// request process started by someone else (`--sidecar` without `--`)
// draws its own.
let processId: bigint;
try {
  processId = processIdFromEnvironment(process.env.TIGERWEB_PROCESS) ?? (() => {
    if (role === "worker") {
      throw new Error("error: TIGERWEB_PROCESS is not set; the server sets it when it starts " +
        "a worker process, and pairs no worker process it did not start. A start hook that " +
        "clears the environment must pass it on, as it passes on SHM and SOCK.");
    }
    return processIdDraw();
  })();
} catch (e: any) {
  console.error(String(e?.message ?? e));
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
  const fingerprint_ms = (performance.now() - fingerprintStart).toFixed(1);
  // What is wrong with the generated module, if anything, is said by
  // `generatedLoad` in the line it throws.
  const registry = await generatedLoad(genPath);
  // Said once they loaded: handlers that do not are tried again and
  // again, and why is said once (load_failure.ts).
  console.log(`[shm] handlers ${(fingerprint >> 80n).toString(16).padStart(12, "0")} ` +
    `(fingerprint in ${fingerprint_ms} ms)`);
  if (role === "worker") createWorkerHost(shmName, sockPath, registry, fingerprint, processId);
  else createSidecar(shmName, sockPath, registry, fingerprint, processId);
} catch (e: any) {
  const message = String(e?.message ?? e);
  startFailureSay(
    message.startsWith("error: ") ? message : `error: failed to load handlers: ${message}`);
  process.exit(1);
}
