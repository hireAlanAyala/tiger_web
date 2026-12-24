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
//   data-k-a-<id>=1                  an attribute with `{{ }}` in its value
//                                    (the 1 is not read: it ends the name)
//   <script type=application/json data-k-s=<id>>[...]</script>
//                                    where a signals script was written:
//                                    the first values the server sends,
//                                    in the names' order, as a JSON list
// The build's table (`project.generated.js`, made in the single file
// beside this one by bundle.js) gives:
//   development  true in development: reports, and the record tests read
//   routes       operation -> { method, path, params, live, read }
//   handlers     id -> { e: the event, t: the element's tag,
//                f: function ($ks, $kf, operation, event), `this` the element }
//   texts        id -> { k: 't' in text (a comment marker) or 'a' in an
//                attribute's value, f: function ($ks, $kf), `this` the element }
//   attrs        id -> { n: the attribute's name (`_content`: the
//                element's text), t: the element's tag, b: true-or-false,
//                p: its parts, text and the ids of texts }
//   In development every entry also says where its piece is written
//   (`w`: file:line:column).
// A marker is the build's only where the build wrote it: a handler's on
// the element and for the event of its entry, an attribute's on the
// element of its entry, a text's as the kind of its entry. Anywhere else
// it runs and binds nothing, in every mode (`placeOf`).
//   scripts      id -> { names: the script's signals, first: each one's
//                first value (null: the page's list brings it),
//                functions: its functions' names, make:
//                function ($ks, $kf, operation) -> its functions }
//   codes        a js item's code -> function (values)
// $ks is the page's signals by name, $kf the signals scripts' functions.
import { morph } from './vendor/morph.js'
import { EventReader, WireError, answerRead, answerScriptRead } from './wire.js'
import * as arrival from './arrival.js'
import { development, routes, handlers, texts, attrs, scripts, codes } from './project.generated.js'

// No reply (section 6): a call whose response has not begun within this
// rejects with NoReply. A waiting policy, set beside the server's bound on a
// whole request (10 s), its two CALLs of 5 s and the kernel's limits: a
// response that began is waited for, since rejecting a slow answer invites
// a second press of a write that was applied.
const replyBeginMs = 30000
// A stream that ends is opened again after the wait the server gave in
// `retry:` (a refusal's), or this (section 5): the server gives none at a
// stream's opening.
const streamRetryMs = 1000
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
// The element a marker is on, as the table names it: its tag in lower
// case, an svg `<image>` as `img` (HTML's parser makes an `<image>` an
// `<img>` outside svg; the build writes `img` for both).
function placeOf(element) {
  const name = element.localName.toLowerCase()
  return name === 'image' ? 'img' : name
}
const whereOf = (entry) => (typeof entry.w === 'string' ? ` (${entry.w})` : '')
const attributeMarker = /^data-k-a-(\d{1,9})$/
const scriptAttribute = 'data-k-s'
// The list of first values one signals script's element holds, in UTF-16
// units. An answer is at most the server's large response (128 KiB), so a
// longer list is not the build's page: refused before it is parsed.
const scriptValuesMax = 256 * 1024
// A whole document, as the SDK says (packages/ts/src/items.ts).
const documentStart = /^\s*<(?:!doctype|html)/i
const has = (object, key) => Object.prototype.hasOwnProperty.call(object, key)

// A second copy of the engine on one page (a second head glued into a page)
// does nothing.
const second = globalThis.kissly !== undefined

// --- development: reports and the record -----------------------------------

const record = { decisions: [], reports: [], effects: [], errors: [], applyMs: [], answers: [] }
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
  if (!answerScriptDone || document.body === null) reportsHeld.push(line)
  else reportLine(line)
}

function reportLine(line) {
  let box = document.getElementById('kissly-development')
  if (box === null) {
    box = document.createElement('div')
    box.id = 'kissly-development'
    box.setAttribute('role', 'status')
    document.body.insertAdjacentElement('afterend', box)
  }
  const paragraph = document.createElement('p')
  paragraph.textContent = line
  box.append(paragraph)
  while (box.childElementCount > reportLinesMax) box.firstElementChild.remove()
}

function failed(what, error) {
  remember(record.errors, String(error && error.message !== undefined ? error.message : error))
  console.error('kissly:', what, error)
}

// --- signals ---------------------------------------------------------------

const store = new Map() // name -> { value }
let functions = Object.create(null)
let instances = new Map() // a script's id -> { functions }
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
    if (!Object.is(entry.value, value)) { entry.value = value; if (!inStep) redraw() }
    return true
  },
})
const functionsByName = new Proxy(Object.create(null), { get: (_, name) => functions[name] })

