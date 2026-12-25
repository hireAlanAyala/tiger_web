// The server's side of the wire, as the stand-in writes it
// (docs/plans/client-travel.md, sections 1 and 3): the checks on a render's
// list, its sum, the one `kissly` event of a call and of a live event, and
// a document's answer script. The Zig server does the same in step 4; the
// engine reads what this writes.
import crypto from 'node:crypto'
// The server's limits, from its vectors (packages/vectors/primitives.json,
// through the SDK's generated constants): never written again here.
import {
  items_max as itemsMax, json_depth_max as jsonDepthMax, selector_max as selectorMax, ItemKind as kindByte,
} from '../../../ts/src/protocol_generated.ts'
// The kinds that place markup beside the element a selector names, their
// text the selector, a line feed and the markup (protocol 23).
export const placements = ['append', 'prepend', 'before', 'after']
export const targets = (kind) => placements.includes(kind) || kind === 'remove'

export class AnswerRefusal extends Error {}

// The sum: a checksum of the items as the sidecar sent them (kind, u32 BE
// length, bytes), 32 hex. The Zig server's is its Aegis checksum; the
// engine reads the sum as an opaque name, so any 128-bit digest serves.
export function sumOf(items) {
  const hash = crypto.createHash('sha256')
  for (const item of items) {
    const bytes = Buffer.from(item.text, 'utf8')
    const head = Buffer.alloc(5)
    head[0] = kindByte[item.kind]
    head.writeUInt32BE(bytes.length, 1)
    hash.update(head)
    hash.update(bytes)
  }
  return hash.digest('hex').slice(0, 32)
}

export function digest(bytes) {
  return crypto.createHash('sha256').update(bytes).digest('hex').slice(0, 32)
}

// One line of JSON with no `<`, nested at most 16 deep (section 1).
function jsonCheck(text, what) {
  if (/[\n\r]/.test(text)) throw new AnswerRefusal(`${what}: a line break`)
  if (text.includes('<')) throw new AnswerRefusal(`${what}: a "<"`)
  let depth = 0
  let deepest = 0
  let inString = false
  for (let i = 0; i < text.length; i++) {
    const c = text[i]
    if (inString) {
      if (c === '\\') i++
      else if (c === '"') inString = false
    } else if (c === '"') inString = true
    else if (c === '{' || c === '[') deepest = Math.max(deepest, ++depth)
    else if (c === '}' || c === ']') depth--
  }
  if (deepest > jsonDepthMax) throw new AnswerRefusal(`${what}: nested ${deepest} deep, more than ${jsonDepthMax}`)
  try { return JSON.parse(text) } catch { throw new AnswerRefusal(`${what}: not JSON`) }
}

const primitive = (v) => typeof v === 'string' || typeof v === 'boolean' || (typeof v === 'number' && Number.isFinite(v))
const plainObject = (v) => v !== null && typeof v === 'object' && !Array.isArray(v)
// Markup that begins, after spaces, tabs and line breaks, with `<!doctype`
// or `<html`, in any case: a whole document (the Zig server's
// `document_wraps`, src/framework/kissly.zig).
export const documentIs = (markup) => /^[ \t\n\r]*<(?:!doctype|html)/i.test(markup)

// The server's checks, refusing the answer whole. It reads no markup: a
// list with a whole document beside other markup is the SDK's to refuse
// (`page.html` in packages/ts/src/items.ts), not the server's.
export function itemsCheck(items) {
  if (items.length > itemsMax) throw new AnswerRefusal(`${items.length} items, more than ${itemsMax}`)
  for (const [i, item] of items.entries()) {
    if (!Object.hasOwn(kindByte, item.kind)) throw new AnswerRefusal(`item ${i}: no kind ${item.kind}`)
    if (typeof item.text !== 'string' || !item.text.isWellFormed()) throw new AnswerRefusal(`item ${i}: not UTF-8`)
    if (targets(item.kind)) {
      // Its selector up to the first control byte: a placement's line
      // feed, a removal's end (`selector_length` in sidecar_answer.zig).
      const end = /[\x00-\x1f\x7f]/.exec(item.text)?.index ?? item.text.length
      const ended = placements.includes(item.kind) ? item.text[end] === '\n' : end === item.text.length
      const bytes = Buffer.byteLength(item.text.slice(0, end), 'utf8')
      if (!ended || bytes === 0 || bytes > selectorMax) throw new AnswerRefusal(`item ${i} (${item.kind}): its selector`)
      if (/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/.test(item.text.slice(end + 1))) throw new AnswerRefusal(`item ${i}: a control byte in markup`)
    } else if (item.kind === 'html') {
      if (/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/.test(item.text)) throw new AnswerRefusal(`item ${i}: a control byte in markup`)
    } else if (item.kind === 'js') {
      const v = jsonCheck(item.text, `item ${i} (js)`)
      if (!plainObject(v) || typeof v.code !== 'string' || !plainObject(v.values) || Object.keys(v).length !== 2) {
        throw new AnswerRefusal(`item ${i} (js): not {"code":"...","values":{...}}`)
      }
    } else {
      const v = jsonCheck(item.text, `item ${i} (signals)`)
      if (!plainObject(v) || !Object.values(v).every(primitive)) throw new AnswerRefusal(`item ${i} (signals): not an object of names to primitives`)
    }
  }
}

