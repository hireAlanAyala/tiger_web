// The engine: the browser's side of a page (docs/plans/client-light-state.md
// and client-travel.md). It reads the markers the build wrote into the
// project's markup, ties each to the function the build compiled for it,
// holds the page's signals, sends `operation.<name>(id, data)` as an
// ordinary request, keeps a live page's stream, and puts every answer in
// place by the arrival rules (arrival.js), in one uninterrupted step.
//
// The page is the build's: what it wrote and compiled, the engine runs, and
// nothing else. The markers, each naming a compiled function by its id:
//   data-k-h-<event>="<id>"          a handler (`on<event>`)
//   <!--k:<id>-->text<!--/k-->       a `{{ }}` in text
//   data-k-a-<id>                    an attribute with `{{ }}` in its value
//   <script type="kissly">           a signals script, its `sig`s first
// The build's table (`project.generated.js`, made in the single file
// beside this one by bundle.js) gives:
//   development  true in development: reports, and the record tests read
//   routes       operation -> { method, path, params, live, read }
//   handlers     id -> function ($ks, $kf, operation, event), `this` the element
//   texts        id -> function ($ks, $kf), `this` the element
//   attrs        id -> { n: the attribute's name (`_content`: the
//                element's text), p: its parts, text and the ids of texts }
//   scripts      scriptKey -> function ($ks, $kf, operation) -> its functions
//   codes        a js item's code -> function (values)
// $ks is the page's signals by name, $kf the signals scripts' functions.
import * as dom from './dom.js'
import { morph } from './vendor/morph.js'
import { readSignals, scriptKey } from './signals_script.js'
import { EventReader, WireError, answerRead, answerScriptRead } from './wire.js'
import * as arrival from './arrival.js'
import { development, routes, handlers, texts, attrs, scripts, codes } from './project.generated.js'

// No reply (section 6): a call whose response has not begun within this
// rejects with NoReply. A waiting policy, set beside the server's bound on a
// whole request (10 s), its two CALLs of 5 s and the kernel's limits: a
// response that began is waited for, since rejecting a slow answer invites
// a second press of a write that was applied.
const replyBeginMs = 30000
// A stream's waits (section 5). The server's numbers are constants.zig's
// `live_*`.
//
// Silence: the server writes to every open stream at least once a
// heartbeat (live_heartbeat_ms, 30 s: an event, or an empty comment). A
// stream that gave no byte for two heartbeats and 10 s more (one heartbeat
// may be late behind a send of up to live_send_max_ms; 10 s for the network)
// is not one the server is writing to that reaches this page: something
// between holds it, or the connection died without a word. The engine
// closes it and opens it again as it does one that ended. The timer is set
// again at every chunk, so a browser that runs timers late (a tab in the
// background) only finds a silent stream later, never a live one silent.
const streamSilenceMs = 2 * 30000 + 10000
// The wait before a stream is opened again: what the server said in
// `retry:`, held to this range. The least is the least the server says
// (live_session_retry_ms, 1 s), and what the engine waits when the server
// said nothing: `retry: 0` or a server that ends every stream at once is
// one request a second from a page, not a loop. The most is above the most
// the server says (live_retry_max_ms, 60 s, spread up by 20 %: 72 s): a
// larger number is not the server's, and a page told to wait a day would
// be dead.
const streamRetryMinMs = 1000
const streamRetryMaxMs = 120000
// A stream that fails again and again (an opening that ends without an
// event: refused for room, cut, an error page; one that cannot be read; a
// silent one) is opened more slowly each time: the least wait doubled per
// failure in a row, up to this, and never less than the server said. 60 s
// is the server's own longest wait for room (live_retry_max_ms): a page
// left open asks a server that cannot serve it once a minute. Spread by
// live_spread_percent either way, as the server spreads its own, so the
// pages a restart cut do not come back in step.
const streamBackoffMaxMs = 60000
const streamSpreadPercent = 20
// After this many failures in a row of one stream the page says so. Two: one
// failure is an ordinary cut or a deploy, met by the next opening; a second
// in a row is a page that is not being updated, for at least a few seconds
// and by silence for over two minutes.
const streamFailuresNotice = 2
const liveNoticeText = 'This page is not receiving live updates.'
// The order of dispatch is a u32 in the CALL; 0 is no page. A page that has
// made this many calls makes no more.
const orderMax = 2 ** 32 - 1
// Development keeps the last of each kind of record and the last lines of
// its box: a page left open for a day must not grow without bound.
const recordMax = 1000
const reportLinesMax = 50

const htmlNamespace = 'http://www.w3.org/1999/xhtml'
const failureId = arrival.failureId
const handlerPrefix = 'data-k-h-'
const attributePrefix = 'data-k-a-'
const markerId = /^\s*(\d{1,9})\s*$/
const attributeMarker = /^data-k-a-(\d{1,9})$/
// A whole document, as the SDK says (packages/ts/src/items.ts).
const documentStart = /^\s*<(?:!doctype|html)/i
// HTML's true-or-false attributes: present or absent.
const booleanAttributes = new Set(['hidden', 'disabled', 'checked', 'selected', 'readonly',
  'required', 'multiple', 'open', 'inert', 'autofocus', 'novalidate', 'formnovalidate',
  'allowfullscreen', 'async', 'defer', 'nomodule', 'reversed', 'ismap', 'loop', 'muted',
  'controls', 'autoplay', 'playsinline', 'default', 'itemscope'])
const has = (object, key) => Object.prototype.hasOwnProperty.call(object, key)

// A second copy of the engine on one page (a second head glued into a page)
// does nothing. The first leaves its mark under a symbol: the window gives
// an element its id as a name (`<html id="kissly">` is `window.kissly`
// before the engine sets it), and no markup names a symbol.
const mark = Symbol.for('kissly')
const second = globalThis[mark] === true

// --- development: reports and the record -----------------------------------

const record = { decisions: [], reports: [], effects: [], errors: [], applyMs: [], answers: [],
  waits: [] }
let reportsHeld = []
let answerScriptDone = false

function remember(list, entry) {
  if (!development) return
  list.push(entry)
  if (list.length > recordMax) list.shift()
}

// In development, said on the console and in a box after <body>, outside
// what any swap draws. A report made while the parser runs (the policy's,
// as an attribute is set) waits until the answer script is read: a box
// placed then would stand after it, and it would no longer be the
// document's last node.
function report(kind, detail) {
  if (!development) return
  remember(record.reports, { kind, detail })
  const line =
    `kissly (development): ${kind}: ${typeof detail === 'string' ? detail : JSON.stringify(detail)}`
  console.warn(line)
  if (!answerScriptDone || dom.body(document) === null) reportsHeld.push(line)
  else reportLine(line)
}