// The signals scripts' elements under `root` (a document, an element or a
// fragment), `root` itself included.
function scriptElements(root) {
  const found = [...root.querySelectorAll(`script[${scriptAttribute}]`)]
  if (root.nodeType === Node.ELEMENT_NODE && root.matches(`script[${scriptAttribute}]`))
    found.unshift(root)
  return found.filter((script) => script.namespaceURI === htmlNamespace)
}

// What the signals scripts' elements declare: each signal's first value,
// and the scripts' ids. The engine parses JSON and nothing else: the names
// and the code are the table's. Refused whole (a PageError) when an element
// names no script of the table, a script is there twice, its list is not
// the list the table says (a JSON list of as many values as the script has
// from the server, each a boolean, a finite number or a string), or two
// scripts declare one signal or one function.
function declarations(elements) {
  const values = new Map()
  const ids = []
  const functionsSeen = new Set()
  for (const script of elements) {
    const id = markerId.exec(script.getAttribute(scriptAttribute))
    if (id === null || !has(scripts, id[1])) throw new PageError(
      `a signals script the build never wrote: ${scriptAttribute}="${script.getAttribute(scriptAttribute)}"`)
    if (ids.includes(id[1])) throw new PageError(
      `the signals script ${id[1]} is on this page twice`)
    const { names, first, functions: declared } = scripts[id[1]]
    const text = script.textContent
    if (text.length > scriptValuesMax) throw new PageError(
      `the first values of the signals script ${id[1]} are longer than ${scriptValuesMax}`)
    let sent
    try { sent = JSON.parse(text) } catch {
      throw new PageError(`the first values of the signals script ${id[1]} are not JSON`)
    }
    const expected = first.filter((value) => value === null).length
    if (!Array.isArray(sent) || sent.length !== expected) throw new PageError(
      `the signals script ${id[1]} takes ${expected} first values from the server`)
    let next = 0
    names.forEach((name, index) => {
      if (values.has(name))
        throw new PageError(`the signal "${name}" is declared twice on this page`)
      const value = first[index] === null ? sent[next++] : first[index]
      if (!primitive(value)) throw new PageError(
        `the first value of "${name}" is not a boolean, a finite number or a string`)
      values.set(name, value)
    })
    for (const name of declared) {
      if (functionsSeen.has(name)) throw new PageError(
        `the function "${name}" is declared by two signals scripts on this page`)
      functionsSeen.add(name)
    }
    ids.push(id[1])
  }
  return { values, ids }
}

// A signal not yet live is made with its first value; a live one keeps its
// value; one no script declares any more ends (client-light-state.md,
// "When an answer arrives", 7). A script's functions are made once while it
// is on the page.
function declarationsApply() {
  const { values, ids } = declarations(scriptElements(document))
  for (const [name, value] of values) if (!store.has(name)) store.set(name, { value })
  for (const name of [...store.keys()]) if (!values.has(name)) store.delete(name)
  const next = new Map()
  const nextFunctions = Object.create(null)
  for (const id of ids) {
    const instance = instances.get(id) ??
      { functions: scripts[id].make(signalsByName, functionsByName, operation) }
    next.set(id, instance)
    Object.assign(nextFunctions, instance.functions)
  }
  instances = next
  functions = nextFunctions
}

// What the page's signals scripts will be once an answer's markup is in
// place, checked before any of it is: the elements the page keeps (those
// outside what the answer replaces) and the ones the answer brings. An
// answer whose scripts cannot stand together (a script twice, a signal or
// a function declared twice, a list that is not the table's) is refused
// whole, and the page stays as it was. Returns why, or null.
function declarationsRefusal(parsed, steps) {
  const replaced = []
  const brought = []
  for (const step of steps) {
    if (step.action !== 'apply') continue
    const markup = parsed[step.item]
    if (markup.document !== null) {
      replaced.push(document.body); brought.push(markup.document.body); continue
    }
    const top = markup.tops[step.target]
    // The element it replaces: the page's, or one an earlier item of this
    // answer brings.
    let old = document.getElementById(top.id)
    for (const root of brought) {
      if (old !== null) break
      old = root.id === top.id ? root :
        [...root.querySelectorAll('[id]')].find((element) => element.id === top.id) ?? null
    }
    if (old !== null) replaced.push(old)
    brought.push(top)
  }
  const stay = [...scriptElements(document), ...brought.flatMap((root) => scriptElements(root))]
    .filter((script) => !replaced.some((element) => element.contains(script)))
  try {
    declarations(stay)
  } catch (error) {
    if (error instanceof PageError) return error.message
    throw error
  }
  return null
}

// --- handlers --------------------------------------------------------------

