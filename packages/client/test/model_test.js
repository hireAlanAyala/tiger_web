// The arrival rules (src/arrival.js) against a model, with random orders of
// arrival. No browser: the page is an abstract tree of ids, the server a
// model of streams (connections and their queues of events) and calls
// (answers waiting, delivered in any order).
//
//   node packages/client/test/model_test.js [seed] [runs]
//
// The seed is printed; the same seed runs the same runs. Each run is a
// random sequence of calls (reads, writes, a live action's filter, a
// failure), deliveries of any waiting answer or of the next event of any
// connection (a replaced one's too, as if the engine had not aborted it),
// kills of a stream and its reopening, commits from elsewhere, and now and
// then an answer of another build. At the end everything is delivered.
// The model decides, apart from the function, what each answer must do,
// and every decision is checked against it:
//   rule 1  an event of a replaced or closed instance is ignored and
//           resolves nothing; the current one's are applied in order
//   rule 2  markup for an element a stream drew, inside one or holding one
//           is not applied but by that stream; no element a stream drew
//           changes but by its stream's events
//   rule 3  of one read action, an answer to a call older than one
//           applied is ignored whole and resolves its promise
//   rule 4  every other answer is applied whole: each target that has an
//           id, is on the page and is not rule 2's is applied, and every
//           js and signals item runs; a write's answer is never dropped
//   order   within an answer, the markup in the list's order, then the js
//           and signals items in the list's order
//   sum     a current stream's event repeating the last it applied runs
//           nothing
//   end     every call's promise resolved; the live element shows the
//           stream's newest render, unless a call removed it before the
//           stream first drew it and put a copy back after (counted:
//           the stream draws it again at its next change)
import * as arrival from '../src/arrival.js'

const seed = process.argv[2] === undefined ? Math.floor(Math.random() * 2 ** 31) : Number(process.argv[2])
const runs = process.argv[3] === undefined ? 3000 : Number(process.argv[3])
if (!Number.isSafeInteger(seed) || !Number.isSafeInteger(runs) || runs < 1) {
  console.error('usage: node packages/client/test/model_test.js [seed] [runs]')
  process.exit(2)
}
console.log(`model test: seed ${seed}, ${runs} runs`)

// Mulberry32: small, and the same numbers from the same seed everywhere.
function prng(start) {
  let a = start >>> 0
  const next = () => {
    a = (a + 0x6d2b79f5) | 0
    let t = Math.imul(a ^ (a >>> 15), 1 | a)
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296
  }
  return { next, int: (n) => Math.floor(next() * n), pick: (list) => list[Math.floor(next() * list.length)], chance: (p) => next() < p }
}

// The page: id -> its parent.
const parentOf = {
  shop: 'body', h: 'shop', inv: 'shop', i1: 'inv', q1: 'i1', i2: 'inv', q2: 'i2', msg: 'shop',
  note: 'body', results: 'body', detail: 'body', [arrival.failureId]: 'body',
}
const ids = Object.keys(parentOf)
const descendantsOf = (id) => ids.filter((d) => { for (let p = parentOf[d]; p !== undefined; p = parentOf[p]) if (p === id) return true; return false })
const ancestry = (id) => { const chain = []; for (let e = id; e !== undefined && e !== 'body'; e = parentOf[e]) chain.push(e); return chain }
const build = 'b'.repeat(32)
const otherBuild = 'e'.repeat(32)
const hash = (text) => { let h = 2166136261; for (const c of text) h = Math.imul(h ^ c.charCodeAt(0), 16777619); return (h >>> 0).toString(16).padStart(32, '0') }

let failures = 0
const counts = { liveCopiesStale: 0, decisions: 0, ignoredRule1: 0, ignoredRule3: 0, skippedDrawn: 0, sumSkips: 0, outOfDate: 0 }

