// The stand-in for the Zig server's answers (docs/plans/client-travel.md,
// sections 3, 5 and 6), the engine's peer in the browser tests until step 4
// builds the real ones against the same document:
//   - a navigation (no Kissly-Request): the render's document, with its
//     answer script appended, under the policy;
//   - a call: one `kissly` event on a response that ends;
//   - a live action asked for with Kissly-Stream: 1: a stream keyed by
//     (visitor, page, action), which a request of the same key replaces,
//     with heartbeats, a lifetime, the refusal for room with `retry:`, and
//     an end with the terminating chunk; no `retry:` at its opening;
//     over HTTP/1.0, which has no chunked response, one answer as a call's
//     that begins with `retry:` (ctl.pollRetryMs: no browser asks so, but
//     a proxy may);
//   - the framework's own answers: a notice into #kissly-failure (a failure,
//     a page of another build, an address no route takes), in the words
//     and element of src/framework/failure_page.zig; to a navigation, the
//     failure document or the plain answer, as the server's.
// The server reads no markup: the pages are the build's rewrite (pages/),
// and the engine's script element is the build's (pages/head.js).
//
// Every answer passes a gate a test can hold and release in any order
// (control.hold, control.release). A stream's events stay in order behind a
// held one: one connection.
import http from 'node:http'
import fs from 'node:fs'
import {
  sumOf, digest, itemsCheck, eventOf, documentOf, targets, noticeItems, failureDocument, policy, callHeaders, documentHeaders,
  streamHead, streamEndChunk, chunkOf, streamRefusalOf,
} from './wire.js'
import { pageMake, pageSeal } from '../../../ts/src/items.ts'
import { engineElementSet } from './pages/head.js'
import * as board from './pages/board.js'
import * as shop from './pages/shop.js'
import * as itemsPage from './pages/items.js'
import * as misc from './pages/misc.js'
import * as form from './pages/form.js'
import * as edge from './pages/edge.js'

export { policy }
export const hostile = '</script><!--<script>  "\'`\\ ${x} </SCRIPT ' + 'x'.repeat(30 * 1024)

// The writers of the server's answers over node's http, exported for the
// vectors' check of their bytes (vectors_test.js).
//
// A call's answer: a body with no length that ends when the connection
// closes, as the server's (`Connection: close`, no Content-Length).
export function callHeadSend(res) {
  res.sendDate = false
  res.useChunkedEncodingByDefault = false
  res.writeHead(200, callHeaders)
}
export function callSendWhole(res, event) {
  if (!res.headersSent) callHeadSend(res)
  res.write(event)
  res.end()
}
// A navigation's document, with a new visitor's cookie when it has none.
export function documentSendWhole(res, document, cookie = null, policyOf = undefined) {
  res.sendDate = false
  const headers = documentHeaders(document.length)
  // A route of the tests' under a policy of its own.
  if (policyOf !== undefined) headers['Content-Security-Policy'] = policyOf
  if (cookie !== null) headers['Set-Cookie'] = cookie
  res.writeHead(200, headers)
  res.end(document)
}
// A stream is written on its socket as the server writes it: node's own
// chunked answer adds `Connection: keep-alive` and `Keep-Alive`, which
// the server does not send. The connection is the stream's to its end:
// node writes nothing on it, and it is closed after the terminating
// chunk (`Connection.stream_finish`).
export function streamOf(res) {
  const socket = res.socket
  return {
    socket,
    write: (text) => { if (!socket.destroyed) socket.write(text) },
    end: () => { if (!socket.destroyed) socket.end(streamEndChunk) },
    destroy: () => socket.destroy(),
    onClose: (fn) => socket.on('close', fn),
  }
}
export function streamRefusalSend(res, retryMs) {
  res.socket.end(streamRefusalOf(retryMs))
}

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

// The render's list as the sidecar sends it: the render writes on a page
// of its own and returns nothing, as dispatch.ts runs it. A piece pushed
// unchecked (`pagePushUnchecked`) is another SDK's, written by hand; the
// rest are checked by this SDK, at the call that wrote each.
function itemsOf(render, ctx) {
  const page = pageMake()
  const returned = render(ctx, page)
  if (returned !== undefined) throw new Error('render returned a value; a render writes on page and returns nothing')
  return pageSeal(page).map(({ kind, text }) => ({ kind, text }))
}