function reportLine(line) {
  let box = dom.getElementById(document, 'kissly-development')
  if (box === null) {
    box = dom.createElement(document, 'div')
    dom.setAttribute(box, 'id', 'kissly-development')
    dom.setAttribute(box, 'role', 'status')
    dom.insertAdjacentElement(dom.body(document), 'afterend', box)
  }
  const paragraph = dom.createElement(document, 'p')
  dom.textContentSet(paragraph, line)
  dom.append(box, paragraph)
  while (dom.childElementCount(box) > reportLinesMax) dom.remove(dom.firstElementChild(box))
}

function failed(what, error) {
  remember(record.errors, String(error && error.message !== undefined ? error.message : error))
  console.error('kissly:', what, error)
}

// --- signals ---------------------------------------------------------------

const store = new Map() // name -> { value }
let functions = Object.create(null)
let instances = new Map() // scriptKey -> { functions }
let ready = false
let inStep = false
let redrawing = false

function primitive(value) {
  const type = typeof value
  return type === 'string' || type === 'boolean' || (type === 'number' && Number.isFinite(value))
}

class PageError extends Error {}

// A signal's assignment redraws at once, so the page is redrawn before the
// next line runs; inside the step of an answer, once at its end.
const signalsByName = new Proxy(Object.create(null), {
  get(_, name) {
    if (typeof name !== 'string') return undefined
    const entry = store.get(name)
    // A name nothing declares reads as undefined, as a bare name would.
    return entry === undefined ? undefined : entry.value
  },
  set(_, name, value) {
    if (!primitive(value)) {
      throw new TypeError(`${String(name)}: a signal holds a boolean, a finite number or a string, not ${value === null ? 'null' : typeof value}`)
    }
    const entry = store.get(name)
    if (entry === undefined) {
      report('a signal no script on the page declares (not set)', name); return true
    }
    // A binding shows signals and sets none: one that did would change
    // what the bindings drawn before it in the same pass were given.
    if (redrawing) {
      report('a binding assigned a signal while the page was drawn (not set)', name); return true
    }
    if (!Object.is(entry.value, value)) { entry.value = value; if (!inStep) redraw() }
    return true
  },
})
const functionsByName = new Proxy(Object.create(null), { get: (_, name) => functions[name] })

// Every signals script on the page, read: its first values and its key.
// A script the build never compiled declares nothing.
function declarations() {
  const values = new Map()
  const keys = []
  for (const script of dom.querySelectorAllOf(document, 'script[type="kissly" i]')) {
    if (dom.namespaceURI(script) !== htmlNamespace) continue
    const { sigs, code } = readSignals(dom.textContent(script))
    const key = scriptKey(sigs.map(([name]) => name), code)
    if (!has(scripts, key)) {
      report('a signals script the build never saw (nothing runs)',
        dom.textContent(script).slice(0, 80)); continue
    }
    for (const [name, text] of sigs) {
      if (values.has(name))
        throw new PageError(`the signal "${name}" is declared twice on this page`)
      let value
      try { value = JSON.parse(text) } catch {
        throw new PageError(`the first value of "${name}" is not JSON: ${text}`)
      }
      if (!primitive(value)) throw new PageError(
        `the first value of "${name}" is not a boolean, a finite number or a string`)
      values.set(name, value)
    }
    keys.push(key)
  }
  return { values, keys }
}

// A signal not yet live is made with its `sig` value; a live one keeps its
// value; one no script declares any more ends (client-light-state.md,
// "When an answer arrives", 7). A script's functions are made once while it
// is on the page.
function declarationsApply() {
  const { values, keys } = declarations()
  for (const [name, value] of values) if (!store.has(name)) store.set(name, { value })
  for (const name of [...store.keys()]) if (!values.has(name)) store.delete(name)
  const next = new Map()
  const nextFunctions = Object.create(null)
  for (const key of keys) {
    const instance = instances.get(key) ??
      { functions: scripts[key](signalsByName, functionsByName, operation) }
    next.set(key, instance)
    for (const [name, fn] of Object.entries(instance.functions)) {
      if (name in nextFunctions) throw new PageError(
        `the function "${name}" is declared by two signals scripts on this page`)
      nextFunctions[name] = fn
    }
  }
  instances = next
  functions = nextFunctions
}

// --- handlers --------------------------------------------------------------

const wired = new WeakMap() // element -> the event types listened to

function listener(event) {
  const element = event.currentTarget
  const text = dom.getAttribute(element, handlerPrefix + event.type)
  // The element has no handler of this type now (an answer's markup took
  // it away; the listener stays): the event is the browser's, a form's own
  // submit too.
  if (text === null) return
  // A native form is kept for Enter, autofill and validation; the browser's
  // own submit is not.
  if (event.type === 'submit') event.preventDefault()
  if (!ready || inStep) return
  const id = markerId.exec(text)
  if (id === null || !has(handlers, id[1])) {
    report('a handler the build never marked (nothing runs)', text); return
  }
  let result
  try {
    result = handlers[id[1]].call(element, signalsByName, functionsByName, operation, event)
  } catch (error) { failed('a handler threw', error); return }
  if (result === false) event.preventDefault()
}

function wire(element) {
  if (!dom.hasAttributes(element)) return
  for (const attribute of dom.attributes(element)) {
    if (!attribute.name.startsWith(handlerPrefix)) continue
    const type = attribute.name.slice(handlerPrefix.length)
    let types = wired.get(element)
    if (types === undefined) wired.set(element, (types = new Set()))
    if (types.has(type)) continue
    types.add(type)
    dom.addEventListener(element, type, listener)
  }
}

function wireTree(node) {
  if (dom.nodeType(node) !== Node.ELEMENT_NODE) return
  wire(node)
  for (const element of dom.querySelectorAll(node, '*')) wire(element)
}

// --- {{ }} -----------------------------------------------------------------

let textBindings = [] // { node, element, part }
let attributeBindings = [] // { element, name, kind, parts }

function textPart(id) {
  if (has(texts, id)) return { id, fn: texts[id] }
  report('a {{ }} the build never marked (left as the server wrote it)', id)
  return null
}

