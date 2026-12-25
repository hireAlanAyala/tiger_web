// The engine's arrival rules (docs/plans/client-travel.md, section 7) as
// one pure function: `arrive(state, facts)` takes the engine's bookkeeping
// and the facts of one answer and returns what to do with the answer and
// the bookkeeping after it. No DOM, no clock, no randomness: the engine
// (engine.js) reads the facts off the page, calls it, and does what the
// decision says; the model test (test/model_test.js) drives it with
// random orders of arrival and checks the rules as properties.
//
// The rules:
//   1. A stream's events are applied in the order they arrive: an event of
//      a stream instance that was replaced or closed is ignored.
//   2. What a stream draws, nothing else touches: markup for an element a
//      stream drew, for one inside it, or for one that holds it, is not
//      applied unless it comes from that stream. Another stream's markup
//      too: of two live actions, one drawing inside the other's
//      element, the first to draw keeps it and the other draws nothing.
//   3. Of two calls of one read action, an answer to the earlier is
//      ignored whole once a later one's has been applied.
//   4. Every other answer is applied whole, when it arrives.
// A placement or a removal (`page.html(markup, { append: selector })` and
// its kin, `page.remove(selector)`) names its element by a selector, which
// the engine reads at its turn; rule 2 holds for it then
// (`placementAction`).
// Within an answer: its pieces in the list's order, the order the render
// wrote them in, each top-level element of a markup piece by its own check
// and each signals and js piece in its turn. Before
// all of it, an answer of another build applies its notice alone, and a
// stream's event whose sum is the last that stream's key applied repeats
// nothing (section 5). A sum is remembered only for what the page shows:
// an event any of whose markup was not applied leaves no sum, so the same
// render sent again (the stream's next opening) is applied again, not
// taken for shown. That skip is the design's for an instance's first event
// (the document's own sum after a navigation, the last shown after a
// reopening or a live call); a later event of one instance repeating the
// last is one a server does not send (it sends no unchanged re-render), so
// it is the one skip development reports.
//
// The state:
//   build         the build of the document the engine loaded with
//   outOfDate     an answer of another build arrived: no stream opens again
//   streams       key -> { instance, lastSum, open, heard }. lastSum: the
//                 sum of the key's last event if all its markup was applied,
//                 else null. heard: an event of this instance has arrived
//                 while it was current. A key is a live
//                 action's name: the server keys a stream by (visitor,
//                 page, action), and a document has one visitor and page.
//   owner         element id -> the key of the stream that drew it. Ids, not
//                 nodes: an id survives the swap, which may replace a node.
//   documentOwner the key of the stream whose events are whole documents,
//                 or null
//   readApplied   read action -> the highest order of its calls whose
//                 answer was applied (rule 3)
//
// The facts of one answer:
//   build, sum    its stamp
//   call          { op, order, read } when it answers a call (a call of a
//                 live action is answered by its stream's first event),
//                 else null
//   stream        { key, instance } for a stream's event, else null
//   items         the answer's list, in order: { kind } for a js, signals,
//                 placement or removal item, or { kind: 'html', targets } with one target
//                 per top-level element of its markup:
//                   { kind: 'document', holds }
//                   { kind: 'element', id, onPage, owner, holds }
//                 id: null for an element with no id. onPage: an element of
//                 that id is on the page, or an earlier item of this answer
//                 brings one. owner: the key that drew the element or one of
//                 its ancestors, else null. holds: the keys that drew
//                 elements inside the element on the page (for a document,
//                 inside <body>).
//
// The decision:
//   apply        false: the answer is ignored whole, nothing of it applied
//   reason       why, in words (development reports it; tests read it)
//   steps        what to do, in the list's order: { item, target, action }
//                for each target of an html item ('apply', 'skip-no-id',
//                'skip-missing', 'skip-drawn', 'skip-nested' (a stream's
//                markup where another stream drew), 'skip-out-of-date'), and
//                { item, action: 'run' } for every other item, in its place
//                among them
//   resolve      the call's promise resolves: every answer the engine
//                finished with, an ignored one too, but an event of a
//                replaced stream (its call was resolved when it was replaced)
//   stopStreams  close every stream and open none again
//   report       an ignored answer development says: one the rules do not
//                expect. Rules 1 and 3 and an instance's first event that
//                repeats the last are the design's ordinary course (races
//                of arrival, a navigation, a reopening) and are not said;
//                the record keeps every decision with its reason.

export const failureId = 'kissly-failure'

export function initial(build) {
  assert(typeof build === 'string')
  return { build, outOfDate: false, streams: {}, owner: {}, documentOwner: null, readApplied: {} }
}

