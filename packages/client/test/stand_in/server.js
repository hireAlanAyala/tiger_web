// The stand-in for the Zig server's answers (docs/plans/client-travel.md,
// sections 3, 5 and 6), the engine's peer in the browser tests until step 4
// builds the real ones against the same document:
//   - a navigation (no Kissly-Request): the render's document, with its
//     answer script appended, under the policy;
//   - a call: one `kissly` event on a response that ends;
//   - a live operation asked for with Kissly-Stream: 1: a stream keyed by
//     (visitor, page, operation), which a request of the same key replaces,
//     with heartbeats, a lifetime, the refusal for room with `retry:`, and
//     an end with the terminating chunk;
//   - the framework's own answers: a notice into #kissly-failure (a failure,
//     a page of another build, an address no route takes).
// The server reads no markup: the pages are the build's rewrite (pages/),
// and the engine's script element is the build's (pages/head.js).
//
// Every answer passes a gate a test can hold and release in any order
// (control.hold, control.release). A stream's events stay in order behind a
// held one: one connection.
import http from 'node:http'
import fs from 'node:fs'
import { sumOf, digest, itemsCheck, eventOf, answerScriptOf, documentIs } from './wire.js'
import { renderItems } from '../../../ts/src/items.ts'
import { engineElement, engineElementSet } from './pages/head.js'
import * as board from './pages/board.js'
import * as shop from './pages/shop.js'
import * as itemsPage from './pages/items.js'
import * as misc from './pages/misc.js'
import * as form from './pages/form.js'
import * as edge from './pages/edge.js'

export const policy = "script-src 'self'; object-src 'none'; base-uri 'none'"
export const hostile = '</script><!--<script>  "\'`\\ ${x} </SCRIPT ' + 'x'.repeat(30 * 1024)

function database() {
  return {
    things: [],
    board: { version: 1, cards: [{ id: 'c1', text: 'First card' }] },
    inventory: {
      version: 1,
      items: [{ id: '1', name: 'apple', qty: 5 }, { id: '2', name: 'banana', qty: 5 }, { id: '3', name: 'cherry', qty: 5 }],
    },
    big: { version: 0 },
    corpus: ['a', 'ab', 'abc', 'abcd', 'b', 'ba', 'bab', 'c'],
    notes: [],
    // The names a page's markup gives its controls and images (section L).
    clobber: { version: 1, qty: 5, form: ['id'], document: [] },
  }
}

// The render's list as the sidecar sends it. An item marked `raw` is
// another SDK's, written by hand; the rest are checked by this SDK.
function itemsOf(returned) {
  if (!Array.isArray(returned)) return renderItems(returned).map(({ kind, text }) => ({ kind, text }))
  const branded = returned.filter((item) => item.raw !== true)
  renderItems(branded)
  return returned.map(({ kind, text }) => ({ kind, text }))
}