// `_content` is the build's name for a textarea's text, which is its value,
// and for the text of another element whose text holds no markers (a
// raw-text element such as <title>).
function kindOf(element, name) {
  if (name === '_content') return element instanceof HTMLTextAreaElement ? 'value' : 'text'
  if (name === 'value' && (element instanceof HTMLInputElement ||
    element instanceof HTMLSelectElement ||
    element instanceof HTMLTextAreaElement)) return 'value'
  if (name === 'checked' && element instanceof HTMLInputElement) return 'checked'
  return booleanAttributes.has(name) ? 'boolean' : 'attribute'
}

function attributeParts(element) {
  let byName = null
  for (const attribute of dom.attributes(element)) {
    if (!attribute.name.startsWith(attributePrefix)) continue
    const id = attributeMarker.exec(attribute.name)
    if (id === null || !has(attrs, id[1])) {
      report('a bound attribute the build never marked (nothing bound)',
        attribute.name); continue
    }
    const entry = attrs[id[1]]
    const parts = entry.p.map((part) => (typeof part === 'number' ? textPart(String(part)) : part))
    if (parts.includes(null)) continue
    byName ??= new Map()
    byName.set(entry.n, parts)
  }
  return byName
}

// Every binding under `top`, found again after each answer.
function scan(top) {
  textBindings = []
  attributeBindings = []
  const walker = dom.createTreeWalker(document, top, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_COMMENT)
  for (let node = walker.currentNode; node !== null; node = walker.nextNode()) {
    if (dom.nodeType(node) === Node.COMMENT_NODE) textBindingFind(node)
    else if (dom.hasAttributes(node)) {
      const byName = attributeParts(node)
      if (byName === null) continue
      for (const [name, parts] of byName) {
        attributeBindings.push(
          { element: node, name, kind: kindOf(node, name.toLowerCase()), parts })
      }
    }
  }
}

// <!--k:<id>-->text<!--/k-->: the text between is the binding's. An empty
// text (no node between the markers) gets a node to hold it.
function textBindingFind(comment) {
  const data = comment.data
  if (!data.startsWith('k:')) return
  const id = markerId.exec(data.slice(2))
  if (id === null) return
  let fill = dom.nextSibling(comment)
  if (fill !== null && dom.nodeType(fill) === Node.COMMENT_NODE && fill.data === '/k') {
    fill = dom.createTextNode(document, '')
    dom.insertBefore(dom.parentNode(comment), fill, dom.nextSibling(comment))
  }
  if (fill === null || dom.nodeType(fill) !== Node.TEXT_NODE) return
  const end = dom.nextSibling(fill)
  if (end === null || dom.nodeType(end) !== Node.COMMENT_NODE || end.data !== '/k') return
  const part = textPart(id[1])
  if (part !== null) textBindings.push({ node: fill, element: dom.parentElement(comment), part })
}

function shown(value) {
  return value === null || value === undefined ? '' : String(value)
}

function evaluate(part, element) {
  try { return part.fn.call(element, signalsByName, functionsByName) } catch (error) {
    failed(`{{ }} ${part.id} threw`, error); return undefined
  }
}

// An attribute of one part is the expression's value (true or false for a
// boolean one); of several, their text joined.
function attributeValue(binding) {
  if (binding.parts.length === 1 && typeof binding.parts[0] !== 'string')
    return evaluate(binding.parts[0], binding.element)
  let text = ''
  for (const part of binding.parts)
    text += typeof part === 'string' ? part : shown(evaluate(part, binding.element))
  return text
}

// A control's value and checked state are its properties, never its
// attributes: the attribute is the server's, the property the person's.
function redraw() {
  redrawing = true
  try {
    for (const binding of textBindings) {
      const text = shown(evaluate(binding.part, binding.element))
      if (dom.nodeValue(binding.node) !== text) dom.nodeValueSet(binding.node, text)
    }
    for (const binding of attributeBindings) {
      const value = attributeValue(binding)
      const element = binding.element
      if (binding.kind === 'value') {
        const text = shown(value); if (element.value !== text) element.value = text
      }
      else if (binding.kind === 'checked') {
        if (element.checked !== Boolean(value)) element.checked = Boolean(value)
      }
      else if (binding.kind === 'text') {
        const text = shown(value)
        if (dom.textContent(element) !== text) dom.textContentSet(element, text)
      }
      else if (binding.kind === 'boolean') {
        if (dom.hasAttribute(element, binding.name) !== Boolean(value))
          dom.toggleAttribute(element, binding.name, Boolean(value))
      }
      else {
        const text = shown(value)
        if (dom.getAttribute(element, binding.name) !== text)
          dom.setAttribute(element, binding.name, text)
      }
    }
  } finally {
    redrawing = false
  }
}

// --- an answer's facts -----------------------------------------------------

let state = arrival.initial('')

// The engine keeps an empty element for the failure notice at the end of
// <body> unless the page has one (section 3). It is the engine's own: a
// whole document that arrives does not hold it, so it is taken out before
// that swap and put back after.
let failureBox = null
function failureBoxKeep() {
  if (dom.getElementById(document, failureId) !== null) return
  if (failureBox === null) {
    failureBox = dom.createElement(document, 'div')
    dom.setAttribute(failureBox, 'id', failureId)
    dom.setAttribute(failureBox, 'role', 'alert')
  }
  dom.append(dom.body(document), failureBox)
}

// -> { document: the parsed document or null, tops: its top-level elements
// (a document's: its body) }
function markupParse(text) {
  if (documentStart.test(text)) {
    const parsed = new DOMParser().parseFromString(text, 'text/html')
    return { document: parsed, tops: [dom.body(parsed)] }
  }
  const template = dom.createElement(document, 'template')
  dom.innerHTMLSet(template, text)
  const tops = []
  for (let node = dom.firstChild(template.content); node !== null; node = dom.nextSibling(node))
    if (dom.nodeType(node) === Node.ELEMENT_NODE) tops.push(node)
  return { document: null, tops }
}

// The page as the arrival rules read it (arrival.js, `targetFacts`): each
// read is dom.js's, so no name in the markup stands between a rule and the
// element it is about.
const page = {
  byId: (id) => dom.getElementById(document, id),
  id: dom.id,
  parent: dom.parentElement,
  contains: dom.contains,
  isBody: (element) => element === dom.body(document),
}

