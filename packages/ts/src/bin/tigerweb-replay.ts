// tigerweb-replay — the project's handlers, given recorded CALLs again.
//
// Started by the server's `replay` command (src/replay_command.zig),
// from the project's directory, as
//
//   node --import tsx node_modules/tigerweb-node/src/bin/tigerweb-replay.ts
//
// with the recorded CALLs on standard input and the descriptor answers
// go to in TIGER_WEB_REPLAY_FD (replay.ts). Run by `node` itself, not
// through `npx`, so NODE_OPTIONS (`--inspect-brk`) reaches this process
// and no other.

import { resolve } from "node:path";
import { ambientInstall } from "../ambient.ts";
import { registryFrom, sidecarDispatch } from "../dispatch.ts";
import { replayHello, replayReport, replayServe, replay_fd_variable } from "../replay.ts";
import { handlersFingerprint } from "../fingerprint.ts";

const fdText = process.env[replay_fd_variable] ?? "";
const fd = Number(fdText);
if (!/^[0-9]+$/.test(fdText) || fd < 3) {
  console.error(`error: ${replay_fd_variable} is "${fdText}": tigerweb-replay is started by ` +
    "the server's replay command (tiger-web replay), which gives it the descriptor answers go to");
  process.exit(2);
}

const genPath = resolve(process.cwd(), "tigerweb/handlers.generated.ts");

// The code this process answers with, as the live sidecar states its own
// (fingerprint.ts): replay compares it with the record's.
let fingerprint: bigint;
try {
  fingerprint = handlersFingerprint(process.cwd());
} catch (e: any) {
  console.error(`error: ${e?.message ?? e} — run 'tiger-web build' or 'tiger-web dev' first`);
  process.exit(2);
}

// Before the handler modules load, as the live sidecar does: a
// reference one takes at load is then the wrapper that refuses it in a
// phase (ambient.ts).
ambientInstall();

let gen: any;
try {
  gen = await import(genPath);
} catch (e: any) {
  if (e.code === "ERR_MODULE_NOT_FOUND" || e.code === "MODULE_NOT_FOUND") {
    console.error(`error: ${genPath} not found — run 'tiger-web build' or 'tiger-web dev' first`);
  } else {
    console.error(`error: failed to load handlers: ${e?.stack ?? e}`);
  }
  process.exit(2);
}

const registry = registryFrom(gen);
const answer = sidecarDispatch(registry, replayReport);
replayServe(answer, replayHello(registry.OperationValues, fingerprint), 0, fd);
process.exit(0);
