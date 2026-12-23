// The engine's script element, which the build writes after `<head>` in
// every page it rewrites (docs/plans/client-travel.md, section 2). The
// stand-in server sets it once it knows the digest of the engine's file.
export let engineElement = ''

export function engineElementSet(build) {
  engineElement = `<script src=/kissly-${build}.js></script>`
}