function factsOf(answer, call, stream) {
  const parsed = []
  const items = []
  const brought = new Set() // ids an earlier item of this answer brings
  answer.items.forEach((item, index) => {
    if (item.kind !== 'html') { items.push({ kind: item.kind }); return }
    const markup = markupParse(item.text)
    parsed[index] = markup
    if (markup.document !== null) {
      items.push({ kind: 'html', targets: [arrival.targetFacts(state, page, null, brought)] })
      return
    }
    items.push({ kind: 'html',
      targets: markup.tops.map((top) => arrival.targetFacts(state, page, dom.id(top), brought)) })
    for (const top of markup.tops) {
      brought.add(dom.id(top))
      for (const element of dom.querySelectorAll(top, '[id]')) brought.add(dom.id(element))
    }
  })
  return { parsed, facts: { build: answer.build, sum: answer.sum, call, stream, items } }
}

// --- an answer, in one step (section 7) ------------------------------------

const ignoreMorph = 'data-ignore-morph'

// A whole document replaces <body> and sets the title; the rest of <head>
// is left (a new stylesheet is a new build). The failure notice is kept: a
// page's own element by the morph's own data-ignore-morph on both sides,
// the engine's taken out and put back.
function documentApply(parsed) {
  const body = dom.body(parsed)
  const old = dom.body(document)
  const failure = dom.getElementById(document, failureId)
  const failureNew = dom.getElementById(parsed, failureId)
  let detached = null
  if (failure !== null && failureNew !== null) {
    dom.setAttribute(failure, ignoreMorph, ''); dom.setAttribute(failureNew, ignoreMorph, '')
  }
  else if (failure !== null && failure === failureBox) { detached = failure; dom.remove(failure) }
  try { morph(old, fragmentOf(body), 'inner') } finally {
    if (failure !== null) dom.removeAttribute(failure, ignoreMorph)
  }
  for (const { name, value } of dom.attributes(body))
    if (dom.getAttribute(old, name) !== value) dom.setAttribute(old, name, value)
  for (const { name } of [...dom.attributes(old)])
    if (!dom.hasAttribute(body, name)) dom.removeAttribute(old, name)
  if (detached !== null && dom.getElementById(document, failureId) === null)
    dom.append(old, detached)
  if (dom.title(document) !== dom.title(parsed)) dom.titleSet(document, dom.title(parsed))
}

function fragmentOf(element) {
  const fragment = dom.createDocumentFragment(document)
  for (const child of [...dom.childNodes(element)]) dom.appendChild(fragment, child)
  return fragment
}

function markupApply(parsed, step) {
  const markup = parsed[step.item]
  const top = markup.tops[step.target]
  if (step.action !== 'apply') {
    const why = step.action !== 'skip-nested' ? '' :
      ': another live operation drew there first and keeps it; this one draws nothing'
    report(`markup not applied (${step.action}${why})`,
      dom.getAttribute(top, 'id') ?? dom.nodeName(top).toLowerCase()); return
  }
  if (markup.document !== null) { documentApply(markup.document); return }
  // Still on the page when its turn comes, or an earlier item removed it.
  const old = dom.getElementById(document, dom.id(top))
  if (old === null) {
    report('markup not applied (skip-missing: an earlier item of the answer removed it)',
      dom.id(top)); return
  }
  morph(old, top, 'outer')
}

// One signals or js item. Whatever it holds, the items after it are run.
function effectRun(item) {
  try { effectApply(item) } catch (error) {
    failed(`a ${item.kind} item could not be run (the rest is still applied)`, error)
  }
}

function effectApply(item) {
  let value
  try { value = JSON.parse(item.text) } catch {
    report(`a ${item.kind} item that is not JSON`, item.text.slice(0, 80)); return
  }
  // The server writes an object for either kind; anything else is not its.
  if (value === null || typeof value !== 'object' || Array.isArray(value) ||
    (item.kind === 'js' && typeof value.code !== 'string')) {
    report(`a ${item.kind} item that is not what the server writes (not run)`,
      item.text.slice(0, 80)); return
  }
  if (item.kind === 'signals') {
    for (const [name, next] of Object.entries(value)) {
      const entry = store.get(name)
      if (entry === undefined) {
        report('a signal no script on the page declares (not set)', name); continue
      }
      if (!primitive(next)) {
        report('a signal value that is not a boolean, a finite number or a string',
          name); continue
      }
      entry.value = next
    }
    remember(record.effects, ['signals', value])
    return
  }
  if (!has(codes, value.code)) {
    report('js code the build never compiled (not run)', value.code); return
  }
  remember(record.effects, ['js', value.code])
  try { codes[value.code](value.values) } catch (error) {
    failed('a js item threw (the rest is still applied)', error);
    report('a js item threw (the rest is still applied)', String(error))
  }
}

// One answer, in one uninterrupted step. `via` names how it came, for the
// record. Returns the decision, always: an answer the engine could not
// read off the page or decide on is said, and is an answer it is done with.
function receive(answer, via, call, stream) {
  try { return received(answer, via, call, stream) } catch (error) {
    failed('an answer could not be applied', error)
    return { apply: false, reason: 'could not be applied', steps: [], resolve: true,
      stopStreams: false }
  }
}

function received(answer, via, call, stream) {
  const started = performance.now()
  const { parsed, facts } = factsOf(answer, call, stream)
  const result = arrival.arrive(state, facts)
  state = result.state
  const decision = result.decision
  remember(record.decisions, {
    via, op: call === null ? null : call.op, order: call === null ? null : call.order,
    key: stream === null ? null : stream.key, sum: answer.sum, apply: decision.apply,
    reason: decision.reason,
    actions: decision.steps.filter((s) => s.action !== 'run').map((s) => s.action),
  })
  remember(record.answers, { via, sum: answer.sum, items: answer.items })
  if (decision.stopStreams) {
    streamsStop(); report('an answer of another build: streams closed and not opened again',
      answer.build)
  }
  if (!decision.apply) { report('answer ignored', decision.reason); return decision }
  // The engine's own line in the failure notice's element is not markup an
  // answer may morph: taken out, and put back after (liveNotice).
  if (liveNoticeElement !== null) dom.remove(liveNoticeElement)
  inStep = true
  try {
    // The markup first, then the page read again from what it put in
    // place, then the signals and js (arrival.js orders the steps so).
    for (const step of decision.steps) if (step.action !== 'run') markupApply(parsed, step)
    pageRead()
    for (const step of decision.steps) if (step.action === 'run') effectRun(answer.items[step.item])
  } catch (error) {
    failed('an answer could not be applied', error)
  } finally {
    inStep = false
  }
  redraw()
  liveNotice()
  remember(record.applyMs, performance.now() - started)
  if (development) unmarkedBraces(dom.body(document))
  return decision
}

// The page's handlers, signals and bindings, read from what is on it.
function pageRead() {
  failureBoxKeep()
  wireTree(dom.body(document))
  declarationsApply()
  scan(dom.documentElement(document))
}

