// The arrival rules (src/arrival.js: initial, opened, closed, arrive,
// targetFacts) searched exhaustively under small bounds, against properties
// stated apart from the function. Where model_test.js draws random long
// runs of one stream, this visits EVERY order of arrival of a small world
// with two streams, one drawing inside the other. It came from the tenth
// review of the engine, whose explorer found what the random runs had not.
//
//   node test/explore_test.js            the bounded runs below (a few seconds)
//   node test/explore_test.js 3 2 1 0 0  one run: calls, commits, kills,
//                                        adversary, live document (the
//                                        review's bounds: 420,000 states, 20 s)
//
// The world: a page  body > shop > inv,  body > note,  body > res,
// body > kissly-failure. Two live keys: K draws `inv`; L draws `shop`, which
// holds `inv`. Calls: R (a read, draws res), W (a write, draws note and
// inv), X (a write, draws shop WITHOUT inv: it removes it), Y (a read, draws
// shop WITH a copy of inv), F (a read answered by the failure notice), and
// the live calls K (filter a or b) and L.
// The server: a version per key; a connection per stream instance with a
// queue of events; a commit queues an event on each connection that is
// alive and whose render changed. Delivery: any waiting call's answer, or
// the head event of ANY connection (a replaced one's too), in any order; a
// kill ends the current connection of a key and the engine opens it again.
// adversary adds what one connection cannot do: the last delivered event
// again, and the loss of a queue's head event. With a live document, key D
// owns the document from the load.
//
// The facts of each answer are read with arrival.targetFacts, the function
// the engine reads them with, through a page of ids.
//
// The properties:
//   P0  arrival.js never throws
//   P1  rule 1: an event of a replaced or closed instance is not applied and
//       resolves nothing; a stream's applied events only go forward
//   P2  rule 2: what a stream drew, only that stream changes
//   P3  rule 3: an older read is not applied after a newer one
//   P4  every call is resolved by its answer; none is left when everything
//       has been delivered
//   P5  rule 4: any other answer is applied whole, every effect run
//   P6  when everything has been delivered, an open stream whose element is
//       on the page either shows its newest render there, or has NOT
//       remembered that render's sum: so the render is never taken for
//       shown when it is not, and the stream's next event or next opening
//       is applied. An element the stream itself drew always shows the
//       newest.
//   P7  nesting (client-travel.md, "Chosen here"): of two streams, one
//       drawing inside the other's element, the first to draw keeps it; the
//       other's markup is refused as 'skip-nested' every time
import * as arrival from '../src/arrival.js'

const BUILD = 'b'.repeat(32)
const parentOf = { shop: 'body', inv: 'shop', note: 'body', res: 'body', [arrival.failureId]: 'body' }
const ids = Object.keys(parentOf)
const inside = (id) => ids.filter((d) => { for (let p = parentOf[d]; p; p = parentOf[p]) if (p === id) return true; return false })
const drawsOf = { K: 'inv', L: 'shop', D: null }
const el = (id, keeps = []) => ({ kind: 'html', targets: [{ kind: 'element', id, keeps }] })
const itemsOfCall = { R: [el('res'), { kind: 'signals' }], W: [el('note'), el('inv'), { kind: 'signals' }], X: [el('shop', []), { kind: 'js' }], Y: [el('shop', ['inv']), { kind: 'js' }], F: [el(arrival.failureId)] }
const itemsOfStream = { K: [el('inv'), { kind: 'js' }], L: [el('shop', ['inv']), { kind: 'js' }], D: [{ kind: 'html', targets: [{ kind: 'document' }] }, { kind: 'js' }] }

