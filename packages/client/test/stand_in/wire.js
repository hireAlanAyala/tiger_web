// The server's side of the wire, as the stand-in writes it
// (docs/plans/client-travel.md, sections 1 and 3): the checks on a render's
// list, its sum, the one `kissly` event of a call and of a live event, and
// a document's answer script. The Zig server does the same in step 4; the
// engine reads what this writes.
import crypto from 'node:crypto'

export const itemsMax = 16
export const jsonDepthMax = 16
const kindByte = { html: 1, js: 2, signals: 3 }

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
// (renderItems in packages/ts/src/items.ts), not the server's.
export function itemsCheck(items) {
  if (items.length > itemsMax) throw new AnswerRefusal(`${items.length} items, more than ${itemsMax}`)
  for (const [i, item] of items.entries()) {
    if (!Object.hasOwn(kindByte, item.kind)) throw new AnswerRefusal(`item ${i}: no kind ${item.kind}`)
    if (typeof item.text !== 'string' || !item.text.isWellFormed()) throw new AnswerRefusal(`item ${i}: not UTF-8`)
    if (item.kind === 'html') {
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
  for (const item of items) {
    if (item.kind !== 'html') { event += `data: ${item.kind} ${item.text}\n`; continue }
    const lines = item.text.replace(/\r\n?/g, '\n').split('\n')
    event += 'data: html' + (lines[0] === '' ? '' : ' ' + lines[0]) + '\n'
    for (let k = 1; k < lines.length; k++) event += 'data: +' + (lines[k] === '' ? '' : ' ' + lines[k]) + '\n'
  }
  return event + '\n'
}

// A document's answer script, appended after it: the stamp, then the js and
// signals items in the list's order, one a line.
export function answerScriptOf(stamp, live, items) {
  const lines = items.filter((item) => item.kind !== 'html').map((item) => `${item.kind} ${item.text}\n`).join('')
  return `<script type="kissly-answer">\nat ${stamp}${live ? ' live' : ''}\n${lines}</script>`
}

// A navigation's document: the html items as they are, inside a document
// that loads the engine when they are not one, then its answer script.
export function documentOf(build, stamp, live, items) {
  const markup = items.filter((item) => item.kind === 'html').map((item) => item.text).join('')
  const wrap = documentIs(markup) ? '' : `<!DOCTYPE html><html><head><meta charset="utf-8"><script src=/kissly-${build}.js></script></head><body>`
  return wrap + markup + answerScriptOf(stamp, live, items)
}