// --- calls (section 6) -----------------------------------------------------

class NoReply extends Error {
  constructor(message, detail) {
    super(message)
    this.name = 'NoReply'
    this.detail = detail
  }
}

// The page's identity for its calls: drawn at load, never zero.
function pageIdDraw() {
  const bytes = new Uint8Array(16)
  crypto.getRandomValues(bytes)
  if (bytes.every((b) => b === 0)) bytes[15] = 1
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('')
}
const pageId = pageIdDraw()
let order = 0
let build = ''

// An id as the server reads one in a path (src/framework/parse.zig,
// id_parse; the SDK's idParse): 32 lowercase hexadecimal digits, dashes
// anywhere among them. The server matches a route's `:id` against nothing
// else, so nothing else is sent. Its alphabet has no dot, slash, percent or
// question mark: an id is always exactly the one segment it was written
// into, in any encoding, and never `.` or `..`, which a URL resolves away
// (`/a/../b` is `/b`: another operation).
const idText = /^-*(?:[0-9a-f]-*){32}$/

// A new id, for a record the page is about to create: 32 lowercase
// hexadecimal digits, the shape `idText` takes and the server reads, and
// never all zero, which the server reads as no id (parse.zig,
// route_params_id). 128 bits from crypto.getRandomValues, taken when the
// engine loads: it is there on a page served over plain http, where
// crypto.randomUUID is not.
const randomValues = crypto.getRandomValues.bind(crypto)
const hexDigits = '0123456789abcdef'
function genId() {
  const bytes = new Uint8Array(16)
  for (;;) {
    randomValues(bytes)
    let text = ''
    for (const byte of bytes) text += hexDigits[byte >> 4] + hexDigits[byte & 15]
    if (text !== '0'.repeat(32)) return text
  }
}

// The route's path with the id in its place: each segment is the route's
// own text or the id, never text of the caller's that could hold a slash.
function pathOf(name, id) {
  const segments = routes[name].path.split('/')
  const takes = segments.includes(':id')
  if (!takes && id !== null && id !== undefined)
    throw new TypeError(`operation.${name}: this operation takes no id; call it with null`)
  if (takes && (id === null || id === undefined))
    throw new TypeError(`operation.${name}: this operation takes an id`)
  if (takes && (typeof id !== 'string' || !idText.test(id))) {
    throw new TypeError(`operation.${name}: ${JSON.stringify(id)}: an id is 32 lowercase ` +
      'hexadecimal digits, with or without dashes')
  }
  return segments.map((segment) => {
    if (segment === ':id') return id
    // A second parameter of a path (`:sub_id`) has no place in a call yet.
    if (segment.startsWith(':')) throw new TypeError(
      `operation.${name}: its route's path has "${segment}", which a call cannot give`)
    return segment
  }).join('/')
}

function requestOf(name, id, data) {
  const route = routes[name]
  const path = pathOf(name, id)
  // cache 'no-store': an answer is never the browser's cache's, and a request
  // does not wait on the cache's entry for its address. Firefox holds a
  // second request of an address until the first has ended, and a stream
  // does not end: a second tab of a live page would have no stream. Without
  // it Firefox's fetch also resolves at the first byte of a body, not at
  // the headers, and a response would begin later there than elsewhere.
  const init = { method: route.method, headers: {}, credentials: 'same-origin', cache: 'no-store' }
  if (route.method !== 'GET') {
    init.headers['content-type'] = 'application/json'
    init.body = JSON.stringify(data ?? {})
    return { url: path, init }
  }
  const query = new URLSearchParams()
  for (const [key, value] of Object.entries(data ?? {})) {
    if (!route.params.includes(key))
      throw new TypeError(`operation.${name}: the route does not declare "${key}"`)
    if (!primitive(value))
      throw new TypeError(`operation.${name}: "${key}" is not a string, a number or a boolean`)
    // URLSearchParams writes a lone surrogate as U+FFFD: another value.
    if (typeof value === 'string' && !value.isWellFormed())
      throw new TypeError(`operation.${name}: "${key}" is not well-formed text`)
    query.set(key, typeof value === 'string' ? value : JSON.stringify(value))
  }
  const search = query.toString()
  return { url: search === '' ? path : path + '?' + search, init }
}

function headersOf(request, callOrder, extra) {
  return { ...request.init.headers, 'Kissly-Request': `${pageId} ${callOrder}`,
    'Kissly-Build': build, ...extra }
}

// Every call the page made and the engine has not finished with, by its
// order. An entry is made in one place (callMake) and leaves in one
// (settle), so a promise handed out always settles:
//   call      { op, order, read }
//   expire    what its carrier does when the time for a response to begin
//             is up (a request: callPlain; a stream: callExpire)
//   expired   that time is up and a response under way is waited for
//   stream    the stream it rides on, null for a call that is not live and
//             while its own answer is applied
const callsOpen = new Map()

function callMake(call) {
  const entry = { call, settled: false, resolve: null, reject: null, timer: null, expire: null,
    expired: false, stream: null }
  const promise = new Promise((resolve, reject) => { entry.resolve = resolve; entry.reject = reject })
  callsOpen.set(call.order, entry)
  entry.timer = setTimeout(() => { if (!entry.settled) entry.expire() }, options.replyBeginMs)
  return { entry, promise }
}

// The one way a call ends: resolved when the engine finished with its
// answer, rejected with the NoReply given.
function settle(entry, noReply) {
  if (entry.settled) return
  entry.settled = true
  clearTimeout(entry.timer)
  callsOpen.delete(entry.call.order)
  if (noReply === undefined) entry.resolve()
  else entry.reject(noReply)
}

// Development: a call riding on a stream is on a stream that will act (a
// request under way, a wait, or the page's return from the cache). Looked
// at after every change to a stream; a call found with nothing to settle
// it is the engine's bug, said and rejected.
function callsCheck() {
  if (!development) return
  for (const entry of [...callsOpen.values()]) {
    const stream = entry.stream
    if (stream === null) continue
    if (streams[stream.key] === stream && !stream.stopped && stream.riding === entry &&
      (stream.controller !== null || stream.timer !== null || stream.paused)) continue
    report('engine: a call was left with nothing to settle it', entry.call)
    settle(entry, new NoReply(`operation.${entry.call.op}: left unanswered by the engine`, 'engine'))
  }
}