const wired = new WeakMap() // element -> the event types listened to
// On <body> some events are the window's (HTML, "window-reflecting body
// element event handler set" and the window's own handlers): the browser's
// own `<body onload>` is `window.onload`. The engine listens on the window
// for the ones the body names; the handler's `this` is the window.
//
// Which events they are is the browser's to say, not a list kept here. An
// `on<event>` property that the body element's own interface declares and
// the window has too is one (HTML gives the body the window's handlers by
// that interface; Chromium and WebKit declare the reflecting ones there as
// well). For the rest the browser is asked: a handler set on a body
// element through a reflecting property is the window's afterwards. Asked
// once, of a body element that is in no document; the window's own handler
// is put back at once.
function windowEventsFind() {
  const found = new Set()
  const probe = document.createElement('body')
  const mark = () => {}
  for (const name in window) {
    if (!name.startsWith('on') || !(name in probe)) continue
    if (Object.hasOwn(HTMLBodyElement.prototype, name)) { found.add(name.slice(2)); continue }
    const before = window[name]
    probe[name] = mark
    if (window[name] !== mark) continue
    window[name] = before
    found.add(name.slice(2))
  }
  return found
}
const windowEvents = windowEventsFind()
const windowWired = new Set()
// An image or a frame may load, or fail to, before the first fill, when no
// handler can run yet (the signals are not read). Its `load` or `error` is
// kept and its handler run right after the first fill, the event by then
// past its dispatch (no `currentTarget`). Other events before the first
// fill run nothing, as before: the page is hidden until then. Bounded: a
// page with more such events than this before its first fill loses the rest.
const earlyTypes = new Set(['load', 'error'])
const earlyMax = 256
const early = [] // { holder, self, event }

function listener(event) {
  const element = event.currentTarget
  if (element === document.body && windowEvents.has(event.type)) return
  handlerRun(element, element, event)
}

function windowListener(event) {
  if (document.body !== null) handlerRun(document.body, window, event)
}

// The handler `holder` names for the event, run with `self` as its `this`.
// A handler that awaits is an async function: what it throws arrives as a
// rejected promise, and is reported as a plain handler's throw is.
function handlerRun(holder, self, event) {
  const text = holder.getAttribute(handlerPrefix + event.type)
  // A native form is kept for Enter, autofill and validation; the browser's
  // own submit is not.
  if (event.type === 'submit') event.preventDefault()
  if (text === null) return
  if (!ready) {
    if (earlyTypes.has(event.type) && early.length < earlyMax) early.push({ holder, self, event })
    return
  }
  if (inStep) return
  const id = markerId.exec(text)
  if (id === null || !has(handlers, id[1])) {
    report('a handler the build never marked (nothing runs)', text); return
  }
  const entry = handlers[id[1]]
  if (entry.e !== event.type || entry.t !== placeOf(holder)) {
    report('a handler\'s marker on another element or event than the build wrote it for ' +
      '(nothing runs)', `${handlerPrefix}${event.type}="${id[1]}" on <${placeOf(holder)}>: ` +
      `the handler is on${entry.e} of <${entry.t}>${whereOf(entry)}`)
    return
  }
  let result
  try {
    result = entry.f.call(self, signalsByName, functionsByName, operation, event)
  } catch (error) { failed('a handler threw', error); return }
  if (result === false) event.preventDefault()
  else if (result instanceof Promise) result.catch((error) => failed('a handler threw', error))
}

function earlyRun() {
  for (const { holder, self, event } of early.splice(0)) {
    if (holder.isConnected) handlerRun(holder, self, event)
  }
}

function wire(element) {
  if (!element.hasAttributes()) return
  for (const attribute of element.attributes) {
    if (!attribute.name.startsWith(handlerPrefix)) continue
    const type = attribute.name.slice(handlerPrefix.length)
    // Only for the events the body names: a listener for `unload` or
    // `beforeunload` costs a page its place in the back/forward cache.
    if (element === document.body && windowEvents.has(type)) {
      if (!windowWired.has(type)) { windowWired.add(type); addEventListener(type, windowListener) }
      continue
    }
    let types = wired.get(element)
    if (types === undefined) wired.set(element, (types = new Set()))
    if (types.has(type)) continue
    types.add(type)
    element.addEventListener(type, listener)
  }
}

function wireTree(node) {
  if (node.nodeType !== Node.ELEMENT_NODE) return
  wire(node)
  for (const element of node.querySelectorAll('*')) wire(element)
}

// --- {{ }} -----------------------------------------------------------------

let textBindings = [] // { node, element, part }
let attributeBindings = [] // { element, name, kind, parts }

// `kind`: 't' for a comment marker, 'a' for a part of a bound attribute.
function textPart(id, kind) {
  if (!has(texts, id)) {
    report('a {{ }} the build never marked (left as the server wrote it)', id); return null
  }
  if (texts[id].k !== kind) {
    report('a {{ }}\'s marker where the build did not write it (left as the server wrote it)',
      `${id}${whereOf(texts[id])}`); return null
  }
  return { id, fn: texts[id].f }
}

