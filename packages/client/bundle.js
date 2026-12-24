// The engine as the one file a browser loads (docs/plans/client-travel.md,
// section 3): the engine's modules and a project's table (the build's
// `project.generated.js`), joined into one classic script. No bundler and
// no minifier: each module becomes a function scope that returns its
// exports, in an order where every module comes after what it imports.
// The output depends on the input bytes alone, so its digest names it.
//
//   node packages/client/bundle.js <project.generated.js> <output.js>
//
// `tiger-web build` joins the same modules in the same form without node
// (src/client_engine.zig), and `zig build test-project` compares the two
// byte for byte on a real project's table. This file is what the engine's
// own tests join with, where no build tool is at hand: a change to the
// form or the list here is a change there.
//
// Prints the output's size, raw and gzipped. The engine's modules are
// written in a small subset of module syntax, which this reads and refuses
// past (the table is not read: see `table`):
//   import { a, b } from './x.js'      import * as x from './x.js'
//   export const | let | function | class <name>
// on lines of their own; no other `import` or `export`.
import fs from 'node:fs'
import path from 'node:path'
import zlib from 'node:zlib'

const source = path.join(import.meta.dirname, 'src')

// Every module, after the ones it imports. The table is the build's.
const modules = [
  { name: './dom.js', file: path.join(source, 'dom.js') },
  { name: './vendor/morph.js', file: path.join(source, 'vendor', 'morph.js') },
  { name: './wire.js', file: path.join(source, 'wire.js') },
  { name: './arrival.js', file: path.join(source, 'arrival.js') },
  { name: './project.generated.js', file: null },
  { name: './engine.js', file: path.join(source, 'engine.js') },
]

const importNamed = /^import \{ ([\w$, ]+) \} from '(\.[^']+)'$/
const importAll = /^import \* as ([\w$]+) from '(\.[^']+)'$/
const exported = /^export (?:const|let|function|class) ([\w$]+)/
const moduleSyntax = /^\s*(?:import|export)\b/

// What the table gives the engine, and its last line: its one line of
// module syntax, the same for every project (src/client_engine.zig).
const tableNames = 'development, routes, codes, handlers, texts, attrs, scripts'
const tableExports = `export { ${tableNames} }\n`

export function bundle(tablePath) {
  const scopes = new Map() // module name -> its scope's variable
  const parts = ['"use strict";\n(() => {\n']
  for (const [index, module] of modules.entries()) {
    const scope = `module${index}`
    const body = module.file === null
      ? table(fs.readFileSync(tablePath, 'utf8'))
      : linked(fs.readFileSync(module.file, 'utf8'), module.name, scopes)
    parts.push(`// ${module.name}\nconst ${scope} = (() => {\n${body}\n})();\n`)
    scopes.set(module.name, scope)
  }
  parts.push('})();\n')
  return parts.join('')
}

// The table holds a project's code: nothing of it is read. It is written
// as it is, but for its last line, taken off by its length.
function table(text) {
  if (!text.endsWith(tableExports))
    throw new Error(`the table does not end with its exports: ${tableExports}`)
  return text.slice(0, text.length - tableExports.length) + `\nreturn { ${tableNames} };`
}

// An engine module's text, its imports bound to the scopes before it and its
// exports returned at its end.
function linked(text, name, scopes) {
  const exports = []
  const lines = text.split('\n').map((line, number) => {
    const where = `${name}:${number + 1}`
    const named = importNamed.exec(line)
    if (named !== null) return `const { ${named[1]} } = ${scopeOf(scopes, from(name, named[2]), where)};`
    const all = importAll.exec(line)
    if (all !== null) return `const ${all[1]} = ${scopeOf(scopes, from(name, all[2]), where)};`
    const declared = exported.exec(line)
    if (declared !== null) {
      exports.push(declared[1])
      return line.slice('export '.length)
    }
    if (moduleSyntax.test(line))
      throw new Error(`${where}: module syntax bundle.js does not read: ${line}`)
    return line
  })
  if (exports.length === 0) throw new Error(`${name}: exports nothing`)
  return lines.join('\n') + `\nreturn { ${exports.join(', ')} };`
}

// What `importer` imports as `imported`, as the modules above are named:
// from src/.
function from(importer, imported) {
  return './' + path.posix.join(path.posix.dirname(importer), imported)
}

function scopeOf(scopes, imported, where) {
  const scope = scopes.get(imported)
  if (scope === undefined)
    throw new Error(`${where}: imports ${imported}, which is not bundled before it`)
  return scope
}

if (import.meta.url === `file://${process.argv[1]}`) {
  if (process.argv.length !== 4) {
    console.error('usage: node packages/client/bundle.js <project.generated.js> <output.js>')
    process.exit(2)
  }
  const output = bundle(process.argv[2])
  fs.writeFileSync(process.argv[3], output)
  const gzipped = zlib.gzipSync(output, { level: 9 }).length
  console.log(`${process.argv[3]}: ${Buffer.byteLength(output)} bytes, ${gzipped} gzipped`)
}