// A call of an operation that is not live: one event on a response that
// ends. Applied at the event's blank line, not at the response's end.
// Every way out of it returns what settles the call: nothing (the engine
// finished with its answer) or the NoReply.
async function callPlain(entry, request) {
  const name = entry.call.op
  const controller = new AbortController()
  let begun = false
  entry.expire = () => {
    // A response that began is waited for (section 6).
    if (begun) return
    controller.abort()
    settle(entry, new NoReply(
      `operation.${name}: no response began within ${options.replyBeginMs} ms`, 'timeout'))
  }
  settle(entry, await plainAnswer(entry, request, controller, () => { begun = true }))
}

async function plainAnswer(entry, request, controller, began) {
  const name = entry.call.op
  let response
  try {
    response = await fetch(request.url, { ...request.init,
      headers: headersOf(request, entry.call.order, {}), signal: controller.signal })
  } catch {
    return new NoReply(`operation.${name}: the connection failed`, 'connection')
  }
  const events = new EventReader()
  let how = 'ended'
  try {
    const reader = response.body.pipeThrough(new TextDecoderStream()).getReader()
    for (;;) {
      const { value, done } = await reader.read()
      if (done) break
      // A response begins at the first byte of its body, which the engine
      // reads itself: browsers differ in when they give the headers of a
      // response whose body has not begun (Firefox holds a chunked one's
      // until its first byte), and the time to begin must not.
      began()
      for (const event of events.feed(value)) {
        if (event.event !== 'kissly') continue
        const answer = answerRead(event.data)
        reader.cancel().catch(() => {})
        const decision = receive(answer, 'call', entry.call, null)
        return decision.resolve ? undefined : new NoReply(
          `operation.${name}: its answer was not one the engine finishes with (${decision.reason})`,
          'unresolved')
      }
    }
  } catch (error) {
    how = error instanceof WireError ? 'unreadable: ' + error.message : 'cut'
  }
  return new NoReply(`operation.${name}: the response ${how === 'ended' ? 'ended' : how === 'cut' ? 'was cut' : 'was ' + how} before its answer was whole`,
    how + (events.partial ? ', with part of an event' : ', with no part of an event'))
}

// --- live streams (section 5) ----------------------------------------------

// key -> its stream:
//   key, request   the operation and the request that opens it
//   instance       the number of its opening, in the arrival rules' state
//   controller     the request under way, or null
//   begun          that request's response has given a byte of its body
//   timer          the wait before it is opened again, or null
//   paused         closed while the page is in the back/forward cache
//   stopped        replaced, or stopped with every stream: nothing more
//                  happens on it
//   riding         the call it answers with its first event, or null
//   told           the wait the server gave in `retry:`, or null
//   silence        the timer of the request under way: no byte for
//                  streamSilenceMs closes it
//   delivered      that request has given a whole event
//   failures       how many of its requests in a row failed (streamRetry)
//   silentBefore   the last of them by silence
// A stream that is not stopped has a request under way, a wait, or is
// paused: there is always something that will act on it, and so on the
// call riding on it (callsCheck).
const streams = {}
let hidden = false

function streamOpened(key, options) {
  const result = arrival.opened(state, key, options)
  state = result.state
  return result.instance
}

// The call riding on a stream, until it is settled.
function riding(stream) {
  return stream.riding !== null && !stream.riding.settled ? stream.riding : null
}

// The request under way and the wait, ended; what its request had read no
// longer counts.
function streamQuiet(stream) {
  clearTimeout(stream.timer)
  stream.timer = null
  clearTimeout(stream.silence)
  stream.silence = null
  if (stream.controller !== null) stream.controller.abort()
  stream.controller = null
  stream.begun = false
}

// Opens the stream of `key` with `request`, or replaces it: the server
// takes the same key's request as the end of the old one. A call rides on
// it, and its promise resolves at the stream's first event.
function streamOpen(key, request, { sum = null, ownsDocument = false, entry = null } = {}) {
  const previous = streams[key]
  if (previous !== undefined) {
    streamQuiet(previous)
    previous.stopped = true
    // A live call replaced before its first event: the engine is done with it.
    const replaced = riding(previous)
    if (replaced !== null) {
      remember(record.decisions, { via: 'stream', op: replaced.call.op,
        order: replaced.call.order, key, reason: 'replaced before its answer: resolved' })
      settle(replaced)
    }
  }
  const stream = {
    key, request, instance: streamOpened(key, { sum, ownsDocument }), controller: null,
    begun: false, timer: null, paused: false, stopped: false, riding: entry, told: null,
    silence: null, delivered: false,
    // A stream that replaces a failing one is the same page's part, still
    // not updated: it has to deliver to be taken for working.
    failures: previous === undefined ? 0 : previous.failures,
    silentBefore: previous === undefined ? false : previous.silentBefore,
  }
  streams[key] = stream
  if (entry !== null) {
    entry.stream = stream
    entry.expire = () => callExpire(entry, stream)
  }
  streamConnect(stream)
  callsCheck()
}

// A live call's time to begin is up. A response that began is waited for,
// and the call rejected if it ends without the answer (streamRetry); with
// none under way the call has no reply, and its stream goes on as the
// page's, no longer a call.
function callExpire(entry, stream) {
  if (stream.begun) { entry.expired = true; return }
  const connecting = stream.controller !== null
  settle(entry, new NoReply(
    `operation.${entry.call.op}: no response began within ${options.replyBeginMs} ms`, 'timeout'))
  if (!connecting) return
  streamQuiet(stream)
  streamRetry(stream, 'ended')
}

// Another build's answer arrived: every stream is closed and none opens
// again. A call riding on one is finished with.
function streamsStop() {
  for (const stream of Object.values(streams)) {
    streamQuiet(stream)
    stream.stopped = true
    const entry = riding(stream)
    if (entry !== null) settle(entry)
    if (arrival.isOpen(state, stream.key)) state = arrival.closed(state, stream.key)
  }
  liveNotice()
  callsCheck()
}

// The request under way is closed if it gives no byte for the silence's
// time, and its stream opened again.
function silenceArm(stream, controller) {
  clearTimeout(stream.silence)
  stream.silence = setTimeout(() => {
    stream.silence = null
    if (stream.controller !== controller) return
    report('a stream that gave nothing, not a heartbeat (closed, to be opened again)',
      { operation: stream.key, ms: options.silenceMs })
    streamQuiet(stream)
    streamRetry(stream, 'silent')
  }, options.silenceMs)
}

// The stream works: its failures are behind it.
function streamHeard(stream) {
  stream.silentBefore = false
  if (stream.failures === 0) return
  stream.failures = 0
  liveNotice()
}