// `_content` is the build's name for a textarea's text, which is its value,
// and for the text of another element whose text holds no markers (a
// raw-text element such as <title>).
// Whether an attribute is one of HTML's true-or-false ones (present or
// absent) is the build's word, in the table's entry (`b`).
function kindOf(element, name, boolean) {
  if (name === '_content') return element instanceof HTMLTextAreaElement ? 'value' : 'text'
  if (name === 'value' && (element instanceof HTMLInputElement ||
    element instanceof HTMLSelectElement ||
    element instanceof HTMLTextAreaElement)) return 'value'
  if (name === 'checked' && element instanceof HTMLInputElement) return 'checked'
  return boolean ? 'boolean' : 'attribute'
}

function attributeParts(element) {
  let byName = null
  for (const attribute of element.attributes) {
    if (!attribute.name.startsWith(attributePrefix)) continue
    const id = attributeMarker.exec(attribute.name)
    if (id === null || !has(attrs, id[1])) {
      report('a bound attribute the build never marked (nothing bound)',
        attribute.name); continue
    }
    const entry = attrs[id[1]]
    if (entry.t !== placeOf(element)) {
      report('a bound attribute\'s marker on another element than the build wrote it for ' +
        '(nothing bound)', `${attribute.name} on <${placeOf(element)}>: the attribute is ` +
        `${entry.n} of <${entry.t}>${whereOf(entry)}`)
      continue
    }
    const parts = entry.p.map((part) =>
      (typeof part === 'number' ? textPart(String(part), 'a') : part))
    if (parts.includes(null)) continue
    byName ??= new Map()
    // One attribute of an element is bound by one marker: a second is
    // not the build's (it refuses the attribute twice on a tag), and
    // neither binds.
    if (byName.has(entry.n)) {
      report('two markers bind one attribute of an element (neither bound)',
        `${entry.n} of <${placeOf(element)}>${whereOf(entry)}`)
      byName.set(entry.n, null); continue
    }
    byName.set(entry.n, { parts, boolean: entry.b === true })
  }
  if (byName !== null) for (const [name, bound] of byName) if (bound === null) byName.delete(name)
  return byName
}

