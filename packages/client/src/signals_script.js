// A signals script, `<script type="kissly">`, read the way the engine reads
// it: its `sig` declarations come first, each `sig name = <JSON value>;`,
// then the code the build compiled. A few lines and no parser
// (client-light-state.md, "The signals script is inert"). The build runs
// this same reader on every script it compiles and keys the compiled
// script by `scriptKey`, so the engine finds a script's code by its text.

const declaration = /^\s*sig\s+([A-Za-z_$][\w$]*)\s*=\s*("(?:[^"\\\n]|\\.)*"|[^;"\n]*);/

// -> { sigs: [[name, the first value's JSON text]], code: the rest }
export function readSignals(text) {
  const sigs = []
  let rest = text
  // Each pass takes at least `sig x=;` (7 characters) off the text.
  for (let pass = 0; pass <= text.length; pass++) {
    const found = declaration.exec(rest)
    if (found === null) break
    sigs.push([found[1], found[2].trim()])
    rest = rest.slice(found[0].length)
  }
  return { sigs, code: rest }
}

export function scriptKey(names, code) {
  return names.join(',') + '\n' + code
}