// One world's search or replay. `bounds`: { calls, commits, kills,
// adversary, document }.
function explorer(bounds) {
  const found = new Map() // property -> { detail, trace } of its first violation
  const counts = { states: 0, quiescent: 0, nested: 0, unremembered: 0 }
  const path = []
  const violate = (name, detail) => { if (!found.has(name)) found.set(name, { detail, trace: path.join(' | ') }) }
  const renderOf = (w, key, filter) => `${key}/${filter}/v${w.version[key]}`

  function initialWorld() {
    const w = {
      state: arrival.initial(BUILD),
      present: Object.fromEntries(ids.map((id) => [id, true])),
      shown: Object.fromEntries(ids.map((id) => [id, 'doc'])), // what each element shows: a label
      by: Object.fromEntries(ids.map((id) => [id, null])), // the key whose stream last drew it (the model's account)
      version: { K: 1, L: 1, D: 1 },
      conns: [], // { key, instance, filter, queue: [{ seq, sum, call }], alive, last, sent, seq }
      current: { K: null, L: null, D: null }, // index into conns
      applied: {}, // key -> { instance, seq } of its last applied event
      answers: [], // calls' answers waiting
      calls: [], // { order, op, live, key, resolved }
      order: 0, commits: 0, kills: 0, dups: 0, drops: 0,
      newestRead: {},
    }
    if (bounds.document) connOpen(w, 'D', '', null, true)
    return w
  }

  function connOpen(w, key, filter, call, first = false) {
    const options = first ? { sum: renderOf(w, key, filter), ownsDocument: true } : {}
    const r = arrival.opened(w.state, key, options)
    w.state = r.state
    const conn = { key, instance: r.instance, filter, queue: [{ seq: 1, sum: renderOf(w, key, filter), call }], alive: true, last: null, sent: renderOf(w, key, filter), seq: 1 }
    w.conns.push(conn)
    w.current[key] = w.conns.length - 1
    if (first) for (const id of ids) if (id !== arrival.failureId) { w.shown[id] = conn.queue[0].sum; w.by[id] = key }
    return conn
  }

  // The page the facts are read off: elements are their ids.
  const pageOf = (w) => ({
    byId: (id) => (w.present[id] ? id : null),
    id: (element) => (element === 'body' ? '' : element),
    parent: (element) => (element === 'body' ? null : parentOf[element]),
    contains: (outer, inner) => outer === inner || inside(outer).includes(inner),
    isBody: (element) => element === 'body',
  })
  function factsOf(w, sum, call, stream, items) {
    const page = pageOf(w)
    return {
      build: BUILD, sum, call, stream,
      items: items.map((item) => item.kind !== 'html' ? { kind: item.kind } : {
        kind: 'html',
        targets: item.targets.map((tg) => arrival.targetFacts(w.state, page, tg.kind === 'document' ? null : tg.id, new Set())),
      }),
    }
  }

  function pageApply(w, items, decision, label, streamKey) {
    for (const s of decision.steps) {
      if (s.action !== 'apply') continue
      const tg = items[s.item].targets[s.target]
      const changed = tg.kind === 'document' ? ids.filter((id) => id !== arrival.failureId) : [tg.id, ...inside(tg.id)]
      for (const id of changed) {
        if (w.present[id] && w.by[id] !== null && w.by[id] !== streamKey) violate('P2 rule 2: an element a stream drew was changed by another source', `${id} (drawn by ${w.by[id]}) changed by ${label}`)
        if (tg.kind === 'element' && id !== tg.id && !tg.keeps.includes(id)) { w.present[id] = false; w.by[id] = null; continue }
        w.present[id] = true
        w.shown[id] = label
        w.by[id] = streamKey
      }
    }
  }

  function actions(w) {
    const out = []
    if (w.calls.length < bounds.calls) {
      for (const op of ['R', 'W', 'X', 'Y', 'F']) out.push(['call', op])
      if (!bounds.document) out.push(['live', 'K', 'a'], ['live', 'K', 'b'], ['live', 'L', ''])
      else out.push(['live', 'D', 'a'], ['live', 'K', 'a'])
    }
    w.answers.forEach((_, i) => out.push(['answer', i]))
    w.conns.forEach((c, i) => { if (c.queue.length > 0) out.push(['event', i]) })
    if (w.commits < bounds.commits) for (const key of Object.keys(w.version)) if (w.current[key] !== null) out.push(['commit', key])
    if (w.kills < bounds.kills) for (const key of Object.keys(w.current)) if (w.current[key] !== null && w.conns[w.current[key]].alive) out.push(['kill', key])
    if (bounds.adversary) {
      if (w.dups < 1) w.conns.forEach((c, i) => { if (c.last !== null) out.push(['dup', i]) })
      if (w.drops < 1) w.conns.forEach((c, i) => { if (c.queue.length > 1) out.push(['lose', i]) })
    }
    return out
  }

  function step(w, a) {
    const kind = a[0]
    if (kind === 'call') {
      const op = a[1]; const order = ++w.order
      const read = op === 'R' || op === 'Y' || op === 'F'
      w.calls.push({ order, op, live: false, key: null, resolved: false })
      w.answers.push({ call: { op: op === 'F' ? 'R' : op, order, read }, items: op, sum: `${op}#${order}`, order })
    } else if (kind === 'live') {
      const key = a[1]; const order = ++w.order
      w.calls.push({ order, op: key, live: true, key, resolved: false })
      const prev = w.current[key]
      if (prev !== null) {
        // The engine's streamOpen: the instance before is stopped and the call riding it resolved.
        for (const c of w.calls) if (c.live && !c.resolved && c.key === key && c.order !== order) c.resolved = true
        w.conns[prev].alive = false
        w.conns[prev].queue.forEach((e) => { e.call = null })
      }
      connOpen(w, key, a[2] ?? '', { op: key, order, read: true })
    } else if (kind === 'commit') {
      const key = a[1]; w.commits++; w.version[key]++
      const c = w.conns[w.current[key]]
      if (c.alive) { const sum = renderOf(w, key, c.filter); if (sum !== c.sent) { c.queue.push({ seq: ++c.seq, sum, call: null }); c.sent = sum } }
    } else if (kind === 'kill') {
      const key = a[1]; w.kills++
      const old = w.conns[w.current[key]]
      old.alive = false; old.queue.length = 0
      w.state = arrival.closed(w.state, key)
      const pending = w.calls.find((c) => c.live && !c.resolved && c.key === key) ?? null
      connOpen(w, key, old.filter, pending === null ? null : { op: key, order: pending.order, read: true })
    } else if (kind === 'answer') {
      deliverAnswer(w, w.answers.splice(Number(a[1]), 1)[0])
    } else if (kind === 'lose') {
      // The call a lost event carried is answered by the stream's next.
      const queue = w.conns[Number(a[1])].queue
      w.drops++; const lost = queue.shift(); if (lost.call !== null) queue[0].call = lost.call
    } else {
      const c = w.conns[Number(a[1])]
      let ev
      if (kind === 'dup') { w.dups++; ev = { ...c.last } } else { ev = c.queue.shift(); c.last = ev }
      deliverEvent(w, c, ev)
    }
  }

  function deliverAnswer(w, ans) {
    const items = itemsOfCall[ans.items]
    const r = arrival.arrive(w.state, factsOf(w, ans.sum, ans.call, null, items))
    w.state = r.state
    const d = r.decision
    if (!d.resolve) violate('P4 an answered call is not resolved', `${ans.call.op}#${ans.order}`)
    w.calls.find((c) => c.order === ans.order).resolved = true
    const older = ans.call.read && w.newestRead[ans.call.op] !== undefined && w.newestRead[ans.call.op] > ans.order
    if (older) { if (d.apply) violate('P3 rule 3: an older read applied after a newer', ans.sum); return }
    if (!d.apply) { violate('P5 rule 4: an answer that is not an older read was dropped', `${ans.sum}: ${d.reason}`); return }
    if (ans.call.read) w.newestRead[ans.call.op] = ans.order
    const runs = d.steps.filter((s) => s.action === 'run').length
    if (runs !== items.filter((i) => i.kind !== 'html').length) violate('P5 an applied answer did not run every effect', ans.sum)
    if (d.steps.some((s) => s.action === 'skip-nested')) violate('P7 a call\'s markup refused as nested: that is a stream\'s refusal', ans.sum)
    pageApply(w, items, d, ans.sum, null)
  }

  function deliverEvent(w, c, ev) {
    const items = itemsOfStream[c.key]
    const facts = factsOf(w, ev.sum, ev.call, { key: c.key, instance: c.instance }, items)
    const r = arrival.arrive(w.state, facts)
    w.state = r.state
    const d = r.decision
    const isCurrent = w.conns[w.current[c.key]] === c && c.alive
    if (!isCurrent) {
      if (d.apply) violate('P1 rule 1: an event of a replaced or closed instance applied', `${c.key} instance ${c.instance}`)
      if (d.resolve) violate('P1 rule 1: an event of a replaced instance resolved a call', `${c.key} instance ${c.instance}`)
      return
    }
    if (ev.call !== null) {
      if (!d.resolve) violate('P4 a live call answered by its stream is not resolved', `#${ev.call.order}`)
      w.calls.find((x) => x.order === ev.call.order).resolved = true
    }
    if (!d.apply) return // skipped by its sum, or rule 3: P6 checks what that left
    const last = w.applied[c.key]
    // The same event again is applied again only if its markup was not all applied the first time (P6).
    if (last !== undefined && (c.instance < last.instance || (c.instance === last.instance && (ev.seq < last.seq || (ev.seq === last.seq && last.whole)))))
      violate('P1 a stream event applied again or after a later one of its connection', `${c.key} ${c.instance}#${ev.seq} after ${last.instance}#${last.seq}`)
    w.applied[c.key] = { instance: c.instance, seq: ev.seq, whole: d.steps.every((s) => s.action === 'apply' || s.action === 'run') }
    // P7: the element is another stream's, or holds another stream's, exactly when the markup is refused as nested.
    const target = facts.items[0].targets[0]
    const others = [target.kind === 'document' ? w.state.documentOwner : target.owner, ...target.holds].filter((k) => k !== null && k !== c.key)
    const nested = d.steps[0].action === 'skip-nested'
    if (nested) counts.nested++
    if (nested !== (target.kind === 'document' || target.onPage ? others.length > 0 : false))
      violate('P7 nesting: the first stream to draw keeps its element', `${c.key}: ${d.steps[0].action}, other streams there: ${others.join(',') || 'none'}`)
    pageApply(w, items, d, ev.sum, c.key)
  }

  // Everything delivered.
  function quiescent(w) {
    counts.quiescent++
    for (const c of w.calls) if (!c.resolved) violate('P4 a call never resolved though every answer was delivered', `${c.op}#${c.order}`)
    for (const key of Object.keys(w.current)) {
      if (w.current[key] === null) continue
      const c = w.conns[w.current[key]]
      if (!c.alive) continue
      const newest = renderOf(w, key, c.filter)
      const id = drawsOf[key]
      if (id === null) { if (w.shown.note !== newest) violate('P6 the live document does not show its stream\'s newest render', `${w.shown.note} vs ${newest}`); continue }
      if (!w.present[id] || w.shown[id] === newest) continue
      if (w.by[id] === key) violate('P6 the stream drew its element and it is not its newest render', `${id} shows ${w.shown[id]}, the newest is ${newest}`)
      else if (w.state.streams[key].lastSum === newest) violate('P6 a render that is not shown is remembered as shown: the stream\'s next opening would skip it', `${id} shows ${w.shown[id]} (by ${w.by[id]}), the stream of ${key} remembers ${newest}`)
      else counts.unremembered++
    }
  }

  const seen = new Set()
  function search(text) {
    if (seen.has(text)) return
    seen.add(text)
    counts.states++
    const w = JSON.parse(text)
    const acts = actions(w)
    if (!acts.some((a) => a[0] === 'answer' || a[0] === 'event')) quiescent(w)
    for (const a of acts) {
      const next = JSON.parse(text)
      path.push(a.join(' '))
      let threw = null
      try { step(next, a) } catch (error) { threw = error }
      if (threw !== null) violate('P0 arrival.js threw', String(threw.message))
      else search(JSON.stringify(next))
      path.pop()
    }
  }

  // One order of arrival, each step `kind arguments` as a trace prints it;
  // then everything still waiting is delivered, oldest first.
  function replay(trace) {
    const w = initialWorld()
    for (const text of trace.split(' | ')) { path.push(text); step(w, text.split(" ")) }
    for (;;) {
      const a = actions(w).find((x) => x[0] === 'answer' || x[0] === 'event')
      if (a === undefined) break
      path.push(a.join(' ')); step(w, a.map(String))
    }
    quiescent(w)
    return w
  }

  return { found, counts, replay, run: () => search(JSON.stringify(initialWorld())) }
}