// Every binding under `top`, found again after each answer.
function scan(top) {
  textBindings = []
  attributeBindings = []
  const walker = document.createTreeWalker(top, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_COMMENT)
  for (let node = walker.currentNode; node !== null; node = walker.nextNode()) {
    if (node.nodeType === Node.COMMENT_NODE) textBindingFind(node)
    else if (node.hasAttributes()) {
      const byName = attributeParts(node)
      if (byName === null) continue
      for (const [name, { parts, boolean }] of byName) {
        attributeBindings.push(
          { element: node, name, kind: kindOf(node, name.toLowerCase(), boolean), parts })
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
  let fill = comment.nextSibling
  if (fill !== null && fill.nodeType === Node.COMMENT_NODE && fill.data === '/k') {
    fill = document.createTextNode('')
    comment.after(fill)
  }
  if (fill === null || fill.nodeType !== Node.TEXT_NODE) return
  const end = fill.nextSibling
  if (end === null || end.nodeType !== Node.COMMENT_NODE || end.data !== '/k') return
  const part = textPart(id[1], 't')
  if (part === null) return
  const parent = comment.parentElement
  if (development && parent !== null && textless.has(parent.localName)) {
    report('a {{ }} where a browser keeps no text (its first value was moved out of ' +
      'the element, or is never shown): write it inside a cell, an option or the body',
    `{{ }} ${part.id} in <${parent.localName}>`)
  }
  textBindings.push({ node: fill, element: parent, part })
}
// The elements whose text HTML's parser moves elsewhere (a table and its
// parts, the head) or a browser never shows (a select). The build refuses
// a `{{ }}` it sees written straight in one; when the element opens in
// another literal only the document knows where the `{{ }}` stands.
const textless = new Set(['table', 'tbody', 'thead', 'tfoot', 'tr', 'colgroup', 'select', 'head'])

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
  if (redrawing) return
  redrawing = true
  try {
    for (const binding of textBindings) {
      const text = shown(evaluate(binding.part, binding.element))
      if (binding.node.nodeValue !== text) binding.node.nodeValue = text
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
        const text = shown(value); if (element.textContent !== text) element.textContent = text
      }
      else if (binding.kind === 'boolean') {
        if (element.hasAttribute(binding.name) !== Boolean(value))
          element.toggleAttribute(binding.name, Boolean(value))
      }
      else {
        const text = shown(value); if (element.getAttribute(binding.name) !== text)
          element.setAttribute(binding.name, text)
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
  if (document.getElementById(failureId) !== null) return
  if (failureBox === null) {
    failureBox = document.createElement('div')
    failureBox.id = failureId
    failureBox.setAttribute('role', 'alert')
  }
  document.body.append(failureBox)
}

function markupParse(text) {
  if (documentStart.test(text)) {
    const parsed = new DOMParser().parseFromString(text, 'text/html')
    return { document: parsed, tops: [parsed.body] }
  }
  const template = document.createElement('template')
  template.innerHTML = text
  return { document: null, fragment: template.content, tops: [...template.content.children] }
}

// The key of the stream that drew `element` or one of its ancestors.
function ownerOf(element) {
  for (let e = element; e !== null && e !== document.documentElement; e = e.parentElement) {
    if (e === document.body) return state.documentOwner
    if (e.id !== '' && has(state.owner, e.id)) return state.owner[e.id]
  }
  return null
}

// The keys of the streams that drew elements inside `element`.
function heldBy(element) {
  const keys = []
  for (const [id, key] of Object.entries(state.owner)) {
    const drawn = document.getElementById(id)
    if (drawn !== null && drawn !== element && element.contains(drawn)) keys.push(key)
  }
  return keys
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
      items.push({ kind: 'html', targets: [{ kind: 'document', holds: heldBy(document.body) }] })
      return
    }
    const targets = markup.tops.map((top) => {
      const id = top.getAttribute('id')
      if (id === null || id === '')
        return { kind: 'element', id: null, onPage: false, owner: null, holds: [] }
      const old = document.getElementById(id)
      if (old === null)
        return { kind: 'element', id, onPage: brought.has(id), owner: null, holds: [] }
      return { kind: 'element', id, onPage: true, owner: ownerOf(old), holds: heldBy(old) }
    })
    items.push({ kind: 'html', targets })
    for (const element of markup.fragment.querySelectorAll('[id]')) brought.add(element.id)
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
  const body = parsed.body
  const failure = document.getElementById(failureId)
  const failureNew = body.querySelector('#' + failureId)
  let detached = null
  if (failure !== null && failureNew !== null) {
    failure.setAttribute(ignoreMorph, ''); failureNew.setAttribute(ignoreMorph, '')
  }
  else if (failure !== null && failure === failureBox) { detached = failure; failure.remove() }
  try { morph(document.body, fragmentOf(body), 'inner') } finally {
    if (failure !== null) failure.removeAttribute(ignoreMorph)
  }
  for (const { name, value } of body.attributes)
    if (document.body.getAttribute(name) !== value) document.body.setAttribute(name, value)
  for (const { name } of [...document.body.attributes])
    if (!body.hasAttribute(name)) document.body.removeAttribute(name)
  if (detached !== null && document.getElementById(failureId) === null)
    document.body.append(detached)
  if (document.title !== parsed.title) document.title = parsed.title
}

function fragmentOf(element) {
  const fragment = document.createDocumentFragment()
  fragment.append(...element.childNodes)
  return fragment
}

function markupApply(parsed, step) {
  const markup = parsed[step.item]
  const top = markup.tops[step.target]
  if (step.action !== 'apply') {
    report(`markup not applied (${step.action})`,
      top.getAttribute('id') ?? top.nodeName.toLowerCase()); return
  }
  if (markup.document !== null) { documentApply(markup.document); return }
  // Still on the page when its turn comes, or an earlier item removed it.
  const old = document.getElementById(top.id)
  if (old === null) {
    report('markup not applied (skip-missing: an earlier item of the answer removed it)',
      top.id); return
  }
  morph(old, top, 'outer')
}

function effectRun(item) {
  let value
  try { value = JSON.parse(item.text) } catch {
    report(`a ${item.kind} item that is not JSON`, item.text.slice(0, 80)); return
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
// record. Returns the decision.
function receive(answer, via, call, stream) {
  const started = performance.now()
  const { parsed, facts } = factsOf(answer, call, stream)
  const result = arrival.arrive(state, facts)
  let decision = result.decision
  // An answer is applied whole or not at all: one whose signals scripts
  // cannot stand with the page's is refused before any of it is in place,
  // and the page and what it knows of its streams stay as they were.
  const refusal = decision.apply ? declarationsRefusal(parsed, decision.steps) : null
  if (refusal === null) state = result.state
  else decision = { ...decision, apply: false, reason: `refused whole: ${refusal}`, steps: [] }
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
  if (development) {
    const applied = new Set(
      decision.steps.filter((step) => step.action === 'apply').map((step) => step.item))
    for (const item of applied) {
      const markup = parsed[item]
      markersMissing(answer.items[item].text,
        markup.document !== null ? [markup.document.documentElement] : markup.tops)
    }
  }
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
  remember(record.applyMs, performance.now() - started)
  if (development) unmarkedBraces(document.body)
  return decision
}

// The page's handlers, signals and bindings, read from what is on it.
function pageRead() {
  failureBoxKeep()
  wireTree(document.body)
  declarationsApply()
  scan(document.documentElement)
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

function requestOf(name, id, data) {
  const route = routes[name]
  let path = route.path
  if (path.includes(':id')) {
    if (id === null || id === undefined)
      throw new TypeError(`operation.${name}: this operation takes an id`)
    path = path.replace(':id', encodeURIComponent(String(id)))
  } else if (id !== null && id !== undefined) {
    throw new TypeError(`operation.${name}: this operation takes no id; call it with null`)
  }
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
    query.set(key, typeof value === 'string' ? value : JSON.stringify(value))
  }
  const search = query.toString()
  return { url: search === '' ? path : path + '?' + search, init }
}

function headersOf(request, callOrder, extra) {
  return { ...request.init.headers, 'Kissly-Request': `${pageId} ${callOrder}`,
    'Kissly-Build': build, ...extra }
}

// A call of an operation that is not live: one event on a response that
// ends. Applied at the event's blank line, not at the response's end.
function callPlain(name, call, request) {
  return new Promise((resolve, reject) => {
    const controller = new AbortController()
    let begun = false
    const timer = setTimeout(() => {
      if (begun) return
      controller.abort()
      reject(new NoReply(`operation.${name}: no response began within ${options.replyBeginMs} ms`,
        'timeout'))
    }, options.replyBeginMs)
    const answered = async () => {
      let response
      try {
        response = await fetch(request.url, { ...request.init,
          headers: headersOf(request, call.order, {}), signal: controller.signal })
      } catch {
        clearTimeout(timer)
        reject(new NoReply(`operation.${name}: the connection failed`, 'connection'))
        return
      }
      begun = true
      clearTimeout(timer)
      const events = new EventReader()
      const reader = response.body.pipeThrough(new TextDecoderStream()).getReader()
      let how = 'ended'
      try {
        for (;;) {
          const { value, done } = await reader.read()
          if (done) break
          for (const event of events.feed(value)) {
            if (event.event !== 'kissly') continue
            receive(answerRead(event.data), 'call', call, null)
            reader.cancel().catch(() => {})
            resolve()
            return
          }
        }
      } catch (error) {
        how = error instanceof WireError ? 'unreadable: ' + error.message : 'cut'
      }
      reject(new NoReply(`operation.${name}: the response ${how === 'ended' ? 'ended' : how === 'cut' ? 'was cut' : 'was ' + how} before its answer was whole`,
        how + (events.partial ? ', with part of an event' : ', with no part of an event')))
    }
    answered()
  })
}

// --- live streams (section 5) ----------------------------------------------

// key -> { instance, request, pending, retryMs, timer, controller, stopped,
//          paused }
const streams = {}
let hidden = false

function streamOpened(key, options) {
  const result = arrival.opened(state, key, options)
  state = result.state
  return result.instance
}

// Opens the stream of `key` with `request`, or replaces it: the server
// takes the same key's request as the end of the old one. A call rides on
// it, and its promise resolves at the stream's first event.
function streamOpen(key, request, { sum = null, ownsDocument = false, pending = null } = {}) {
  const previous = streams[key]
  if (previous !== undefined) {
    clearTimeout(previous.timer)
    previous.stopped = true
    if (previous.controller !== null) previous.controller.abort()
    // A live call replaced before its first event: the engine is done with it.
    if (previous.pending !== null) {
      previous.pending.resolve();
      remember(record.decisions, { via: 'stream', op: previous.pending.call.op,
        order: previous.pending.call.order, key, reason: 'replaced before its answer: resolved' })
    }
  }
  const stream = {
    instance: streamOpened(key, { sum, ownsDocument }), request, retryMs: null,
    timer: null,
    controller: null, stopped: false, paused: false, pending,
  }
  streams[key] = stream
  streamConnect(key, stream)
}

function streamsStop() {
  for (const [key, stream] of Object.entries(streams)) {
    clearTimeout(stream.timer)
    stream.stopped = true
    if (stream.controller !== null) stream.controller.abort()
    if (stream.pending !== null) { stream.pending.resolve(); stream.pending = null }
    if (state.streams[key].open) state = arrival.closed(state, key)
  }
}

async function streamConnect(key, stream) {
  if (state.outOfDate || hidden) return
  const controller = new AbortController()
  stream.controller = controller
  const instance = stream.instance
  const events = new EventReader()
  // A call's order goes on every request of its stream until its first
  // event: a refusal for room ran nothing, so the retry is still the call.
  // The document's own stream, and a reopening after the call is answered,
  // send 0: they are not calls.
  const callOrder = stream.pending === null ? 0 : stream.pending.call.order
  let begun = false
  const timer = stream.pending === null ? null : setTimeout(() => {
    if (begun || stream.pending === null) return
    const pending = stream.pending
    stream.pending = null
    pending.reject(new NoReply(
      `operation.${pending.call.op}: no response began within ${options.replyBeginMs} ms`,
      'timeout'))
    controller.abort()
    streamRetry(key, stream)
  }, options.replyBeginMs)
  try {
    const response = await fetch(stream.request.url, { ...stream.request.init,
      headers: headersOf(stream.request, callOrder, { 'Kissly-Stream': '1' }),
      signal: controller.signal })
    begun = true
    clearTimeout(timer)
    const reader = response.body.pipeThrough(new TextDecoderStream()).getReader()
    for (;;) {
      const { value, done } = await reader.read()
      if (done) break
      for (const event of events.feed(value)) streamEvent(key, stream, instance, event)
      if (events.retry !== null) stream.retryMs = events.retry
    }
  } catch {
    clearTimeout(timer)
    if (controller.signal.aborted) return
  }
  if (events.retry !== null) stream.retryMs = events.retry
  streamRetry(key, stream)
}

function streamEvent(key, stream, instance, event) {
  if (event.event !== 'kissly') return
  let answer
  try { answer = answerRead(event.data) } catch (error) {
    report('an event that does not parse', String(error)); return
  }
  // The call riding on the stream is taken off it while its answer is
  // applied: the answer's own js may replace the stream.
  const pending = streams[key] === stream ? stream.pending : null
  stream.pending = null
  const decision = receive(answer, 'stream', pending === null ? null : pending.call,
    { key, instance })
  if (pending === null) return
  if (decision.resolve) {
    pending.resolve()
    // A live call answered with the failure notice failed as any call
    // does: the server opened no stream and ended its answer. The call is
    // not sent again, and no stream of its key is opened again.
    if (streams[key] === stream && noticeOnly(answer)) streamDrop(key, stream, pending.call)
  } else if (streams[key] === stream && stream.pending === null) stream.pending = pending
}

// The framework's failure notice alone: one html item, its one element.
function noticeOnly(answer) {
  if (answer.items.length !== 1 || answer.items[0].kind !== 'html') return false
  const markup = markupParse(answer.items[0].text)
  return markup.document === null && markup.tops.length === 1 && markup.tops[0].id === failureId
}

function streamDrop(key, stream, call) {
  clearTimeout(stream.timer)
  stream.stopped = true
  if (state.streams[key].open) state = arrival.closed(state, key)
  remember(record.decisions, { via: 'stream', op: call.op, order: call.order, key,
    reason: 'a live call answered with the notice: no stream opened' })
}

// Ended (its lifetime, the server, a cut, a refusal for room): opened again
// with the same request after the server's wait or a second, as a new
// instance. A call riding on it waits through the retries until its time.
function streamRetry(key, stream) {
  if (stream.stopped || streams[key] !== stream || state.outOfDate) return
  if (state.streams[key].open) state = arrival.closed(state, key)
  if (stream.pending !== null && performance.now() > stream.pending.deadline) {
    const pending = stream.pending
    stream.pending = null
    pending.reject(new NoReply(
      `operation.${pending.call.op}: no answer within ${options.replyBeginMs} ms`, 'stream'))
  }
  if (stream.paused) return
  stream.timer = setTimeout(() => {
    if (streams[key] !== stream || stream.stopped || stream.paused || hidden ||
      state.outOfDate) return
    stream.instance = streamOpened(key, {})
    streamConnect(key, stream)
  }, stream.retryMs ?? options.streamRetryMs)
}

function callLive(name, call, request) {
  return new Promise((resolve, reject) => {
    streamOpen(name, request,
      { pending: { call, resolve, reject, deadline: performance.now() + options.replyBeginMs } })
  })
}

export const operation = Object.freeze(Object.fromEntries(
  Object.keys(routes).map((name) => [name, (id, data) => {
  const request = requestOf(name, id, data)
  if (order >= orderMax) throw new RangeError('this page has made its last call')
  order += 1
  const call = { op: name, order, read: routes[name].read }
  return routes[name].live ? callLive(name, call, request) : callPlain(name, call, request)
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
  for (const [key, stream] of Object.entries(streams)) {
    if (stream.stopped) continue
    clearTimeout(stream.timer)
    stream.paused = true
    if (stream.controller !== null) stream.controller.abort()
    if (state.streams[key].open) state = arrival.closed(state, key)
  }
}

function pageShow(event) {
  if (!event.persisted) return
  hidden = false
  for (const [key, stream] of Object.entries(streams)) {
    if (!stream.paused) continue
    stream.paused = false
    stream.instance = streamOpened(key, {})
    streamConnect(key, stream)
  }
}

// --- the first fill --------------------------------------------------------

function fatal(error) {
  failed('this page could not start', error)
  const box = document.createElement('div')
  box.id = 'kissly-error'
  box.setAttribute('role', 'alert')
  box.textContent = `This page could not start: ${error.message ?? error}`
  document.body.prepend(box)
}

// The answer script the server appended: the document's last node, or none
// (a script of that type anywhere else is not the server's).
function answerScriptFind() {
  const all = document.querySelectorAll('script[type="kissly-answer"]')
  const script = all[all.length - 1]
  if (script === undefined || script.namespaceURI !== htmlNamespace) return null
  for (let node = script; node !== document.documentElement; node = node.parentNode)
    if (node.nextSibling !== null) return null
  try { return answerScriptRead(script.textContent) } catch (error) {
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
    earlyRun()
    remember(record.applyMs, performance.now() - started)
    document.documentElement.style.visibility = ''
    if (development) unmarkedBraces(document.body)
    if (answer !== null && answer.live) {
      const key = documentOperation()
      const request = { url: location.pathname + location.search,
        init: { method: 'GET', headers: {}, credentials: 'same-origin', cache: 'no-store' } }
      if (key === null) report('a live document whose address no route takes', location.pathname)
      else streamOpen(key, request, { sum: answer.sum, ownsDocument: true })
    }
  } catch (error) {
    fatal(error)
    document.documentElement.style.visibility = ''
  }
}

// Development: the markers of one html item as the server sent it, against
// the ones in the tree the browser made of it. One that is in the text and
// not in the tree is where a browser keeps no element or reads no markup
// (a tag the parser drops, such as a <caption> outside a table; the content
// of a <template>, which is no part of the page): its piece does nothing,
// and the page says which. Counted in the text by the forms the build
// writes; a visitor's text that spells an attribute's marker
// (`data-k-a-3=1`) is counted too, and reported as missing.
const markersWritten =
  /data-k-h-([a-z]+)="(\d{1,9})"|data-k-a-(\d{1,9})=1(?=[ >])|<!--k:(\d{1,9})-->/g
function markersMissing(text, tops) {
  const counts = new Map() // 'h:<event>:<id>' | 'a:<id>' | 't:<id>' -> how many
  const add = (key, by) => counts.set(key, (counts.get(key) ?? 0) + by)
  for (const match of text.matchAll(markersWritten)) {
    if (match[1] !== undefined) add(`h:${match[1]}:${match[2]}`, 1)
    else if (match[3] !== undefined) add(`a:${match[3]}`, 1)
    else add(`t:${match[4]}`, 1)
  }
  if (counts.size === 0) return
  for (const top of tops) {
    const walker = document.createTreeWalker(top, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_COMMENT)
    for (let node = walker.currentNode; node !== null; node = walker.nextNode()) {
      if (node.nodeType === Node.COMMENT_NODE) {
        const id = node.data.startsWith('k:') ? markerId.exec(node.data.slice(2)) : null
        if (id !== null) add(`t:${id[1]}`, -1)
        continue
      }
      for (const attribute of node.attributes) {
        if (attribute.name.startsWith(handlerPrefix))
          add(`h:${attribute.name.slice(handlerPrefix.length)}:${attribute.value}`, -1)
        else if (attributeMarker.test(attribute.name))
          add(`a:${attributeMarker.exec(attribute.name)[1]}`, -1)
      }
    }
  }
  for (const [key, count] of counts) {
    if (count <= 0) continue
    const [kind, ...rest] = key.split(':')
    const id = rest.at(-1)
    const table = kind === 'h' ? handlers : kind === 'a' ? attrs : texts
    const what = kind === 'h' ? `the handler on${rest[0]}` :
      kind === 'a' ? 'the bound attribute' : 'the {{ }}'
    report('a marker the server sent is not in the page as the browser read it (its tag ' +
      'was dropped, or it is inside a <template>): its piece does nothing',
    `${what} ${id}${has(table, id) ? whereOf(table[id]) : ''}`)
  }
}

// Development: a {{ }} the build never marked stays text, looked for after
// each answer. A handler the build never marked is refused by the policy,
// which the browser reports.
function unmarkedBraces(top) {
  const walker = document.createTreeWalker(top, NodeFilter.SHOW_TEXT)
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
      element: event.target?.nodeName?.toLowerCase() ?? null, sample: event.sample,
      directive: event.effectiveDirective })
  }
}

// Tests shorten the waiting policy, in development only.
const options = { replyBeginMs, streamRetryMs }

if (!second) {
  // Hidden until the first fill (client-light-state.md, "The first load").
  document.documentElement.style.visibility = 'hidden'
  if (development) document.addEventListener('securitypolicyviolation', policyViolation, true)
  // Handlers on markup the developer's own code adds.
  new MutationObserver((mutations) => {
    for (const mutation of mutations) for (const node of mutation.addedNodes) wireTree(node)
  }).observe(document, { childList: true, subtree: true })
  addEventListener('pagehide', pageHide)
  addEventListener('pageshow', pageShow)
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', init)
  else init()
  globalThis.kissly = {
    operation,
    get ready() { return ready },
    debug: !development ? null : {
      record, options, pageId,
      value: (name) => store.get(name)?.value,
      state: () => structuredClone(state),
      build: () => build,
      windowEvents: () => [...windowEvents].sort(),
    },
  }
}