export function standIn(engineFile) {
  const engineBytes = fs.readFileSync(engineFile)
  const engineBuild = digest(engineBytes)
  engineElementSet(engineBuild)
  const ctl = {
    build: engineBuild, engineBuild, heartbeatMs: 30000, lifetimeMs: 600000, retryMs: 1000, refuseRetryMs: 500,
    streamsPerVisitor: 4, keepReplacedUntilReleased: false, log: [], db: database(), references: 0,
  }
  const db = () => ctl.db
  const routes = routesOf(db)
  const gate = { rules: [], held: [], nextId: 1, waiters: [] }
  const streams = new Map() // key -> stream
  let commitsPending = []

  function match(method, pathname) {
    for (const route of routes) {
      if (route.method !== method) continue
      const found = new RegExp('^' + route.path.replace(':id', '([^/]+)') + '$').exec(pathname)
      if (found === null) continue
      if (found[1] === undefined) return { route, id: null }
      // The server's rule for a path's `:id` (src/framework/parse.zig,
      // id_parse): 32 lowercase hex digits once its dashes are removed, read
      // from the segment as it was sent. Anything else matches no route.
      const digits = found[1].replace(/-/g, '')
      if (/^[0-9a-f]{32}$/.test(digits)) return { route, id: digits.replace(/^0+(?=.)/, '') }
    }
    return null
  }

  // --- answers ---------------------------------------------------------------
  const notice = (text) => [{ kind: 'html', text: `<div id="kissly-failure" role="alert" class="kissly-notice"><p>${text}</p></div>` }]
  function failureItems(why) {
    const reference = (++ctl.references).toString(16).padStart(8, '0')
    ctl.log.push({ kind: 'failure', reference, why })
    return notice(`The operation failed. Nothing was applied. Reference ${reference}.`)
  }
  // The render's list, checked; the failure notice where it could not be
  // carried out.
  function run(route, args) {
    try {
      const handled = route.handle ? route.handle(args) : {}
      if (route.writes.length > 0) commitsPending.push(route.writes)
      const prefetched = route.prefetch ? { ...handled, ...route.prefetch(args) } : handled
      const items = itemsOf(route.render({ status: 'ok', id: args.id, prefetched }))
      if (!route.unchecked) itemsCheck(items)
      return { items, failed: false }
    } catch (error) {
      if (!(error instanceof Error)) throw error
      return { items: failureItems(error.message), failed: true }
    }
  }
  function eventFor(items) {
    const sum = sumOf(items)
    return { sum, text: eventOf(`${ctl.build} ${sum}`, items) }
  }
  // A navigation's document: the render's markup as it is, then its answer
  // script. The server's own documents (the failure page, a fragment asked
  // for by a navigation) carry the engine's element, which it knows.
  function documentOf(items, failed, live) {
    const sum = sumOf(items)
    let markup = failed
      ? `<!DOCTYPE html><html><head><meta charset="utf-8">${engineElement}<title>Failed</title></head><body>${items[0].text}</body></html>`
      : items.filter((item) => item.kind === 'html').map((item) => item.text).join('')
    if (!failed && !documentIs(markup)) markup = `<!DOCTYPE html><html><head><meta charset="utf-8">${engineElement}</head><body>${markup}`
    return markup + answerScriptOf(`${ctl.build} ${sum}`, live && !failed, failed ? [] : items)
  }

  // --- the gate ----------------------------------------------------------------
  function held(entry) {
    gate.held.push(entry)
    for (const waiter of [...gate.waiters]) {
      if (gate.held.filter(waiter.predicate).length < waiter.count) continue
      gate.waiters.splice(gate.waiters.indexOf(waiter), 1)
      waiter.resolve()
    }
  }
  function ruleFor(info) {
    const index = gate.rules.findIndex((rule) => rule.match(info))
    if (index < 0) return null
    const rule = gate.rules[index]
    if (rule.once || (rule.times !== undefined && --rule.times <= 0)) gate.rules.splice(index, 1)
    return rule
  }

  // A call's answer: headers and the event together. Held by a rule: with
  // `early` the headers and the event's first line go at once, the rest
  // when released; with `headersOnly` the headers alone, chunked. Released
  // with `open`: the whole event, and the response left open until
  // `entry.end()`.
  function callSend(res, info, event) {
    const headers = {
      'content-type': 'text/event-stream', 'cache-control': 'no-store', 'content-security-policy': policy,
      'content-length': Buffer.byteLength(event.text),
    }
    const { 'content-length': length, ...chunked } = headers
    const entry = { id: gate.nextId++, info: { ...info, sum: event.sum }, kind: 'call', sent: 0 }
    entry.deliver = (options = {}) => {
      if (res.destroyed) return
      if (!res.headersSent) res.writeHead(200, options.open ? chunked : headers)
      if (options.cut) {
        const lines = event.text.split('\n')
        res.write(lines.slice(0, Math.max(1, Math.floor(lines.length / 2))).join('\n') + '\n')
        setTimeout(() => res.destroy(), 30)
      } else if (options.cutAfterEvent) {
        res.write(event.text)
        setTimeout(() => res.destroy(), 30)
      } else if (options.open) {
        res.write(event.text)
        entry.end = () => res.end()
        entry.ended = () => res.writableEnded
      } else res.end(event.text.slice(entry.sent))
    }
    const rule = ruleFor(entry.info)
    if (rule === null) return entry.deliver()
    if (rule.early) { entry.sent = event.text.indexOf('\n') + 1; res.writeHead(200, headers); res.write(event.text.slice(0, entry.sent)) }
    if (rule.headersOnly) { res.writeHead(200, chunked); res.flushHeaders() }
    if (rule.drop) { res.destroy(); return }
    held(entry)
  }

  // --- streams ---------------------------------------------------------------
  // The events ready at once go out in one write, as a server flushes
  // what it has: a browser may read them in one chunk.
  function pump(stream) {
    let ready = ''
    while (stream.queue.length > 0 && !stream.queue[0].held) {
      const entry = stream.queue.shift()
      if (stream.closed) continue
      if (entry.options?.cut) {
        const lines = entry.text.split('\n')
        stream.res.write(ready + lines.slice(0, Math.max(1, Math.floor(lines.length / 2))).join('\n') + '\n')
        stream.queue.length = 0
        setTimeout(() => streamClose(stream, 'cut'), 30)
        return
      }
      ready += entry.text
    }
    if (ready !== '' && !stream.closed) stream.res.write(ready)
    if (stream.closeWhenDrained && stream.queue.length === 0) streamClose(stream, 'replaced (after its held events)')
  }
  function enqueue(stream, kind, event, extra = {}) {
    stream.lastSum = event.sum
    const info = { kind, op: stream.route.op, key: stream.key, sum: event.sum, ...extra }
    const entry = { id: gate.nextId++, kind: 'event', stream, text: event.text, info, held: false }
    entry.held = ruleFor(info) !== null
    stream.queue.push(entry)
    if (entry.held) held(entry)
    pump(stream)
  }
  // A stream the server ends is ended with the terminating chunk; one that
  // is cut loses its connection mid-event.
  function streamClose(stream, why) {
    if (stream.closed) return
    stream.closed = true
    clearInterval(stream.heartbeat)
    clearTimeout(stream.lifetime)
    if (streams.get(stream.key) === stream) streams.delete(stream.key)
    ctl.log.push({ kind: 'stream-close', key: stream.key, url: stream.url, why })
    if (why === 'cut' || why === 'client') stream.res.destroy()
    else stream.res.end()
  }
  function streamOpen(res, route, visitor, page, order, query, url) {
    const key = `${visitor} ${page} ${route.op}`
    const old = streams.get(key)
    if (old !== undefined) {
      streams.delete(key)
      if (ctl.keepReplacedUntilReleased && old.queue.some((entry) => entry.held)) old.closeWhenDrained = true
      else streamClose(old, 'replaced')
    }
    const visitorStreams = [...streams.values()].filter((stream) => stream.visitor === visitor && !stream.closed)
    if (visitorStreams.length >= ctl.streamsPerVisitor) {
      ctl.log.push({ kind: 'stream-refused', key, url })
      res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-store', 'content-security-policy': policy })
      res.end(`retry: ${ctl.refuseRetryMs}\n\n`)
      return
    }
    res.writeHead(200, {
      'content-type': 'text/event-stream', 'cache-control': 'no-store', 'x-accel-buffering': 'no', 'content-security-policy': policy,
    })
    res.write(`retry: ${ctl.retryMs}\n\n`)
    const stream = { key, visitor, page, route, query, url, res, queue: [], lastSum: null, closed: false, order }
    streams.set(key, stream)
    ctl.log.push({ kind: 'stream-open', key, url, order, op: route.op })
    // The heartbeat the Zig server sends (sse.zig): an empty comment.
    stream.heartbeat = setInterval(() => { if (stream.queue.length === 0) stream.res.write(':\n\n') }, ctl.heartbeatMs)
    stream.lifetime = setTimeout(() => streamClose(stream, 'lifetime'), ctl.lifetimeMs)
    res.on('close', () => streamClose(stream, 'client'))
    const result = run(route, { id: null, query, body: {} })
    enqueue(stream, 'first', eventFor(result.items), { order })
    commitsFlush()
  }
  function rerender(tables) {
    for (const stream of [...streams.values()]) {
      if (stream.closed || !stream.route.reads.some((table) => tables.includes(table))) continue
      const event = eventFor(run(stream.route, { id: null, query: stream.query, body: {} }).items)
      // Unchanged, so not sent: the sum of the whole list.
      if (event.sum !== stream.lastSum) enqueue(stream, 'event', event)
    }
  }
  function commitsFlush() {
    const commits = commitsPending
    commitsPending = []
    for (const tables of commits) rerender(tables)
  }

  // --- HTTP ------------------------------------------------------------------
  const bodyRead = (req) => new Promise((resolve) => { let body = ''; req.on('data', (d) => (body += d)); req.on('end', () => resolve(body)) })
  const cookies = (req) => Object.fromEntries((req.headers.cookie ?? '').split(';').map((c) => c.trim().split('=')).filter((c) => c.length === 2))

  const server = http.createServer(async (req, res) => {
    const url = new URL(req.url, 'http://stand-in')
    const pathname = url.pathname
    if (pathname.startsWith('/kissly-') && pathname.endsWith('.js')) {
      if (pathname !== `/kissly-${engineBuild}.js`) { res.writeHead(404); return res.end() }
      res.writeHead(200, { 'content-type': 'text/javascript', 'cache-control': 'public, max-age=31536000, immutable' })
      return res.end(engineBytes)
    }
    if (pathname.startsWith('/style-')) {
      const version = Number(pathname.slice('/style-'.length, -'.css'.length)) | 0
      res.writeHead(200, { 'content-type': 'text/css', 'cache-control': 'public, max-age=31536000, immutable' })
      return res.end(`body { --style-version: ${version}; } #title { color: rgb(${(version * 40) % 256}, 0, 0); }`)
    }
    if (pathname === '/favicon.ico') { res.writeHead(204); return res.end() }
    const request = req.headers['kissly-request']
    const visitor = cookies(req).kv ?? 'anonymous'
    let body = {}
    if (req.method === 'POST') { const text = await bodyRead(req); try { body = text === '' ? {} : JSON.parse(text) } catch { body = {} } }
    const found = match(req.method, pathname)

    if (request === undefined) {
      if (found === null) {
        res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'content-security-policy': policy })
        return res.end('<!DOCTYPE html><title>Not found</title><p>This could not be done.</p>')
      }
      ctl.log.push({ kind: 'navigation', url: req.url })
      const result = run(found.route, { id: found.id, query: url.searchParams, body })
      commitsFlush()
      const document = Buffer.from(documentOf(result.items, result.failed, found.route.live))
      const headers = { 'content-type': 'text/html; charset=utf-8', 'content-security-policy': found.route.policy ?? policy, 'content-length': document.length }
      if (cookies(req).kv === undefined) headers['set-cookie'] = `kv=${ctl.references}${Date.now().toString(16)}; Path=/; SameSite=Lax`
      res.writeHead(200, headers)
      return res.end(document)
    }

    const fields = /^([0-9a-f]{32}) (\d+)$/.exec(request)
    const page = fields === null ? 'malformed' : fields[1]
    const order = fields === null ? 0 : Number(fields[2])
    const wantsStream = req.headers['kissly-stream'] === '1'
    const info = {
      kind: 'call', op: found?.route.op ?? null, id: found?.id ?? null, order, query: Object.fromEntries(url.searchParams), url: req.url, stream: wantsStream,
    }
    ctl.log.push({ kind: wantsStream ? 'stream-request' : 'call', url: req.url, order, op: info.op, build: req.headers['kissly-build'] })
    if (req.headers['kissly-build'] !== ctl.build) {
      return callSend(res, { ...info, notice: 'out-of-date' }, eventFor(notice('This page is out of date. Nothing was changed. Reload to continue.')))
    }
    if (found === null) return callSend(res, { ...info, notice: 'no-route' }, eventFor(notice('This could not be done.')))
    if (wantsStream && found.route.live) return streamOpen(res, found.route, visitor, page, order, url.searchParams, req.url)
    const result = run(found.route, { id: found.id, query: url.searchParams, body })
    const event = eventFor(result.items)
    // The write's commit makes the live events first; then the call's answer.
    commitsFlush()
    callSend(res, { ...info, failed: result.failed }, event)
  })

  const control = {
    ctl,
    reset() {
      ctl.db = database()
      ctl.log.length = 0
      gate.rules.length = 0
      for (const entry of gate.held.splice(0)) if (entry.kind === 'call') entry.deliver()
      for (const stream of [...streams.values()]) streamClose(stream, 'reset')
    },
    // Holds every answer `match(info)` says yes to; { once, times, early
    // (headers at once), drop (the connection closed, nothing sent) }.
    hold(match, options = {}) { const rule = { match, ...options }; gate.rules.push(rule); return rule },
    unhold(rule) { const index = gate.rules.indexOf(rule); if (index >= 0) gate.rules.splice(index, 1) },
    held(predicate = () => true) { return gate.held.filter((entry) => predicate(entry.info)) },
    waitHeld(predicate, count = 1, ms = 5000) {
      if (gate.held.filter((entry) => predicate(entry.info)).length >= count) return Promise.resolve()
      return new Promise((resolve, reject) => {
        const waiter = { predicate: (entry) => predicate(entry.info), count, resolve }
        gate.waiters.push(waiter)
        setTimeout(() => {
          const index = gate.waiters.indexOf(waiter)
          if (index < 0) return
          gate.waiters.splice(index, 1)
          reject(new Error(`timed out waiting for ${count} held answers; held: ${JSON.stringify(gate.held.map((entry) => entry.info))}`))
        }, ms)
      })
    },
    release(entry, options = {}) {
      const index = gate.held.indexOf(entry)
      if (index < 0) throw new Error('not held')
      gate.held.splice(index, 1)
      if (entry.kind === 'call') return entry.deliver(options)
      entry.held = false
      entry.options = options
      pump(entry.stream)
    },
    commit(tables, mutate) { mutate(ctl.db); rerender(tables) },
    streams: () => [...streams.values()].map((stream) => ({ key: stream.key, url: stream.url, op: stream.route.op, queue: stream.queue.length })),
    // Bytes written to a stream as they are, outside its events.
    raw(predicate, text) { for (const stream of [...streams.values()]) if (predicate(stream)) stream.res.write(text) },
    kill(predicate = () => true) { for (const stream of [...streams.values()]) if (predicate(stream)) streamClose(stream, 'killed') },
  }
  return { server, control }
}