// The page says that a part of it is not being updated, in the failure
// notice's element, while any of its streams has failed twice in a row;
// the line goes when that stream delivers again. A page of another build
// has its own notice.
let liveNoticeElement = null
function liveNotice() {
  const failing = !state.outOfDate && Object.values(streams).some((stream) =>
    !stream.stopped && stream.failures >= streamFailuresNotice)
  const box = dom.getElementById(document, failureId)
  if (!failing || box === null) {
    if (liveNoticeElement !== null) dom.remove(liveNoticeElement)
    liveNoticeElement = null
    return
  }
  if (liveNoticeElement === null) {
    liveNoticeElement = dom.createElement(document, 'p')
    dom.setAttribute(liveNoticeElement, 'data-kissly-notice', 'live')
    dom.textContentSet(liveNoticeElement, liveNoticeText)
    report('a stream failed twice in a row: the page says it is not receiving live updates',
      Object.values(streams).filter((s) => !s.stopped && s.failures > 0).map((s) => s.key))
  }
  if (dom.parentNode(liveNoticeElement) !== box) dom.append(box, liveNoticeElement)
}

async function streamConnect(stream) {
  // In the back/forward cache nothing is opened; the return opens it.
  if (hidden) { stream.paused = true; return }
  const controller = new AbortController()
  stream.controller = controller
  const instance = stream.instance
  const events = new EventReader()
  // A call's order goes on every request of its stream until its first
  // event: a refusal for room ran nothing, so the retry is still the call.
  // The document's own stream, and a reopening after the call is answered,
  // send 0: they are not calls.
  const entry = riding(stream)
  const callOrder = entry === null ? 0 : entry.call.order
  let ended = 'ended'
  stream.delivered = false
  silenceArm(stream, controller)
  try {
    const response = await fetch(stream.request.url, { ...stream.request.init,
      headers: headersOf(stream.request, callOrder, { 'Kissly-Stream': '1' }),
      signal: controller.signal })
    const reader = response.body.pipeThrough(new TextDecoderStream()).getReader()
    for (;;) {
      const { value, done } = await reader.read()
      // Ended by the engine (replaced, stopped, paused, out of time):
      // whoever ended it says what happens next.
      if (stream.controller !== controller) return
      if (done) break
      silenceArm(stream, controller)
      stream.begun = true
      // Heard from again after an event: no stream that lets one event
      // through and then holds the rest.
      if (stream.delivered) streamHeard(stream)
      for (const event of events.feed(value)) streamEvent(stream, instance, event)
      if (events.retry !== null) stream.told = events.retry
    }
  } catch (error) {
    if (stream.controller !== controller) return
    // An event over the size the engine reads (wire.js): the response is
    // read no further, and the next opening would bring the same.
    if (error instanceof WireError) {
      ended = 'unreadable'
      report('a stream that cannot be read (closed, to be opened again)',
        { operation: stream.key, why: error.message })
    }
    controller.abort()
  }
  if (events.retry !== null) stream.told = events.retry
  clearTimeout(stream.silence)
  stream.silence = null
  stream.controller = null
  stream.begun = false
  streamRetry(stream, ended)
}

function streamEvent(stream, instance, event) {
  if (event.event !== 'kissly') return
  let answer
  try { answer = answerRead(event.data) } catch (error) {
    report('an event that does not parse', String(error)); return
  }
  stream.delivered = true
  if (!stream.silentBefore) streamHeard(stream)
  // The call riding on the stream is taken off it while its answer is
  // applied: the answer's own js may replace the stream, and the call is
  // this answer's, not one replaced before its answer.
  const entry = riding(stream)
  stream.riding = null
  if (entry !== null) entry.stream = null
  const decision = receive(answer, 'stream', entry === null ? null : entry.call,
    { key: stream.key, instance })
  if (entry === null) return
  settle(entry, decision.resolve ? undefined : new NoReply(
    `operation.${entry.call.op}: its stream was closed before its answer`, 'stream'))
  // A live call answered with the failure notice failed as any call
  // does: the server opened no stream and ended its answer. The call is
  // not sent again, and no stream of its key is opened again.
  if (decision.resolve && streams[stream.key] === stream && !stream.stopped && noticeOnly(answer))
    streamDrop(stream, entry.call)
  callsCheck()
}

// The framework's failure notice alone: one html item, its one element.
function noticeOnly(answer) {
  const [item, second] = answer.items
  if (item === undefined || second !== undefined || item.kind !== 'html') return false
  const markup = markupParse(item.text)
  const [top, other] = markup.tops
  return markup.document === null && top !== undefined && other === undefined &&
    dom.id(top) === failureId
}

function streamDrop(stream, call) {
  streamQuiet(stream)
  stream.stopped = true
  if (arrival.isOpen(state, stream.key)) state = arrival.closed(state, stream.key)
  remember(record.decisions, { via: 'stream', op: call.op, order: call.order, key: stream.key,
    reason: 'a live call answered with the notice: no stream opened' })
  liveNotice()
}

// How long before the stream is opened again (the numbers' reasons are
// beside them, at the top).
function streamWait(stream) {
  const told = stream.told === null ? options.retryMinMs :
    Math.min(Math.max(stream.told, options.retryMinMs), options.retryMaxMs)
  if (stream.failures === 0) return told
  const doubled = Math.min(options.backoffMaxMs,
    options.retryMinMs * 2 ** Math.min(stream.failures - 1, 30))
  const spread = 1 + (Math.random() * 2 - 1) * streamSpreadPercent / 100
  return Math.max(told, options.retryMinMs, doubled * spread)
}

// Ended (its lifetime, the server, a cut, a refusal for room, silence, an
// event that cannot be read): opened again with the same request, as a new
// instance, after streamWait. A request that ended as the server ends one,
// having given an event, worked; any other failed. A call riding on it
// waits through the retries until its time.
function streamRetry(stream, ended) {
  if (stream.stopped) return
  if (ended !== 'ended' || !stream.delivered) stream.failures++
  stream.silentBefore = ended === 'silent'
  liveNotice()
  if (arrival.isOpen(state, stream.key)) state = arrival.closed(state, stream.key)
  const entry = riding(stream)
  if (entry !== null && entry.expired) {
    settle(entry, new NoReply(
      `operation.${entry.call.op}: no answer within ${options.replyBeginMs} ms`, 'stream'))
  }
  const wait = streamWait(stream)
  remember(record.waits, { key: stream.key, ended, failures: stream.failures, wait })
  stream.timer = setTimeout(() => {
    stream.timer = null
    stream.instance = streamOpened(stream.key, {})
    streamConnect(stream)
    callsCheck()
  }, wait)
  callsCheck()
}