// A stream is opened (a document stamped live, a call of a live action,
// a reopening): a new instance, whose start makes every older one's events
// ignored. A live document's stream starts with the document's sum, so its
// first event repeats nothing, and draws the body from the load.
export function opened(state, key, { sum = null, ownsDocument = false } = {}) {
  assert(typeof key === 'string' && key !== '')
  if (ownsDocument) assert(sum !== null)
  const next = copy(state)
  const previous = next.streams[key]
  const instance = previous ? previous.instance + 1 : 1
  const lastSum = sum !== null ? sum : previous ? previous.lastSum : null
  next.streams[key] = { instance, lastSum, open: true, heard: false }
  if (ownsDocument) next.documentOwner = key
  return { state: next, instance }
}

// A stream ended (the server ended it, it was cut, the page went into the
// back/forward cache): its instance's events no longer count. What it drew
// stays its own: the next instance of its key draws it again.
export function closed(state, key) {
  assert(Object.hasOwn(state.streams, key))
  const next = copy(state)
  next.streams[key].open = false
  return next
}

// The facts of one top-level element of an answer's markup, read off the
// page: of the element with the id `id` (null or '': it has none), or of a
// whole document (`id` null and `whole`). The engine and the model test
// read them with this one function, each through its own `page`:
//   byId(id)          the element of that id on the page, or null
//   id(element)       its id, '' for none
//   parent(element)   its parent element, null above the root
//   contains(a, b)    whether b is a or inside it
//   isBody(element)   whether it is the page's <body>
// `brought`: the ids an earlier item of the same answer brings.
export function targetFacts(state, page, id, brought) {
  if (id === null) return { kind: 'document', holds: heldBy(state, page, null) }
  if (id === '') return { kind: 'element', id: null, onPage: false, owner: null, holds: [] }
  const element = page.byId(id)
  if (element === null)
    return { kind: 'element', id, onPage: brought.has(id), owner: null, holds: [] }
  return { kind: 'element', id, onPage: true, owner: ownerOf(state, page, element),
    holds: heldBy(state, page, element) }
}

// The key of the stream that drew `element` or one of its ancestors.
function ownerOf(state, page, element) {
  for (let e = element; e !== null; e = page.parent(e)) {
    if (page.isBody(e)) return state.documentOwner
    const id = page.id(e)
    if (id !== '' && Object.hasOwn(state.owner, id)) return state.owner[id]
  }
  return null
}

// The keys of the streams that drew elements inside `element` (null: on the
// page at all).
function heldBy(state, page, element) {
  const keys = []
  for (const [id, key] of Object.entries(state.owner)) {
    const drawn = page.byId(id)
    if (drawn === null || drawn === element) continue
    if (element === null || page.contains(element, drawn)) keys.push(key)
  }
  return keys
}

// Whether the stream of `key` is open: its current instance's events count.
export function isOpen(state, key) {
  return state.streams[key].open
}

export function arrive(state, facts) {
  assert(facts.call === null || (facts.call.order > 0 && typeof facts.call.read === 'boolean'))
  assert(facts.stream === null || facts.stream.instance > 0)
  const next = copy(state)

  if (facts.build !== next.build) {
    next.outOfDate = true
    for (const key of Object.keys(next.streams)) next.streams[key].open = false
    const steps = markupSteps(facts, (target) =>
      target.kind === 'element' && target.id === failureId && target.onPage ? 'apply' :
        'skip-out-of-date')
    return decided(next, true, 'an answer of another build: its notice alone', steps, true, true)
  }

  const key = facts.stream === null ? null : facts.stream.key
  if (key !== null) {
    const stream = next.streams[key]
    const current = !next.outOfDate && stream !== undefined && stream.open &&
      stream.instance === facts.stream.instance
    if (!current) return decided(next, false, 'rule 1: an event of a replaced or closed stream',
      [], false, false)
  }
  // Whether this event is its instance's first: what it repeats is then
  // the page as it was loaded, reopened or called for (section 5).
  const first = key !== null && !next.streams[key].heard
  if (key !== null) next.streams[key].heard = true

  if (facts.call !== null && facts.call.read) {
    const applied = next.readApplied[facts.call.op]
    if (applied !== undefined && applied > facts.call.order) {
      return decided(next, false, 'rule 3: a later call of this read action was applied', [],
        true, false)
    }
  }

  const steps = markupSteps(facts, (target) => targetAction(next, target, key))
  if (key !== null) claim(next, facts, steps, key)
  if (facts.call !== null && facts.call.read) next.readApplied[facts.call.op] = facts.call.order

  if (key !== null && next.streams[key].lastSum === facts.sum) {
    if (first) return decided(next, false, sameSumFirst, [], true, false)
    return decided(next, false, sameSumLater, [], true, false, true)
  }
  if (key !== null)
    next.streams[key].lastSum = steps.every((step) => step.action === 'apply') ? facts.sum : null
  return decided(next, true, 'applied', inOrder(facts, steps), true, false)
}