export function standIn(engineFile) {
  const engineBytes = fs.readFileSync(engineFile)
  const engineBuild = digest(engineBytes)
  engineElementSet(engineBuild)
  const ctl = {
    // The server's heartbeat (constants.zig, live_heartbeat_ms); the engine's
    // silence timer is reasoned from it.
    build: engineBuild, engineBuild, heartbeatMs: 30000, lifetimeMs: 600000, refuseRetryMs: 500,
    streamsPerVisitor: 4, keepReplacedUntilReleased: false, log: [], db: database(), references: 0,
    throwIn: new Set(), pollRetryMs: null,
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
  // A failure here is a handler that threw, or a list the SDK or the
  // server refused: outcome `failed`, as the server's for the same.
  function failureReference(why) {
    const reference = (++ctl.references).toString(16).padStart(32, '0')
    ctl.log.push({ kind: 'failure', reference, why })
    return reference
  }
  // The render's list, checked; the failure notice where it could not be
  // carried out.
  function run(route, args) {
    try {
      if (ctl.throwIn.has(route.op)) throw new Error('the handler threw (the test asked)')
      const handled = route.handle ? route.handle(args) : {}
      if (route.writes.length > 0) commitsPending.push(route.writes)
      const prefetched = route.prefetch ? { ...handled, ...route.prefetch(args) } : handled
      const items = itemsOf(route.render, { status: 'ok', id: args.id, prefetched })
      if (!route.unchecked) itemsCheck(items)
      return { items, failed: false }
    } catch (error) {
      if (!(error instanceof Error)) throw error
      const reference = failureReference(error.message)
      return { items: noticeItems('failed', reference), failed: true, reference }
    }
  }
  function eventFor(items) {
    const sum = sumOf(items)
    return { sum, text: eventOf(`${ctl.build} ${sum}`, items) }
  }

  // A navigation that failed: the server's failure document, today's, not
  // the engine's element (`failure_page.write`): no engine, no answer
  // script, no policy, never cached.
  function failureDocumentSend(req, res, reference) {
    const document = Buffer.from(failureDocument('failed', reference))
    const headers = {
      'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store', 'Content-Length': document.length, Connection: 'close',
    }
    if (cookies(req).kv === undefined) headers['Set-Cookie'] = visitorCookie()
    res.sendDate = false
    res.writeHead(200, headers)
    res.end(document)
  }
  const visitorCookie = () => `kv=${ctl.references}${Date.now().toString(16)}; Path=/; SameSite=Lax`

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

  // A call's answer (`callSendWhole`): headers and the event together.
  // Held by a rule: with `early` the headers and the event's first line go
  // at once, the rest when released; with `headersOnly` the headers alone.
  // Released with `open`: the whole event, and the response left open
  // until `entry.end()`. A cut closes the connection mid-way: as the body
  // has no length, the browser reads that as the body's end; with `reset`
  // the connection is reset instead, which it reads as an error (a proxy
  // or the network between).
  function callSend(res, info, event) {
    const entry = { id: gate.nextId++, info: { ...info, sum: event.sum }, kind: 'call', sent: 0 }
    entry.deliver = (options = {}) => {
      if (res.destroyed) return
      if (!res.headersSent) callHeadSend(res)
      const cut = () => (options.reset ? res.socket.resetAndDestroy() : res.socket.end())
      if (options.cut) {
        const lines = event.text.split('\n')
        res.write(lines.slice(0, Math.max(1, Math.floor(lines.length / 2))).join('\n') + '\n')
        setTimeout(cut, 30)
      } else if (options.cutAfterEvent) {
        res.write(event.text)
        setTimeout(cut, 30)
      } else if (options.open) {
        res.write(event.text.slice(entry.sent))
        entry.end = () => res.end()
        entry.ended = () => res.writableEnded
      } else callSendWhole(res, event.text.slice(entry.sent))
    }
    const rule = ruleFor(entry.info)
    if (rule === null) return entry.deliver()
    if (rule.early) { callHeadSend(res); entry.sent = event.text.indexOf('\n') + 1; res.write(event.text.slice(0, entry.sent)) }
    if (rule.headersOnly) { callHeadSend(res); res.flushHeaders() }
    if (rule.drop) { res.destroy(); return }
    held(entry)
  }

  // --- streams ---------------------------------------------------------------
  // Each event is one chunk; the events ready at once go out in one write,
  // as a server flushes what it has: a browser may read them at once. The
  // headers go with the first event, as the server's do
  // (`sse.stream_open_frame`): a stream whose first event is held has not
  // begun.
  function pump(stream) {
    let ready = ''
    const head = () => { if (stream.headSent) return ''; stream.headSent = true; return streamHead }
    while (stream.queue.length > 0 && !stream.queue[0].held) {
      const entry = stream.queue.shift()
      if (stream.closed) continue
      if (entry.options?.cut) {
        const lines = entry.text.split('\n')
        const part = Buffer.byteLength(lines.slice(0, Math.max(1, Math.floor(lines.length / 2))).join('\n') + '\n')
        const bytes = Buffer.from(ready + head() + chunkOf(entry.text))
        const whole = bytes.length - Buffer.byteLength(entry.text) - 2
        stream.out.write(bytes.subarray(0, whole + part))
        stream.queue.length = 0
        setTimeout(() => streamClose(stream, 'cut'), 30)
        return
      }
      ready += head() + chunkOf(entry.text)
    }
    if (ready !== '' && !stream.closed) stream.out.write(ready)
    if (stream.closeWhenDrained && stream.queue.length === 0) streamClose(stream, 'replaced (after its held events)')
  }
  function enqueue(stream, kind, event, extra = {}) {
    stream.lastSum = event.sum
    stream.lastEvent = event
    const info = { kind, op: stream.route.op, key: stream.key, sum: event.sum, ...extra }
    const entry = { id: gate.nextId++, kind: 'event', stream, text: event.text, info, held: false }
    entry.held = ruleFor(info) !== null
    stream.queue.push(entry)
    if (entry.held) held(entry)
    pump(stream)
  }
  // A stream the server ends is ended with the terminating chunk, and its
  // connection closed after it; one that is cut loses its connection
  // mid-event. One ended before its first event was sent is told to ask
  // again, as a refusal is (`server_streams.zig`: its place `ended`).
  function streamClose(stream, why) {
    if (stream.closed) return
    stream.closed = true
    clearInterval(stream.heartbeat)
    clearTimeout(stream.lifetime)
    if (streams.get(stream.key) === stream) streams.delete(stream.key)
    ctl.log.push({ kind: 'stream-close', key: stream.key, url: stream.url, why })
    if (why === 'cut' || why === 'client') stream.out.destroy()
    else if (!stream.headSent) stream.out.socket.end(streamRefusalOf(ctl.refuseRetryMs))
    else stream.out.end()
  }
  // A refusal: for room, or because the first page of the page's own
  // stream (order 0) could not be given (`stream_first_render_failed`:
  // the retry).
  function streamRefuse(res, key, url, why) {
    ctl.log.push({ kind: 'stream-refused', key, url, why })
    streamRefusalSend(res, ctl.refuseRetryMs)
  }
  // A live call (an order) whose first page could not be given: the
  // notice as any call's, one chunk, then the terminating chunk
  // (`stream_call_failed_respond`).
  function streamCallFailed(res, key, url, items) {
    ctl.log.push({ kind: 'stream-call-failed', key, url })
    res.socket.end(streamHead + chunkOf(eventFor(items).text) + streamEndChunk)
  }
  // A stream's request the server cannot give a stream (HTTP/1.0: no
  // chunked response) is answered once, as a call is, whatever the answer:
  // a `retry` event of a refusal's wait, then its event, then the end
  // (`http.Request.polls`, `sse.encode_headers`). No place is taken.
  function streamPolled(res, key, url, order, result) {
    ctl.log.push({ kind: 'stream-polled', key, url, order, at: Date.now() })
    callSendWhole(res, `retry: ${ctl.pollRetryMs}\n\n` + eventFor(result.items).text)
  }
  // The stream a request of its key replaces keeps drawing until the new
  // one's first page goes out: a refusal or a failure leaves it, and it
  // is not counted toward the visitor's streams (`live.zig`).
  function streamOpen(res, route, visitor, page, order, query, url) {
    const key = `${visitor} ${page} ${route.op}`
    const old = streams.get(key)
    const visitorStreams = [...streams.values()].filter((stream) => stream.visitor === visitor && !stream.closed && stream !== old)
    if (visitorStreams.length >= ctl.streamsPerVisitor) return streamRefuse(res, key, url, 'room')
    const result = run(route, { id: null, query, body: {} })
    if (ctl.pollRetryMs !== null) return streamPolled(res, key, url, order, result)
    if (result.failed && order !== 0) return streamCallFailed(res, key, url, result.items)
    if (result.failed) return streamRefuse(res, key, url, 'first render failed')
    if (old !== undefined) {
      streams.delete(key)
      if (ctl.keepReplacedUntilReleased && old.queue.some((entry) => entry.held)) old.closeWhenDrained = true
      else streamClose(old, 'replaced')
    }
    const out = streamOf(res)
    const stream = { key, visitor, page, route, query, url, out, queue: [], lastSum: null, closed: false, order, headSent: false }
    streams.set(key, stream)
    ctl.log.push({ kind: 'stream-open', key, url, order, op: route.op })
    // The heartbeat the Zig server sends (sse.zig): an empty comment, one
    // chunk.
    stream.heartbeat = setInterval(() => { if (stream.headSent && stream.queue.length === 0) stream.out.write(chunkOf(':\n\n')) }, ctl.heartbeatMs)
    stream.lifetime = setTimeout(() => streamClose(stream, 'lifetime'), ctl.lifetimeMs)
    out.onClose(() => streamClose(stream, 'client'))
    enqueue(stream, 'first', eventFor(result.items), { order })
    commitsFlush()
  }
  function rerender(tables) {
    for (const stream of [...streams.values()]) {
      if (stream.closed || !stream.route.reads.some((table) => tables.includes(table))) continue
      const result = run(stream.route, { id: null, query: stream.query, body: {} })
      // A re-render that failed sends nothing (the server backs off and
      // tries again; its stream ends after failures in a row).
      if (result.failed) continue
      const event = eventFor(result.items)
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
    // A request on a connection whose stream the server ended: the browser
    // read the terminating chunk and sent its next request there before
    // the close arrived. node holds that response behind the stream's,
    // which is never finished (a stream is written on the socket), so it
    // has no socket. The server reads nothing more on a stream's
    // connection after its end (`Connection.stream_finish`): close it,
    // and the browser sends the request again on another.
    if (res.socket === null) {
      ctl.log.push({ kind: 'after-stream-end', url: req.url })
      return req.socket.destroy()
    }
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
        // The plain answer, as today (`unmapped_response` in server.zig).
        const plain = 'invalid request\n'
        res.sendDate = false
        res.writeHead(200, { 'content-type': 'text/plain', 'content-length': plain.length, connection: 'close' })
        return res.end(plain)
      }
      ctl.log.push({ kind: 'navigation', url: req.url })
      const result = run(found.route, { id: found.id, query: url.searchParams, body })
      commitsFlush()
      res.sendDate = false
      if (result.failed) return failureDocumentSend(req, res, result.reference)
      // A navigation's answer is the page whole: one that places or
      // removes fails, nothing applied (`items_unplaceable`).
      if (result.items.some((item) => targets(item.kind))) {
        return failureDocumentSend(req, res, failureReference('a navigation\'s answer places or removes'))
      }
      const sum = sumOf(result.items)
      const document = Buffer.from(documentOf(engineBuild, `${ctl.build} ${sum}`, found.route.live, result.items))
      return documentSendWhole(res, document, cookies(req).kv === undefined ? visitorCookie() : null, found.route.policy)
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
      return callSend(res, { ...info, notice: 'out-of-date' }, eventFor(noticeItems('out_of_date', null)))
    }
    if (found === null) return callSend(res, { ...info, notice: 'no-route' }, eventFor(noticeItems('not_done', null)))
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
      ctl.throwIn.clear()
      ctl.pollRetryMs = null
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
    raw(predicate, text) { for (const stream of [...streams.values()]) if (predicate(stream)) { const head = stream.headSent ? '' : streamHead; stream.headSent = true; stream.out.write(head + chunkOf(text)) } },
    // A server at fault: each stream's last event sent again on it, which
    // the server never does (it sends no unchanged re-render).
    repeat(predicate) { for (const stream of [...streams.values()]) if (predicate(stream) && !stream.closed) enqueue(stream, 'event', stream.lastEvent) },
    kill(predicate = () => true) { for (const stream of [...streams.values()]) if (predicate(stream)) streamClose(stream, 'killed') },
  }
  return { server, control }
}

// The server's actions: one less than the engine's table (`gone`).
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
    route('fail', 'POST', '/fail', { handle: () => { throw new Error('the handler threw') }, render: (_ctx, page) => page.html('') }),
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
    route('get_events', 'GET', '/events', { prefetch: () => ({}), render: form.renderEvents }),
    route('get_arrivals', 'GET', '/arrivals', { prefetch: () => ({}), render: form.renderArrivals }),
    route('arrivals_bring', 'GET', '/arrivals/bring', { prefetch: () => ({}), render: form.renderArrivalsBring }),
    route('get_table', 'GET', '/table', { prefetch: () => ({}), render: form.renderTable }),
    route('get_markers', 'GET', '/markers', { prefetch: ({ query }) => ({ part: query.get('part') }), render: form.renderMarkers }),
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