export const operation = Object.freeze(Object.fromEntries(
  Object.keys(routes).map((name) => [name, (id, data) => {
  const request = requestOf(name, id, data)
  if (order >= orderMax) throw new RangeError('this page has made its last call')
  order += 1
  const { entry, promise } = callMake({ op: name, order, read: routes[name].read })
  // A page that is out of date opens no stream: its call of a live
  // operation goes as any call, and is answered with the notice.
  if (routes[name].live && !state.outOfDate) streamOpen(name, request, { entry })
  else callPlain(entry, request)
  return promise
}])))

// The document's own operation, by its address: the key of its stream.
function documentOperation() {
  for (const [name, route] of Object.entries(routes)) {
    if (route.method !== 'GET') continue
    const pattern = route.path.replace(/[.*+?^${}()|[\]\\]/g, '\\$&').replace(':id', '[^/]+')
    if (new RegExp('^' + pattern + '$').test(location.pathname)) return name
  }
  return null
}

// --- the back/forward cache (section 5) ------------------------------------

// A page with an open request is kept out of the cache: its streams are
// closed as it goes in and opened again when it comes back.
function pageHide(event) {
  if (!event.persisted) return
  hidden = true
  for (const stream of Object.values(streams)) {
    if (stream.stopped) continue
    streamQuiet(stream)
    stream.paused = true
    if (arrival.isOpen(state, stream.key)) state = arrival.closed(state, stream.key)
  }
  callsCheck()
}

function pageShow(event) {
  if (!event.persisted) return
  hidden = false
  for (const stream of Object.values(streams)) {
    if (!stream.paused) continue
    stream.paused = false
    stream.instance = streamOpened(stream.key, {})
    streamConnect(stream)
  }
  callsCheck()
}

// --- the first fill --------------------------------------------------------

function fatal(error) {
  failed('this page could not start', error)
  const box = dom.createElement(document, 'div')
  dom.setAttribute(box, 'id', 'kissly-error')
  dom.setAttribute(box, 'role', 'alert')
  dom.textContentSet(box, `This page could not start: ${error.message ?? error}`)
  dom.prepend(dom.body(document), box)
}

// The answer script the server appended: the document's last node, or none
// (a script of that type anywhere else is not the server's).
function answerScriptFind() {
  const all = [...dom.querySelectorAllOf(document, 'script[type="kissly-answer"]')]
  const script = all.pop()
  if (script === undefined || dom.namespaceURI(script) !== htmlNamespace) return null
  for (let node = script; node !== dom.documentElement(document); node = dom.parentNode(node))
    if (dom.nextSibling(node) !== null) return null
  try { return answerScriptRead(dom.textContent(script)) } catch (error) {
    report('an answer script that does not parse', String(error)); return null
  }
}

function init() {
  const started = performance.now()
  try {
    const answer = answerScriptFind()
    answerScriptDone = true
    for (const line of reportsHeld.splice(0)) reportLine(line)
    if (answer === null) report('this document carries no answer script of the server\'s (no stamp: its calls are told it is out of date)', location.pathname)
    build = answer === null ? '' : answer.build
    state = arrival.initial(build)
    pageRead()
    ready = true
    // The document's js and signals items, once the page is filled.
    if (answer !== null) for (const item of answer.items) effectRun(item)
    redraw()
    remember(record.applyMs, performance.now() - started)
    dom.style(dom.documentElement(document)).visibility = ''
    if (development) unmarkedBraces(dom.body(document))
    if (answer !== null && answer.live) {
      const key = documentOperation()
      const request = { url: location.pathname + location.search,
        init: { method: 'GET', headers: {}, credentials: 'same-origin', cache: 'no-store' } }
      if (key === null) report('a live document whose address no route takes', location.pathname)
      else streamOpen(key, request, { sum: answer.sum, ownsDocument: true })
    }
  } catch (error) {
    fatal(error)
    dom.style(dom.documentElement(document)).visibility = ''
  }
}

// Development: a {{ }} the build never marked stays text, looked for after
// each answer. A handler the build never marked is refused by the policy,
// which the browser reports.
function unmarkedBraces(top) {
  const walker = dom.createTreeWalker(document, top, NodeFilter.SHOW_TEXT)
  for (let node = walker.nextNode(); node !== null; node = walker.nextNode()) {
    const open = node.data.indexOf('{{')
    if (open >= 0 && node.data.indexOf('}}', open) > open)
      report('a {{ }} the build never marked (shown as text)', node.data.slice(open, open + 80))
  }
}

function policyViolation(event) {
  if (event.effectiveDirective === 'script-src-attr' ||
    (event.effectiveDirective === 'script-src-elem' && event.blockedURI === 'inline')) {
    report('markup with a handler the build never marked (the policy refused it)', {
      element: event.target instanceof Node ? dom.nodeName(event.target).toLowerCase() : null,
      sample: event.sample,
      directive: event.effectiveDirective })
  }
}

// Tests shorten the waiting policy, in development only.
const options = { replyBeginMs, silenceMs: streamSilenceMs, retryMinMs: streamRetryMinMs,
  retryMaxMs: streamRetryMaxMs, backoffMaxMs: streamBackoffMaxMs }

if (!second) {
  // Hidden until the first fill (client-light-state.md, "The first load").
  dom.style(dom.documentElement(document)).visibility = 'hidden'
  if (development)
    dom.addEventListener(document, 'securitypolicyviolation', policyViolation, true)
  // Handlers on markup the developer's own code adds.
  new MutationObserver((mutations) => {
    for (const mutation of mutations) for (const node of mutation.addedNodes) wireTree(node)
  }).observe(document, { childList: true, subtree: true })
  addEventListener('pagehide', pageHide)
  addEventListener('pageshow', pageShow)
  if (dom.readyState(document) === 'loading')
    dom.addEventListener(document, 'DOMContentLoaded', init)
  else init()
  globalThis[mark] = true
  // A name of the page's, as `kissly` is: a handler, a signals script's
  // function and an answer's js all read it bare, and a page's own
  // `genId`, declared in any of them, is the one its code then means.
  globalThis.genId = genId
  globalThis.kissly = {
    operation,
    genId,
    get ready() { return ready },
    debug: !development ? null : {
      record, options, pageId,
      value: (name) => store.get(name)?.value,
      state: () => structuredClone(state),
      build: () => build,
    },
  }
}