function runOne(run) {
  const random = prng(seed * 7919 + run)
  const documentMode = random.chance(0.3)
  const liveKey = documentMode ? 'get_board' : 'get_inventory'
  const liveId = documentMode ? null : 'inv'
  const trace = []
  const fail = (step, message) => {
    failures++
    if (failures <= (process.env.MODEL_TRACE ? 1 : 5)) console.log(`FAIL seed ${seed} run ${run} step ${step}: ${message}\n  trace: ${trace.slice(process.env.MODEL_TRACE ? 0 : -14).join(' | ')}`)
  }

  // The server's side.
  let version = 1
  const renderOf = (filter) => hash(`${liveKey}:${filter}:v${version}`)
  const connections = [] // { instance, filter, queue: [{ seq, sum, call }], alive, lastSeq }
  const answers = [] // call answers waiting

  // The engine's side.
  let state = arrival.initial(build)
  const present = new Set(ids)
  const content = Object.fromEntries(ids.map((id) => [id, 'document']))
  let order = 0
  const calls = [] // { order, op, resolved, live, connection }
  let current = null // the connection of the current instance
  let outOfDate = false

  // The model's own account, kept apart from the function's state.
  const drawn = new Set() // ids the stream drew
  let documentDrawn = false
  let lastSumShown = null // the sum of the stream's last event, if all its markup was applied
  const newestRead = {} // read op -> the highest order the model applied
  let liveRemoved = false // a call removed the live element before the stream drew it

  const modelOwner = (id) => {
    if (id === arrival.failureId) return null
    if (documentDrawn) return liveKey
    return ancestry(id).some((e) => drawn.has(e)) ? liveKey : null
  }
  const drawnInside = (id) => descendantsOf(id).some((d) => present.has(d) && drawn.has(d))

  function connectionOpen(filter, call) {
    const options = documentMode && current === null && call === null ? { sum: renderOf(filter), ownsDocument: true } : {}
    const result = arrival.opened(state, liveKey, options)
    state = result.state
    const connection = { instance: result.instance, filter, queue: [], alive: true, seq: 0, lastSeq: 0 }
    connection.queue.push({ seq: ++connection.seq, sum: renderOf(filter), call })
    connections.push(connection)
    current = connection
    return connection
  }
  if (documentMode) {
    const connection = connectionOpen('', null)
    for (const id of ids) content[id] = connection.queue[0].sum
    documentDrawn = true
    lastSumShown = connection.queue[0].sum
  }

  function commit() {
    version++
    if (current === null || !current.alive) return
    const sum = renderOf(current.filter)
    const last = current.queue.length > 0 ? current.queue[current.queue.length - 1].sum : current.lastSent
    if (sum !== last) current.queue.push({ seq: ++current.seq, sum, call: null })
  }

  // The facts, read off the abstract page by the function the engine reads
  // them with (arrival.targetFacts): an element here is its id.
  const page = {
    byId: (id) => (present.has(id) ? id : null),
    id: (element) => (element === 'body' ? '' : element),
    parent: (element) => (element === 'body' ? null : parentOf[element]),
    contains: (outer, inner) => outer === inner || descendantsOf(outer).includes(inner),
    isBody: (element) => element === 'body',
  }
  const targetFacts = (target) =>
    arrival.targetFacts(state, page, target.kind === 'document' ? null : target.id ?? '', new Set())
  const factsOf = (sum, buildOf, call, stream, items) => ({
    build: buildOf, sum, call, stream,
    items: items.map((item) => (item.kind === 'html' ? { kind: 'html', targets: item.targets.map(targetFacts) } : { kind: item.kind })),
  })

  // What the model says each target must do, from its own account.
  function expectedAction(target, fromStream) {
    if (target.kind === 'document') return documentDrawn && !fromStream ? 'skip-drawn' : 'apply'
    if (target.id === null) return 'skip-no-id'
    if (!present.has(target.id)) return 'skip-missing'
    if (target.id === arrival.failureId) return 'apply'
    if (fromStream) return 'apply'
    if (modelOwner(target.id) !== null || drawnInside(target.id)) return 'skip-drawn'
    return 'apply'
  }

  // The order within an answer, and each step against the model.
  function stepsCheck(step, items, decision, fromStream, label) {
    // In the list's order: each html item's targets, each other item in
    // its place among them.
    const expected = []
    items.forEach((item, index) => {
      if (item.kind === 'html') item.targets.forEach((target, t) => expected.push({ item: index, target: t, action: expectedAction(target, fromStream) }))
      else expected.push({ item: index, action: 'run' })
    })
    if (JSON.stringify(decision.steps) !== JSON.stringify(expected)) {
      fail(step, `${label}: steps ${JSON.stringify(decision.steps)}, the model's ${JSON.stringify(expected)}`)
    }
    counts.skippedDrawn += decision.steps.filter((s) => s.action === 'skip-drawn').length
  }

  // A decision put on the abstract page; no element a stream drew changes
  // but by its stream (rule 2, from the page's side).
  function pageApply(step, items, decision, label, fromStream) {
    for (const s of decision.steps) {
      if (s.action !== 'apply') continue
      const target = items[s.item].targets[s.target]
      const changed = target.kind === 'document' ? ids.filter((id) => id !== arrival.failureId && present.has(id)) : [target.id, ...descendantsOf(target.id)]
      for (const id of changed) {
        if (!fromStream && modelOwner(id) !== null) fail(step, `rule 2: ${id}, drawn by the stream, changed by ${label}`)
        if (target.kind === 'element' && id !== target.id && !target.keeps.includes(id)) {
          if (id === liveId && present.has(id)) liveRemoved = true
          present.delete(id)
          continue
        }
        present.add(id)
        content[id] = label
      }
    }
  }

  const actions = documentMode
    ? ['search', 'select', 'buy', 'buy', 'fail', 'filter', 'filter', 'misc']
    : ['search', 'select', 'buy', 'buy', 'restock', 'restyle', 'fail', 'filter', 'filter', 'filter', 'misc']
  const element = (id, keeps = []) => ({ kind: 'html', targets: [{ kind: 'element', id, keeps }] })
  function itemsOf(op, id) {
    const effects = random.int(3)
    let items
    if (op === 'search') items = [element('results')]
    else if (op === 'select') items = [element('detail')]
    else if (op === 'buy') items = [element('i' + id, ['q' + id]), element('note')]
    else if (op === 'restock') items = [element('inv', descendantsOf('inv'))]
    else if (op === 'restyle') items = [element('shop', random.chance(0.5) ? descendantsOf('shop') : ['h', 'msg'])]
    else if (op === 'fail') return [element(arrival.failureId)]
    else items = [{ kind: 'html', targets: [{ kind: 'element', id: null, keeps: [] }, { kind: 'element', id: 'ghost', keeps: [] }, { kind: 'element', id: 'note', keeps: [] }] }]
    for (let k = 0; k < effects; k++) items.splice(random.int(items.length + 1), 0, { kind: random.pick(['js', 'signals']) })
    return items
  }

  function callMake(step) {
    const op = random.pick(actions)
    order += 1
    if (op === 'filter') {
      const filter = random.pick(['', 'x', 'y'])
      const call = { order, op: liveKey, resolved: false, live: true, connection: null }
      calls.push(call)
      if (current !== null) {
        // The engine replaces the stream: a call riding on it and not yet
        // answered is finished with.
        for (const c of calls) if (c.live && !c.resolved && c.connection === current) c.resolved = true
        current.alive = false
        // As if the engine had not aborted it: half the time its queue can
        // still arrive, and rule 1 must ignore it.
        if (random.chance(0.5)) current.queue.length = 0
      }
      call.connection = connectionOpen(filter, { op: liveKey, order, read: true })
      trace.push(`${step}:filter(${filter})#${order}`)
      return
    }
    const id = op === 'select' || op === 'buy' ? random.pick(['1', '2']) : null
    const read = op === 'search' || op === 'select' || op === 'misc'
    if (!read && op !== 'fail' && op !== 'restyle') commit()
    const call = { order, op, resolved: false, live: false }
    calls.push(call)
    answers.push({ call: { op, order, read }, items: itemsOf(op, id), sum: hash(`${op}#${order}`), record: call, build: build })
    trace.push(`${step}:${op}(${id ?? ''})#${order}`)
  }

  function answerDeliver(index, step) {
    const answer = answers.splice(index, 1)[0]
    const { op, order: o, read } = answer.call
    const result = arrival.arrive(state, factsOf(answer.sum, answer.build, answer.call, null, answer.items))
    state = result.state
    const decision = result.decision
    counts.decisions++
    trace.push(`${step}:answer ${op}#${o}->${decision.apply ? 'apply' : 'ignore'}`)
    if (!decision.resolve) fail(step, `promise: ${op}#${o} answered and not resolved`)
    answer.record.resolved = true
    if (answer.build !== build) return outOfDateCheck(step, answer, decision)
    const older = read && newestRead[op] !== undefined && newestRead[op] > o
    if (older) {
      counts.ignoredRule3++
      if (decision.apply) fail(step, `rule 3: ${op}#${o} applied after #${newestRead[op]}`)
      if (decision.report) fail(step, `report: rule 3's ordinary ignore of ${op}#${o} said as unexpected`)
      return
    }
    if (!decision.apply) { fail(step, `rule 4: ${op}#${o} not applied (${decision.reason})`); return }
    if (read) newestRead[op] = o
    stepsCheck(step, answer.items, decision, false, `${op}#${o}`)
    pageApply(step, answer.items, decision, answer.sum, false)
  }

  function outOfDateCheck(step, answer, decision) {
    counts.outOfDate++
    outOfDate = true
    if (!decision.stopStreams) fail(step, 'another build: streams not stopped')
    if (decision.steps.some((s) => s.action === 'run')) fail(step, 'another build: an effect run')
    for (const s of decision.steps) {
      const target = answer.items[s.item].targets[s.target]
      const notice = target.id === arrival.failureId
      if (notice !== (s.action === 'apply')) fail(step, `another build: ${target.id} ${s.action}`)
    }
    for (const connection of connections) connection.alive = false
    pageApply(step, answer.items, decision, answer.sum, false)
  }

  function eventDeliver(connection, step) {
    const event = connection.queue.shift()
    connection.lastSent = event.sum
    const items = documentMode ? [{ kind: 'html', targets: [{ kind: 'document' }] }, { kind: 'js' }] : [element('inv', descendantsOf('inv')), { kind: 'js' }]
    const isCurrent = connection === current && connection.alive && !outOfDate
    const facts = factsOf(event.sum, build, event.call, { key: liveKey, instance: connection.instance }, items)
    const result = arrival.arrive(state, facts)
    state = result.state
    const decision = result.decision
    counts.decisions++
    trace.push(`${step}:event ${connection.instance}#${event.seq}->${decision.apply ? 'apply' : decision.reason.slice(0, 14)}`)
    if (!isCurrent) {
      counts.ignoredRule1++
      if (decision.apply) fail(step, 'rule 1: an event of a replaced or closed instance applied')
      if (decision.resolve) fail(step, 'rule 1: an event of a replaced or closed instance resolved a call')
      if (decision.report) fail(step, 'report: rule 1\'s ordinary ignore said as unexpected')
      return
    }
    // The model's server sends no event equal to the one before it in an
    // instance, so every repeat it delivers is an instance's first event:
    // the design's skip, never reported.
    const firstOfInstance = connection.lastSeq === 0
    if (event.seq <= connection.lastSeq) fail(step, 'rule 1: an event out of order')
    connection.lastSeq = event.seq
    if (event.call !== null && newestRead[liveKey] !== undefined && newestRead[liveKey] > event.call.order) {
      fail(step, `rule 3: a live call's stream is current after a later call of ${liveKey}`)
    }
    if (event.call !== null) newestRead[liveKey] = event.call.order
    // What the stream puts in place is its own, a repeat too.
    if (documentMode) documentDrawn = true
    else if (present.has(liveId)) drawn.add(liveId)
    if (event.sum === lastSumShown) {
      counts.sumSkips++
      if (decision.apply) fail(step, 'sum: an event repeating the last applied ran again')
      if (!firstOfInstance) fail(step, 'sum: a repeat within an instance the model\'s server never sends')
      if (decision.report) fail(step, 'report: an instance\'s first event repeating the last said as unexpected')
    } else {
      if (!decision.apply) fail(step, `rule 4: the current stream's event not applied (${decision.reason})`)
      stepsCheck(step, items, decision, true, `event #${event.seq}`)
      // Remembered as shown only when all of its markup was put in place.
      const whole = items.every((item) => item.kind !== 'html' || item.targets.every((target) => expectedAction(target, true) === 'apply'))
      pageApply(step, items, decision, event.sum, true)
      lastSumShown = whole ? event.sum : null
    }
    if (event.call !== null) {
      const call = calls.find((c) => c.order === event.call.order)
      if (!decision.resolve) fail(step, `promise: the live call #${event.call.order} answered by its stream and not resolved`)
      call.resolved = true
    }
  }

  // The stream ends; the engine opens it again with the same request, and
  // a call riding on it and not answered rides on the new instance.
  function kill(step) {
    if (current === null || !current.alive || outOfDate) return
    const old = current
    old.alive = false
    old.queue.length = 0
    state = arrival.closed(state, liveKey)
    trace.push(`${step}:kill`)
    const connection = connectionOpen(old.filter, null)
    for (const call of calls) {
      if (!call.live || call.resolved || call.connection !== old) continue
      call.connection = connection
      connection.queue[0].call = { op: liveKey, order: call.order, read: true }
    }
  }

  function otherBuildAnswer(step) {
    if (outOfDate) return
    order += 1
    const call = { order, op: 'fail', resolved: false, live: false }
    calls.push(call)
    answers.push({ call: { op: 'fail', order, read: false }, items: [element(arrival.failureId), { kind: 'js' }], sum: hash(`old#${order}`), record: call, build: otherBuild })
    trace.push(`${step}:deploy#${order}`)
  }

  const steps = 10 + random.int(70)
  let step = 0
  for (; step < steps; step++) {
    const x = random.next()
    const ready = connections.filter((c) => c.queue.length > 0)
    if (x < 0.34) callMake(step)
    else if (x < 0.64 && answers.length > 0) answerDeliver(random.int(answers.length), step)
    else if (x < 0.87 && ready.length > 0) eventDeliver(random.pick(ready), step)
    else if (x < 0.93) kill(step)
    else if (x < 0.995) { commit(); trace.push(`${step}:commit`) }
    else otherBuildAnswer(step)
  }
  // The drain: every answer and every event, in a random order.
  while (answers.length > 0 || connections.some((c) => c.queue.length > 0)) {
    const ready = connections.filter((c) => c.queue.length > 0)
    if (answers.length > 0 && (ready.length === 0 || random.chance(0.5))) answerDeliver(random.int(answers.length), step++)
    else eventDeliver(random.pick(ready), step++)
  }
  for (const call of calls) {
    // A live call whose stream was ended by another build's answer is
    // resolved by the engine when it stops its streams.
    if (!call.resolved && !(outOfDate && call.live)) fail(step, `promise: ${call.op}#${call.order} never resolved`)
  }
  if (current !== null && current.alive && !outOfDate) {
    const newest = renderOf(current.filter)
    const shown = documentMode ? content.note : content.inv
    if (liveRemoved && !documentMode && present.has('inv') && shown !== newest) counts.liveCopiesStale++
    else if ((documentMode || present.has('inv')) && shown !== newest) fail(step, `end: the live element shows ${shown}, the stream's newest is ${newest}`)
  }
}

for (let run = 0; run < runs; run++) runOne(run)

// What the random runs never make: a server that sends one instance the
// same event twice. The first event repeating the document is skipped
// unreported; the instance's second, equal to it, is skipped and reported.
{
  const items = [{ kind: 'js' }]
  const event = { build, sum: hash('repeat'), call: null, stream: { key: 'get_board', instance: 1 }, items }
  let state = arrival.opened(arrival.initial(build), 'get_board', { sum: event.sum, ownsDocument: true }).state
  const first = arrival.arrive(state, event)
  state = first.state
  const second = arrival.arrive(state, event).decision
  const pass = !first.decision.apply && first.decision.reason === arrival.sameSumFirst && !first.decision.report &&
    !second.apply && second.reason === arrival.sameSumLater && second.report
  if (!pass) { failures++; console.log(`FAIL a repeat within an instance: ${JSON.stringify([first.decision, second])}`) }
}
console.log(`counts over ${runs} runs: ${JSON.stringify(counts)}`)
console.log(failures === 0 ? `passed: ${runs} runs, every check` : `FAILED: ${failures} checks (seed ${seed})`)
process.exit(failures === 0 ? 0 : 1)
