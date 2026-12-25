// What the engine reads off the wire (docs/plans/client-travel.md, section
// 3): server-sent events, the `kissly` event's lines, and the answer script
// a document ends with. No DOM.
//
// A call's answer and a live event, one event:
//   event: kissly
//   data: at <build> <sum>
//   data: html <the first line of an item of markup>
//   data: + <its next line>
//   data: js {"code":"...","values":{...}}
//   data: signals {...}
//   data: append <selector>      (prepend, before, after alike)
//   data: + <the first line of its markup>
//   data: remove <selector>
//   <blank line>
// A document's answer script, appended after the document:
//   <script type="kissly-answer">
//   at <build> <sum>[ live]
//   js {...}
//   signals {...}
//   </script>
// An empty line of markup is `html` or `+` with nothing after it, with or
// without the space: both read the same. A placement's item reads as its
// selector, a line feed and its markup, as the server's list holds it; a
// document's answer script holds none (protocol 23).

export class WireError extends Error {}

// What bounds the text of one event the reader holds: the largest buffer
// the server writes an answer from (a call's, borrowed, 131,072 bytes;
// section 4). A character is at least one byte, so an answer the server
// sent always fits; an event past it is no answer, and the response
// carrying it is read no further. The engine is one file with no build
// of the server's beside it, so the number is written here, and held to
// the server's (`response_large_max` in packages/vectors/primitives.json,
// which the Zig server writes) by test/vectors_test.js.
export const eventSizeMax = 131072

// Server-sent events as the HTML standard reads them: a line ends at CR LF,
// LF or CR; a line that begins with `:` is a comment (a heartbeat);
// `field: value`, one space after the colon taken off; an event is
// dispatched at a blank line.
export class EventReader {
  constructor() {
    this.buffer = ''
    this.data = []
    this.size = 0
    this.event = ''
    this.hasData = false
    this.retry = null
    this.pendingCR = false
  }

  // The events this chunk completes: [{ event, data }].
  feed(chunk) {
    const out = []
    let text = this.buffer + chunk
    if (this.pendingCR && text.charCodeAt(0) === 10) text = text.slice(1)
    this.pendingCR = false
    let start = 0
    for (let i = 0; i < text.length; i++) {
      const code = text.charCodeAt(i)
      if (code !== 10 && code !== 13) continue
      this.line(text.slice(start, i), out)
      if (code === 13) {
        if (i + 1 === text.length) this.pendingCR = true
        else if (text.charCodeAt(i + 1) === 10) i++
      }
      start = i + 1
    }
    this.buffer = text.slice(start)
    if (this.size + this.buffer.length > eventSizeMax) {
      throw new WireError(`an event of more than ${eventSizeMax} characters`)
    }
    return out
  }

  line(line, out) {
    if (line === '') {
      if (this.hasData) out.push({ event: this.event || 'message', data: this.data.join('\n') })
      this.data = []
      this.size = 0
      this.event = ''
      this.hasData = false
      return
    }
    if (line.charCodeAt(0) === 58) return
    const colon = line.indexOf(':')
    const field = colon < 0 ? line : line.slice(0, colon)
    let value = colon < 0 ? '' : line.slice(colon + 1)
    if (value.charCodeAt(0) === 32) value = value.slice(1)
    if (field === 'event') this.event = value
    if (field === 'retry' && /^\d{1,9}$/.test(value)) this.retry = Number(value)
    if (field === 'data') {
      this.size += value.length + 1
      if (this.size > eventSizeMax)
        throw new WireError(`an event of more than ${eventSizeMax} characters`)
      this.data.push(value)
      this.hasData = true
    }
  }

  // Part of an event was read and the event did not end (a cut response).
  get partial() {
    return this.buffer !== '' || this.hasData
  }
}

const stampLine = /^at ([0-9a-f]{32}) ([0-9a-f]{32})$/
const scriptStampLine = /^at ([0-9a-f]{32}) ([0-9a-f]{32})( live)?$/

// The data of a `kissly` event -> { build, sum, items: [{ kind, text }] }.
export function answerRead(data) {
  const lines = data.split('\n')
  const stamp = stampLine.exec(lines[0])
  if (stamp === null) throw new WireError('an answer begins with its stamp: ' + excerpt(lines[0]))
  const items = []
  for (let i = 1; i < lines.length; i++) {
    const line = lines[i]
    if (line === '+' || line.startsWith('+ ')) {
      const last = items[items.length - 1]
      if (last === undefined || !(last.kind === 'html' || placements.includes(last.kind)))
        throw new WireError('a line of markup with no item above it')
      last.text += '\n' + line.slice(2)
    } else if (line === 'html' || line.startsWith('html ')) {
      items.push({ kind: 'html', text: line.slice(5) })
    } else if (targetKind(line) !== null) {
      const kind = targetKind(line)
      items.push({ kind, text: line.slice(kind.length + 1) })
    } else {
      items.push(effectRead(line))
    }
  }
  return { build: stamp[1], sum: stamp[2], items }
}

// The text of a document's answer script -> { build, sum, live, items }.
export function answerScriptRead(text) {
  const lines = text.split('\n').filter((line) => line !== '')
  const stamp = scriptStampLine.exec(lines.length === 0 ? '' : lines[0])
  if (stamp === null)
    throw new WireError('an answer script begins with its stamp: ' + excerpt(lines[0] ?? ''))
  return { build: stamp[1], sum: stamp[2], live: stamp[3] !== undefined,
    items: lines.slice(1).map(effectRead) }
}

// The kinds that name an element by a selector, its kind and selector one
// line: the placements, whose markup follows on `+` lines, and a removal.
const placements = ['append', 'prepend', 'before', 'after']
function targetKind(line) {
  for (const kind of [...placements, 'remove']) if (line.startsWith(kind + ' ')) return kind
  return null
}

function effectRead(line) {
  if (line.startsWith('js ')) return { kind: 'js', text: line.slice(3) }
  if (line.startsWith('signals ')) return { kind: 'signals', text: line.slice(8) }
  throw new WireError('a line of no kind: ' + excerpt(line))
}

function excerpt(text) {
  return JSON.stringify(text.slice(0, 80))
}