// The server's operations: one less than the engine's table (`gone`).
function routesOf(db) {
  const route = (op, method, path, options) => ({ op, method, path, live: false, reads: [], writes: [], ...options })
  const buy = ({ id }) => {
    const inventory = db().inventory
    const item = inventory.items.find((i) => i.id === id)
    item.qty--
    inventory.version++
    return { item: { ...item } }
  }
  const boardAdd = ({ body }) => {
    const board = db().board
    board.version++
    const text = String(body.text ?? 'card ' + board.version)
    board.cards.push({ id: 'c' + board.version, text })
    return { added: text }
  }
  const restock = () => {
    const inventory = db().inventory
    for (const item of inventory.items) item.qty = 5
    inventory.version++
    return { inventory }
  }
  const search = ({ query }) => {
    const q = query.get('q') ?? ''
    return { q, hits: db().corpus.filter((word) => word.startsWith(q)) }
  }
  const items = ({ query }) => ({ shape: query.get('shape') ?? 'fragments', n: query.get('n') ?? '1', hostile })
  const clobber = ({ query }) => ({ clobber: db().clobber, shape: query.get('shape') ?? 'div', root: query.get('root') ?? '' })
  const clobberWrite = () => { const c = db().clobber; c.qty--; c.version++; return { qty: c.qty } }
  const noteSave = ({ body }) => { db().notes.push(String(body.body)); return { saved: String(body.body) } }
  return [
    route('get_board', 'GET', '/board', { live: true, reads: ['board'], prefetch: () => ({ board: db().board }), render: board.render }),
    route('board_add', 'POST', '/board/add', { writes: ['board'], handle: boardAdd, render: board.renderAdd }),
    route('fail', 'POST', '/fail', { handle: () => { throw new Error('the handler threw') }, render: () => '' }),
    route('get_shop', 'GET', '/shop', { prefetch: () => ({ inventory: db().inventory }), render: shop.render }),
    route('get_inventory', 'GET', '/inventory', {
      live: true, reads: ['inventory'], prefetch: ({ query }) => ({ inventory: db().inventory, filter: query.get('filter') ?? '' }), render: shop.renderInventory,
    }),
    route('get_shop_live', 'GET', '/shop/live', { live: true, reads: ['inventory'], prefetch: () => ({ inventory: db().inventory }), render: shop.renderShopLive }),
    route('buy', 'POST', '/buy/:id', { writes: ['inventory'], handle: buy, render: shop.renderBuy }),
    route('restock', 'POST', '/restock', { writes: ['inventory'], handle: restock, render: shop.renderRestock }),
    route('restyle_shop', 'POST', '/shop/restyle', { handle: ({ body }) => ({ keep: Boolean(body.keep) }), render: shop.renderRestyle }),
    route('search', 'GET', '/search', { prefetch: search, render: shop.renderSearch }),
    route('select_item', 'GET', '/select/:id', { prefetch: () => ({}), render: shop.renderSelect }),
    route('get_items', 'GET', '/items', { prefetch: items, render: itemsPage.render }),
    route('get_own_failure', 'GET', '/own-failure', { prefetch: () => ({}), render: misc.render }),
    route('get_big', 'GET', '/big', { prefetch: () => ({}), render: misc.renderBig }),
    route('refresh_grid', 'GET', '/big/grid', { prefetch: ({ query }) => ({ n: Number(query.get('n') ?? 1) }), render: misc.renderGrid }),
    route('get_live_big', 'GET', '/live-big', { live: true, reads: ['big'], prefetch: () => ({ big: db().big }), render: misc.renderLiveBig }),
    route('get_note', 'GET', '/note', { prefetch: () => ({ notes: db().notes }), render: form.render }),
    route('save_note', 'POST', '/note/save', { handle: noteSave, render: form.renderSave }),
    // The shop under a policy that lets no string become markup.
    route('get_trusted', 'GET', '/trusted', { prefetch: () => ({ inventory: db().inventory }), render: shop.render, policy: policy + "; require-trusted-types-for 'script'" }),
    route('create_thing', 'POST', '/thing/create/:id', { handle: ({ id }) => { db().things.push(id); return { made: id } }, render: edge.renderMade }),
    route('get_edge', 'GET', '/edge', { prefetch: ({ query }) => ({ assign: query.get('assign') === '1' }), render: edge.renderEdge }),
    route('edge_answer', 'GET', '/edge/answer', { unchecked: true, prefetch: ({ query }) => ({ which: query.get('which') }), render: edge.renderEdgeAnswer }),
    route('get_clobber', 'GET', '/clobber', { prefetch: clobber, render: edge.renderClobber }),
    route('clobber_swap', 'GET', '/clobber/swap', { prefetch: clobber, render: edge.renderClobberSwap }),
    route('clobber_document', 'GET', '/clobber/document', { prefetch: clobber, render: edge.renderClobberDocument }),
    route('get_clobber_live', 'GET', '/clobber/live', { live: true, reads: ['clobber'], prefetch: clobber, render: edge.renderClobberLive }),
    route('clobber_write', 'POST', '/clobber/write', { writes: ['clobber'], handle: clobberWrite, render: edge.renderClobberWrite }),
  ]
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const { server } = standIn(process.argv[2])
  const port = Number(process.argv[3] ?? 3105)
  server.listen(port, '127.0.0.1', () => console.log(`http://127.0.0.1:${port}/board`))
}