// The markup steps with a run step for each other item, in the
// list's order: the order the render wrote them in is the order they are
// applied in (docs/internal/decision-render-writes-to-page.md).
function inOrder(facts, markup) {
  const steps = []
  let next = 0
  facts.items.forEach((item, index) => {
    if (item.kind !== 'html') { steps.push({ item: index, action: 'run' }); return }
    for (; next < markup.length && markup[next].item === index; next++) steps.push(markup[next])
  })
  assert(next === markup.length)
  return steps
}

// An answer whose application stopped at a piece that failed (engine.js,
// `received`): the pieces after it were not applied, so the page does not
// show its stream's render, and the same render sent again is applied
// again, not taken for shown (as for markup not applied, above).
export function unshown(state, key) {
  assert(Object.hasOwn(state.streams, key))
  const next = copy(state)
  next.streams[key].lastSum = null
  return next
}

// The check of one top-level element (section 7, step 2, and rule 2).
function targetAction(state, target, key) {
  const drawnByOther = (owner) => owner !== null && owner !== key
  if (target.kind === 'element' && target.id === null) return 'skip-no-id'
  if (target.kind === 'element' && !target.onPage) return 'skip-missing'
  // The failure notice's element is the engine's, kept outside every
  // stream's drawing (section 3).
  if (target.kind === 'element' && target.id === failureId) return 'apply'
  const owner = target.kind === 'document' ? state.documentOwner : target.owner
  if (drawnByOther(owner) || target.holds.some(drawnByOther))
    return key === null ? 'skip-drawn' : 'skip-nested'
  return 'apply'
}

// The check of a placement or a removal at its turn (rule 2), on the one
// element its selector named then: what it changes is inside `element`
// (append, prepend, remove) or beside it, in its parent (before, after).
// What a stream drew, or holds inside what is removed, is changed only by
// that stream. 'apply', 'skip-drawn' (a call's), or 'skip-nested' (another
// stream's). What a stream places is not claimed for it: its next event
// draws its part again whole.
export function placementAction(state, page, element, kind, key) {
  assert(['append', 'prepend', 'before', 'after', 'remove'].includes(kind))
  const drawnByOther = (owner) => owner !== null && owner !== key
  const changed = kind === 'before' || kind === 'after' ? page.parent(element) : element
  const owner = changed === null ? null : ownerOf(state, page, changed)
  const held = kind === 'remove' ? heldBy(state, page, element) : []
  if (drawnByOther(owner) || held.some(drawnByOther)) return key === null ? 'skip-drawn' : 'skip-nested'
  return 'apply'
}

function markupSteps(facts, actionOf) {
  const steps = []
  facts.items.forEach((item, index) => {
    if (item.kind !== 'html') return
    item.targets.forEach((target, t) =>
      steps.push({ item: index, target: t, action: actionOf(target) }))
  })
  return steps
}

// What a stream's event puts in place becomes the stream's own, from an
// event that repeats the last too: it is what the page shows.
function claim(state, facts, steps, key) {
  for (const step of steps) {
    if (step.action !== 'apply') continue
    const target = facts.items[step.item].targets[step.target]
    if (target.kind === 'document') state.documentOwner = key
    else if (target.id !== failureId) state.owner[target.id] = key
  }
}

// The two skips by sum, by whether the event is its instance's first.
export const sameSumFirst = 'the same sum as the last event of this stream'
export const sameSumLater =
  'the same sum as the previous event of this stream instance (a server sends no unchanged ' +
  're-render)'

function decided(state, apply, reason, steps, resolve, stopStreams, report = false) {
  if (!apply) assert(steps.length === 0)
  if (apply) assert(!report)
  return { state, decision: { apply, reason, steps, resolve, stopStreams, report } }
}

function copy(state) {
  const streams = {}
  for (const [key, stream] of Object.entries(state.streams)) streams[key] = { ...stream }
  return {
    build: state.build,
    outOfDate: state.outOfDate,
    streams,
    owner: { ...state.owner },
    documentOwner: state.documentOwner,
    readApplied: { ...state.readApplied },
  }
}

function assert(ok) {
  if (!ok) throw new Error('kissly: arrival: an assertion failed')
}