// A call's answer and a live event: one event. CR LF and CR in markup are
// sent as LF; an empty line of markup is the kind or `+` alone.
export function eventOf(stamp, items) {
  let event = 'event: kissly\ndata: at ' + stamp + '\n'
  const continued = (line) => 'data: +' + (line === '' ? '' : ' ' + line) + '\n'
  for (const item of items) {
    if (placements.includes(item.kind)) {
      // Its kind and selector one line, then each line of its markup.
      const at = item.text.indexOf('\n')
      event += `data: ${item.kind} ${item.text.slice(0, at)}\n`
      for (const line of item.text.slice(at + 1).replace(/\r\n?/g, '\n').split('\n')) event += continued(line)
      continue
    }
    if (item.kind !== 'html') { event += `data: ${item.kind} ${item.text}\n`; continue }
    const lines = item.text.replace(/\r\n?/g, '\n').split('\n')
    event += 'data: html' + (lines[0] === '' ? '' : ' ' + lines[0]) + '\n'
    for (let k = 1; k < lines.length; k++) event += continued(lines[k])
  }
  return event + '\n'
}

// A document's answer script, appended after it: the stamp, then the js and
// signals items in the list's order, one a line.
export function answerScriptOf(stamp, live, items) {
  // A navigation's answer that places or removes is refused before this
  // (`items_unplaceable`): a document is the page whole.
  if (items.some((item) => targets(item.kind))) throw new AnswerRefusal('a document places or removes nothing')
  const lines = items.filter((item) => item.kind !== 'html').map((item) => `${item.kind} ${item.text}\n`).join('')
  return `<script type="kissly-answer">\nat ${stamp}${live ? ' live' : ''}\n${lines}</script>`
}

// A call's answer, whole (`sse.encode_headers`, then the event): no
// length, the connection closed after it.
export const callHead = 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n'
export const callHeaders = { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache', Connection: 'close' }
// A navigation's headers (`http_response.backfill_headers`, with the
// policy), Content-Length added by the writer.
export const policy = "script-src 'self'; object-src 'none'; base-uri 'none'"
export function documentHeaders(length) {
  return {
    'Content-Type': 'text/html; charset=utf-8', 'Content-Length': length, Connection: 'keep-alive',
    'Cache-Control': 'no-cache', 'Content-Security-Policy': policy,
  }
}

// A stream, as the server writes it (`sse.stream_status_and_headers`,
// chunks): its headers, each event one chunk, the terminating chunk. No
// `retry:` at its opening; the refusal's is one chunk, then the
// terminating chunk at once (`Connection.stream_refuse`, the engine's).
export const streamHead = 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n' +
  'X-Accel-Buffering: no\r\nTransfer-Encoding: chunked\r\n\r\n'
export const streamEndChunk = '0\r\n\r\n'
export const chunkOf = (text) => `${Buffer.byteLength(text, 'utf8').toString(16)}\r\n${text}\r\n`
export const streamOpenOf = (event) => streamHead + chunkOf(event)
export const streamRefusalOf = (retryMs) => streamHead + chunkOf(`retry: ${retryMs}\n\n`) + streamEndChunk

// The framework's own words (src/framework/failure_page.zig, `wording` and
// `notice_wording`): a failure's three outcomes and the engine's own two.
export const noticeWording = {
  nothing_applied: { heading: 'Something went wrong', paragraph: 'Nothing was changed. Please try again.', marker: 'nothing-applied' },
  failed: { heading: 'This could not be done', paragraph: 'Nothing was changed. Trying again will not help.', marker: 'failed' },
  saved_not_shown: { heading: 'Your changes were saved', paragraph: 'This page could not be shown. Your changes were saved.', marker: 'saved-not-shown' },
  out_of_date: { heading: 'This page is out of date.', paragraph: 'Nothing was changed. Reload to continue.', marker: 'out-of-date' },
  not_done: { heading: 'This could not be done', paragraph: 'Nothing was changed.', marker: 'not-done' },
}

// The engine's notice: one html item, the element of
// `engine_element_before` and `engine_element_after`, with the reference
// (32 hex) when the request held a slot. The development record is not
// written: the stand-in is a production server.
export function noticeItems(notice, reference) {
  const words = noticeWording[notice]
  const referenceText = reference === null ? '' : ` <span>Reference: ${reference}</span>`
  const text = `<div id="kissly-failure" class="tiger-web-failure" role="alert" data-tiger-web-failure="${words.marker}" ` +
    'style="position:fixed;top:0;left:0;right:0;z-index:2147483647;padding:0.75rem 1rem;background:#fff4f4;color:#222;' +
    'border-bottom:1px solid #d99;font-family:system-ui,sans-serif">' +
    `<strong>${words.heading}</strong> ${words.paragraph}${referenceText}</div>`
  return [{ kind: 'html', text }]
}

// A navigation that failed: the failure document (`navigation_body`).
export function failureDocument(outcome, reference) {
  const words = noticeWording[outcome]
  const referenceText = reference === null ? '' : `<p>Reference: ${reference}</p>\n`
  return '<!DOCTYPE html>\n<html lang="en">\n<head>\n<meta charset="utf-8">\n' +
    '<meta name="viewport" content="width=device-width, initial-scale=1">\n' +
    `<title>${words.heading}</title>\n` +
    '<style>body{font-family:system-ui,sans-serif;line-height:1.5;max-width:32rem;margin:4rem auto;padding:0 1rem;color:#222}</style>\n' +
    `</head>\n<body data-tiger-web-failure="${words.marker}">\n<h1>${words.heading}</h1>\n<p>${words.paragraph}</p>\n` +
    referenceText + '</body>\n</html>\n'
}

// A navigation's document: the html items as they are, inside a document
// that loads the engine when they are not one, then its answer script.
export function documentOf(build, stamp, live, items) {
  const markup = items.filter((item) => item.kind === 'html').map((item) => item.text).join('')
  const wrap = documentIs(markup) ? '' : `<!DOCTYPE html><html><head><meta charset="utf-8"><script src=/kissly-${build}.js></script></head><body>`
  return wrap + markup + answerScriptOf(stamp, live, items)
}
