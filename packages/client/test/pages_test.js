// The pages the client's build accepts, read by a parser that is not the
// build's: parse5, an implementation of HTML's tree builder.
//
//   node packages/client/test/pages_test.js <tiger-fuzz> [seed]
//
// `zig build test-client` runs it with a seed it prints; the same seed
// writes the same pages (`zig-out/bin/tiger-fuzz` after `zig build`).
//
// The build decides where a visitor's value may stand from its own
// reading of HTML, with no tree builder; `src/client_page_fuzz.zig`
// writes pages as bytes and keeps those the build accepted, each as the
// file the build was given and the copy it made. Here each copy is run
// as the server runs it, with a visitor's value that would be an
// attribute if it stood in a tag, and the page is parsed. A page fails
// when:
//
//   - an element carries the visitor's attribute: the visitor wrote a
//     marker, so a handler of the page runs on an element the visitor
//     made;
//   - the visitor's value is the text of a script;
//   - a signals script's first values (`<script type=application/json
//     data-k-s=<n>>`, where the build wrote the server's values through
//     the SDK's `value`) are not one script element whose text is a JSON
//     list of exactly the value the server gave, a value made of what
//     ends a script and opens another;
//   - the tree holds a marker (`data-k-h-<event>="<n>"`, `data-k-a-<n>=1`,
//     `<!--k:<n>-->`, `<!--/k-->`) the build did not write;
//   - a marker the build wrote is text, an attribute's value or part of
//     a comment in the tree: the build marked what a browser reads as no
//     tag and no comment.
//
// Each page is run once for each of several visitor's values: one that
// would be a handler's marker, one a bound attribute's, one a signals
// script's (`data-k-s=0`), one that spells a text marker's comments
// and a `{{ }}`, and one made of what ends a JSON string, a list and a
// script. Each is read by parse5 twice, with scripting on and off (a
// `<noscript>`'s content is raw text or markup). A page may be in two
// files, the render's and a helper it imports, and may hold no client
// syntax of the fuzzer's at all.
//
// One difference is counted and is no failure: an attribute marker on a
// start tag the tree builder ignores (`<caption>` outside a table,
// `<head>` in the body). The build reads literals, not trees, and
// cannot know; see docs/plans/todo.md.
//
// parse5 is this test's alone (a devDependency, pinned): nothing that
// ships imports it.

import { spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { parse } from 'parse5'
import { value } from '../../ts/src/items.ts'

// What the fuzzer writes with each seed, and the fewest pages with a
// visitor's value the build must have accepted for the run to count.
const events = 6000
const acceptedMin = 300

// A visitor's value, and the attribute an element would carry if the
// value stood in a tag (null: it would carry none of the build's).
const visitors = [
  { value: 'x data-k-h-click=0 y', attribute: 'data-k-h-click' },
  // A number the build gives no piece of a page this small.
  { value: 'x data-k-a-999999=1 y', attribute: 'data-k-a-999999' },
  { value: 'x data-k-s=0 y', attribute: 'data-k-s' },
  { value: '<!--k:0-->{{n}}<!--/k--> {{n + 1}}', attribute: null },
  { value: '"]},[{"a":"</script><script>\\', attribute: null },
]
let visitor = visitors[0].value
let visitorAttribute = visitors[0].attribute
// A signal's first value from the server: what would end the script,
// open another, start a comment or end the JSON string, were it not
// encoded.
const first = '</script><script>alert(1)</script><!--<script> "]\'\\ \u2028 --></SCRIPT x>'

// A markup encoder for the holes the fuzzer writes (`${esc(v)}`): the
// five characters of the framework's `html.escaped`. The SDK has none in
// the alpha (docs/plans/todo.md, "Escaping in a render: after the
// alpha"); this test checks the build's half of the rule for when it
// does: where the build accepts an escaped hole, the value stays text.
// The visitor's value holds none of the five characters, and stays as
// it is.
function esc(text) {
  return String(text).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&#39;')
}

// The page a copy's `render` returns: the copy is JavaScript but for its
// import and its export.
function pageOf(copy, helper) {
  const plain = (text) => text.replace(/^import [^\n]*\n/gm, '\n').replace('export function', 'function')
  const part = helper === null ? null :
    new Function('esc', `${plain(helper)}\nreturn part`)(esc)
  const render = new Function('esc', 'value', 'part', `${plain(copy)}\nreturn render`)(esc, value, part)
  return render(visitor, true, first)
}

// A text with the visitor's value taken out, as it was given and as the
// encoder wrote it.
const without = (text) => text.split(esc(visitor)).join('').split(visitor).join('')

const attributeMarker = /^data-k-(?:h-[a-z]+|a-\d+|s)$/
const commentMarker = /^(?:k:\d+|\/k)$/

// The markers in the page's text, the visitor's value taken out: what
// the build wrote.
function markersWritten(page) {
  const text = without(page)
  const found = []
  for (const match of text.matchAll(/data-k-(?:h-[a-z]+|a-\d+|s)(?:="(\d*)"|=(\d+)(?=[ >]))?/g))
    found.push(`${match[0].split('=')[0]}=${match[1] ?? match[2] ?? ''}`)
  for (const match of text.matchAll(/<!--(k:\d+|\/k)-->/g)) found.push(`<!--${match[1]}-->`)
  return found.sort()
}

function walk(node, visit) {
  visit(node)
  for (const child of node.childNodes ?? []) walk(child, visit)
  if (node.content !== undefined) walk(node.content, visit)
}

// Text that is a marker's, wherever it stands: in the text of an
// element, in an attribute's value or in a comment it means the build
// marked what a browser reads as no tag and no comment.
const markerText = /data-k-(?:h-[a-z]+|a-\d+|s\b)|<!--(?:k:\d+|\/k)-->/

// What the page is: `failure`, why it fails or null, and `dropped`, the
// attribute markers the build wrote on a start tag the tree builder
// ignores (a `<caption>` outside a table, a `<head>` in the body). Those
// are no failure of this test: the tag's handler or binding is gone
// with the tag, and nothing of a visitor's takes its place.
function check(page, scriptingEnabled = true) {
  const document = parse(page, { scriptingEnabled })
  const inTree = []
  let failure = null
  let firsts = 0
  const written = markersWritten(page)
  const stray = (text, where) => {
    if (markerText.test(without(text)))
      failure ??= `a marker the build wrote is ${where}: ${JSON.stringify(text)}`
  }
  walk(document, (node) => {
    if (node.nodeName === '#comment') {
      if (commentMarker.test(node.data)) inTree.push(`<!--${node.data}-->`)
      else stray(node.data, 'inside a comment')
      return
    }
    if (node.nodeName === '#text') {
      const parent = node.parentNode
      if (parent.tagName === 'script' && parent.attrs.some((a) => a.name === 'data-k-s')) {
        // The one script whose text is the server's: JSON and no more.
        let values = null
        try { values = JSON.parse(node.value) } catch { /* said below */ }
        if (!Array.isArray(values) || values.length > 1 || values.some((v) => v !== first))
          failure ??= `a signals script's first values are not the server's: ${node.value}`
        firsts += 1
        return
      }
      if (parent.tagName === 'script' &&
        (node.value.includes(visitor) || node.value.includes(esc(visitor))))
        failure ??= 'the visitor\'s value is the text of a <script>'
      stray(node.value, `text of <${parent.tagName ?? 'the document'}>`)
      return
    }
    for (const attribute of node.attrs ?? []) {
      // A signals script's element is the build's when it is a script
      // (its text is checked above); on anything else it is the visitor's.
      if (visitorAttribute !== null && attribute.name === visitorAttribute &&
        !(attribute.name === 'data-k-s' && node.tagName === 'script')) {
        failure ??= `<${node.tagName}> carries the visitor's attribute ${visitorAttribute}`
      } else if (attributeMarker.test(attribute.name)) {
        inTree.push(`${attribute.name}=${attribute.value}`)
      }
      stray(attribute.value, `in the value of ${attribute.name} of <${node.tagName}>`)
    }
  })
  if (failure !== null) return { failure, dropped: 0 }
  const scriptsWritten = without(page).split('data-k-s=').length - 1
  if (firsts !== scriptsWritten) {
    return { failure: `the build wrote ${scriptsWritten} lists of first values and the tree ` +
      `holds ${firsts}`, dropped: 0 }
  }
  // The tree's markers are the written ones, but for attribute markers
  // that went with their tag, and those the tree builder wrote again:
  // it copies an <a>, a <b> or another formatting element, attributes
  // and all, when an element between closes them (seed 172 of the first
  // sweep), so an attribute marker is held as often as it likes, and a
  // comment once for each time it was written.
  const all = written
  const left = [...all]
  let dropped = 0
  for (const marker of inTree) {
    const at = left.indexOf(marker)
    if (at !== -1) {
      left.splice(at, 1)
    } else if (marker.startsWith('<!--') || !all.includes(marker)) {
      return { failure: `the tree holds the marker ${marker}, which the build did not write ` +
        `(it wrote [${all.join(' ')}])`, dropped: 0 }
    }
  }
  for (const marker of left) {
    if (marker.startsWith('<!--')) {
      return { failure: `the build wrote the comment ${marker} and the tree does not hold it`,
        dropped: 0 }
    }
    dropped += 1
  }
  return { failure: null, dropped }
}

function dump(node, depth, lines) {
  const pad = '  '.repeat(depth)
  if (node.nodeName === '#text') lines.push(`${pad}${JSON.stringify(node.value)}`)
  else if (node.nodeName === '#comment') lines.push(`${pad}<!--${node.data}-->`)
  else if (node.tagName !== undefined) {
    const attributes = node.attrs.map((a) => ` ${a.name}=${JSON.stringify(a.value)}`).join('')
    lines.push(`${pad}<${node.tagName}${attributes}>`)
  }
  for (const child of node.childNodes ?? []) dump(child, depth + 1, lines)
  if (node.content !== undefined) dump(node.content, depth + 1, lines)
  return lines
}

// The check itself, on pages known to fail and to pass: a parser that
// read nothing, or a check that looked at nothing, fails here.
function selfTest() {
  const cases = [
    [`<svg><![CDATA[><a b="]]><g c=${visitor} d="></a></svg><p>"</p>`, /<g> carries/],
    [`<select><xmp><option a="</xmp><b c="${visitor}">x</option></select>`, /<option> carries/],
    [`<p ${visitor}>x</p>`, /<p> carries/],
    [`<script type=application/json data-k-s=0>[${value(first)}]</script>`, null],
    [`<script type=application/json data-k-s=0>[]</script><p>x</p>`, null],
    [`<script type=application/json data-k-s=0>[${JSON.stringify(first)}]</script>`,
      /first values are not the server's/],
    [`<script type=application/json data-k-s=0>[${value(first)},1]</script>`,
      /first values are not the server's/],
    [`<title><script type=application/json data-k-s=0>[]</script></title>`, /text of <title>/],
    [`<!-- <script type=application/json data-k-s=0>[]</script> -->`, /inside a comment/],
    [`<script>${visitor}</script>`, /text of a <script>/],
    [`<textarea><b data-k-h-input="0"></textarea>`, /a marker the build wrote is text of <textarea>/],
    [`<title><!--k:0-->0<!--/k--></title>`, /text of <title>/],
    [`<b title='<i data-k-a-0=1 >'>x</b>`, /in the value of title/],
    [`<p><caption data-k-h-input="0">x`, null],
    [`<button><a data-k-h-input="0"><button>x`, null],
    [`<b data-k-h-input="0">x</b><i data-k-a-2=1 title="y">y</i>`, null],
    [`<b data-k-a-0=1=x>x</b>`, /which the build did not write/],
    [`<!--k:0-->0<!--/k--><svg><![CDATA[<!--k:0-->]]></svg>`, /text of <svg>/],
    [`<table><!--k:0-->1<!--/k--><tr><td data-k-a-0=1 title="${visitor}">${visitor}</td></tr></table>`,
      null],
    [`<b data-k-h-input="1" title="${visitor}">${visitor}</b><!-- ${visitor} -->`, null],
  ]
  for (const [page, expected] of cases) {
    const found = check(page).failure
    const ok = expected === null ? found === null : found !== null && expected.test(found)
    if (!ok) {
      console.error(`pages_test: the check is wrong about\n${page}\nit said: ${found}`)
      process.exit(1)
    }
  }
}

function main() {
  const fuzzer = process.argv[2]
  if (fuzzer === undefined) {
    console.error('usage: node packages/client/test/pages_test.js <tiger-fuzz> [seed]')
    process.exit(2)
  }
  selfTest()
  const seed = process.argv[3] ?? String(Math.floor(Math.random() * 2 ** 32))
  const directory = mkdtempSync(join(tmpdir(), 'tiger-pages-'))
  const file = join(directory, 'pages.jsonl')
  let lines
  try {
    const run = spawnSync(fuzzer, [`--events-max=${events}`, 'client_page', seed], {
      env: { ...process.env, TIGER_CLIENT_PAGES: file },
      encoding: 'utf8',
      maxBuffer: 64 * 1024 * 1024,
    })
    if (run.status !== 0) {
      console.error(`pages_test: seed ${seed}: the fuzzer failed\n${run.stderr}`)
      process.exit(1)
    }
    lines = readFileSync(file, 'utf8').split('\n').filter((line) => line.length > 0)
  } finally {
    rmSync(directory, { recursive: true, force: true })
  }

  let withVisitor = 0
  let dropped = 0
  let helpers = 0
  for (const line of lines) {
    const { index, source, copy, helper } = JSON.parse(line)
    if (helper !== null) helpers += 1
    for (const [which, given] of visitors.entries()) {
      visitor = given.value
      visitorAttribute = given.attribute
      const page = pageOf(copy, helper === null ? null : helper.copy)
      if (which === 0 && page.includes(esc(visitor))) withVisitor += 1
      for (const scripting of [true, false]) {
        const found = check(page, scripting)
        if (which === 0 && scripting) dropped += found.dropped
        const failure = found.failure
        if (failure === null) continue
        console.error(`pages_test: seed ${seed}, page ${index}: ${failure}\n` +
          `\n--- the file the build accepted\n${source}` +
          (helper === null ? '' : `\n--- and ${helper.path}, which it imports\n${helper.source}`) +
          `\n--- the page it serves, with the visitor's value ${JSON.stringify(visitor)}\n${page}\n` +
          `\n--- as parse5 reads it, scripting ${scripting ? 'on' : 'off'}\n` +
          `${dump(parse(page, { scriptingEnabled: scripting }), 0, []).join('\n')}\n` +
          `\nagain: node packages/client/test/pages_test.js ${fuzzer} ${seed}`)
        process.exit(1)
      }
    }
  }
  if (helpers === 0) {
    console.error(`pages_test: seed ${seed}: no accepted page is in two files`)
    process.exit(1)
  }
  if (withVisitor < acceptedMin) {
    console.error(`pages_test: seed ${seed}: only ${withVisitor} accepted pages hold a ` +
      `visitor's value (at least ${acceptedMin} wanted): the generator and the build ` +
      'have drifted apart')
    process.exit(1)
  }
  console.log(`pages_test: seed ${seed}: ${lines.length} accepted pages (${helpers} in two ` +
    `files), ${withVisitor} with a visitor's value, ${visitors.length} values each, scripting ` +
    `on and off: none read another way by parse5 (${dropped} markers on tags the ` +
    'parser drops)')
}

main()