let failed = 0
function check(name, actual, expected) {
  const same = JSON.stringify(actual) === JSON.stringify(expected)
  if (!same) failed++
  console.log(`${same ? 'pass' : 'FAIL'}  ${name}${same ? '' : `\n      expected ${JSON.stringify(expected)}\n      actual   ${JSON.stringify(actual)}`}`)
}
const violations = (e) => [...e.found].map(([name, { detail, trace }]) => `${name}: ${detail} [${trace}]`)

if (process.argv.length > 2) {
  const [calls, commits, kills, adversary, document] = [3, 2, 1, 0, 0].map((d, i) => process.argv[2 + i] === undefined ? d : Number(process.argv[2 + i]))
  const e = explorer({ calls, commits, kills, adversary, document })
  const began = Date.now()
  e.run()
  console.log(`calls ${calls}, commits ${commits}, kills ${kills}, adversary ${adversary}, live document ${document}: ${JSON.stringify(e.counts)}, ${Date.now() - began} ms`)
  check('no property violated', violations(e), [])
  process.exit(failed === 0 ? 0 : 1)
}

// The orders of arrival the tenth review found, each kept as a trace.
const none = { calls: 9, commits: 9, kills: 9, adversary: 0, document: 0 }
{
  // A stream's event whose element a write had removed was remembered as
  // shown; a read then brought an old copy of the element, and the page
  // kept it.
  const e = explorer(none)
  const w = e.replay('call X | call Y | live K a | answer X | event 0 | answer Y')
  check('a stream\'s event whose markup was not all applied is not remembered as shown', [violations(e), w.state.streams.K.lastSum, w.present.inv, w.shown.inv], [[], null, true, 'Y#2'])
}
{
  const e = explorer(none)
  const w = e.replay('live K a | live L | event 0 | event 1')
  check('nesting: the inner stream drew first and keeps its element; the outer\'s markup is refused, its sum not remembered',
    [violations(e), w.state.owner, w.state.streams.L.lastSum, w.shown.inv, w.shown.shop, e.counts.nested], [[], { inv: 'K' }, null, 'K/a/v1', 'doc', 1])
}
{
  const e = explorer(none)
  const w = e.replay('live K a | live L | event 1 | event 0')
  check('nesting: the outer stream drew first and keeps its element, the inner one inside it; the inner\'s markup is refused, its sum not remembered',
    [violations(e), w.state.owner, w.state.streams.K.lastSum, w.shown.inv, w.shown.shop, e.counts.nested], [[], { shop: 'L' }, null, 'L//v1', 'L//v1', 1])
}
{
  const e = explorer(none)
  const w = e.replay('live K a | live L | event 0 | commit L | event 1 | event 1 | kill L | event 2')
  check('nesting: the refusal holds over the loser\'s later events and its next opening', [violations(e), w.state.owner, w.shown.shop, e.counts.nested], [[], { inv: 'K' }, 'doc', 3])
}

// The bounded searches: about 200,000 states and five seconds together.
// Each trace above lies within the first (3 calls, a commit, a kill); the
// second adds a second commit and the adversary to 2 calls; the last two
// are the live document's. The review's own bounds (3 calls, 2 commits, a
// kill: 420,000 states, 20 s) are a run by hand, above.
const began = Date.now()
for (const bounds of [
  { calls: 3, commits: 1, kills: 1, adversary: 0, document: 0 },
  { calls: 2, commits: 2, kills: 1, adversary: 1, document: 0 },
  { calls: 2, commits: 2, kills: 1, adversary: 0, document: 1 },
  { calls: 3, commits: 0, kills: 0, adversary: 0, document: 1 },
]) {
  const e = explorer(bounds)
  const t = Date.now()
  e.run()
  check(`every order of arrival within ${JSON.stringify(bounds)}: no property violated (${JSON.stringify(e.counts)}, ${Date.now() - t} ms)`, violations(e), [])
}
console.log(`explore test: ${Date.now() - began} ms for the searches`)
process.exit(failed === 0 ? 0 : 1)
