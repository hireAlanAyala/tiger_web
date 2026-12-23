// What a proxy and a browser's connection limit do to a live page, measured:
// the stand-in server (stand_in/server.js) behind caddy in several
// configurations, and one profile's tabs on one live page. A person runs
// it; it is not a gate (it waits out the engine's 30 seconds, more than
// once). Its findings are in docs/plans/client-travel.md, "Open" 5 and 6.
//
//   node packages/client/test/deployment_measure.js [--browser=chromium|firefox|webkit] [--tabs=7] [proxy|tabs]
//
// Needs caddy (KISSLY_CADDY, or /usr/bin/caddy). The caddy it starts has a
// configuration, a storage directory and ports of its own, no admin
// endpoint, and installs no certificate anywhere; it is stopped at the end.
//
// A time is taken twice on one clock: in node when the server has written
// an event (the stand-in writes inside control.commit), and in the page
// when the engine has put it in place (a MutationObserver on <body>).
import fs from 'node:fs'
import net from 'node:net'
import os from 'node:os'
import path from 'node:path'
import { spawn } from 'node:child_process'
import { bundle } from '../bundle.js'
import { standIn } from './stand_in/server.js'
import * as chromium from './chromium.js'
import * as firefox from './firefox.js'
import * as webkit from './webkit.js'

const launchers = { chromium, firefox, webkit }
const given = process.argv.slice(2)
const browserArgument = given.find((a) => a.startsWith('--browser='))
const browserName = browserArgument === undefined ? 'chromium' : browserArgument.slice('--browser='.length)
if (!Object.hasOwn(launchers, browserName)) {
  console.log(`--browser=${browserName}: not one of ${Object.keys(launchers).join(', ')}`)
  process.exit(2)
}
const tabsArgument = given.find((a) => a.startsWith('--tabs='))
const tabsCount = tabsArgument === undefined ? 7 : Number(tabsArgument.slice('--tabs='.length))
const parts = given.filter((a) => !a.startsWith('--'))
const runs = (part) => parts.length === 0 || parts.includes(part)
// Each browser told to accept the proxy's own certificate, for this run.
const insecure = {
  chromium: { flags: ['--ignore-certificate-errors'] },
  firefox: { insecure: true },
  webkit: { insecure: true },
}[browserName]

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
const trace = (...args) => { if (process.env.KISSLY_TRACE) console.error(...args) }
const within = (promise, ms, otherwise) => Promise.race([promise, sleep(ms).then(() => otherwise)])
function portFree() {
  return new Promise((resolve) => {
    const server = net.createServer()
    server.listen(0, '127.0.0.1', () => { const { port } = server.address(); server.close(() => resolve(port)) })
  })
}

const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'kissly-measure-'))
const engineFile = path.join(scratch, 'kissly.js')
fs.writeFileSync(engineFile, bundle(path.join(import.meta.dirname, 'stand_in', 'project.generated.js')))
const { server, control } = standIn(engineFile)
const ctl = control.ctl
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve))
const upstream = server.address().port

// --- caddy -------------------------------------------------------------------

// name, what it is to a person, the site's scheme, and the lines inside
// reverse_proxy (or beside it).
const proxies = [
  { name: 'defaults', scheme: 'http', inside: '', beside: '' },
  { name: 'flush_interval 10s', scheme: 'http', inside: 'flush_interval 10s', beside: '' },
  { name: 'flush_interval 10s, X-Accel-Buffering removed', scheme: 'http', inside: 'flush_interval 10s\n\t\theader_down -X-Accel-Buffering', beside: '' },
  { name: 'encode gzip', scheme: 'http', inside: '', beside: 'encode gzip' },
  { name: 'response_buffers 1MiB', scheme: 'http', inside: 'response_buffers 1MiB', beside: '', holds: true },
  { name: 'tls internal (HTTP/2)', scheme: 'https', inside: '', beside: 'tls internal' },
]
let caddy = null
async function caddyStart() {
  const program = process.env.KISSLY_CADDY ?? '/usr/bin/caddy'
  if (!fs.existsSync(program)) throw new Error(`no caddy: ${program} is not there (set KISSLY_CADDY)`)
  let text = `{\n\tadmin off\n\tpersist_config off\n\tskip_install_trust\n\tauto_https disable_redirects\n` +
    `\tstorage file_system ${path.join(scratch, 'caddy')}\n\tservers {\n\t\tprotocols h1 h2\n\t}\n}\n`
  for (const proxy of proxies) {
    proxy.port = await portFree()
    proxy.base = `${proxy.scheme}://127.0.0.1:${proxy.port}`
    text += `${proxy.base} {\n\tbind 127.0.0.1\n${proxy.beside === '' ? '' : '\t' + proxy.beside + '\n'}` +
      `\treverse_proxy 127.0.0.1:${upstream}${proxy.inside === '' ? '' : ' {\n\t\t' + proxy.inside + '\n\t}'}\n}\n`
  }
  const file = path.join(scratch, 'Caddyfile')
  fs.writeFileSync(file, text)
  caddy = spawn(program, ['run', '--config', file, '--adapter', 'caddyfile'],
    { stdio: ['ignore', 'ignore', 'pipe'], env: { ...process.env, HOME: scratch, XDG_DATA_HOME: path.join(scratch, 'data'), XDG_CONFIG_HOME: path.join(scratch, 'config') } })
  let output = ''
  caddy.stderr.on('data', (data) => { output = (output + data).slice(-3000) })
  for (const proxy of proxies) {
    for (let waited = 0; ; waited += 100) {
      const up = await new Promise((resolve) => {
        const socket = net.connect(proxy.port, '127.0.0.1', () => { socket.destroy(); resolve(true) })
        socket.on('error', () => resolve(false))
      })
      if (up) break
      if (caddy.exitCode !== null || waited > 15000) throw new Error(`caddy did not start: ${output}`)
      await sleep(100)
    }
  }
  // Its own certificate is made at the first request; give it the time.
  await sleep(1500)
}
async function caddyStop() {
  if (caddy === null || caddy.exitCode !== null) return
  caddy.kill('SIGTERM')
  for (let waited = 0; caddy.exitCode === null; waited += 100) {
    if (waited === 3000) caddy.kill('SIGKILL')
    await sleep(100)
  }
}

// --- a page ------------------------------------------------------------------

const watch = `window.__applied = {}; new MutationObserver(() => { const t = document.getElementById('title')?.textContent ?? document.getElementById('inventory')?.dataset.version; if (t !== undefined && window.__applied[t] === undefined) window.__applied[t] = Date.now() }).observe(document.documentElement, { subtree: true, childList: true, characterData: true, attributes: true })`
async function load(page, url, ms = 8000) {
  await within(page.js('window.__old = true').catch(() => {}), 2000)
  // A navigation that cannot get a connection does not come back.
  await within(page.navigate(url).catch(() => {}), 2000)
  for (let t = 0; t < ms; t += 50) {
    const ready = await within(page.js(`!window.__old && location.href.startsWith(${JSON.stringify(url)}) && !!(window.kissly && kissly.ready)`).catch(() => false), 1000, false)
    if (ready) { await within(page.js(watch), 2000); return true }
    await sleep(50)
  }
  return false
}
const median = (values) => { const sorted = [...values].sort((a, b) => a - b); return sorted[Math.floor(sorted.length / 2)] }
const round = (value) => Math.round(value)
// `count` commits, each waited for at most `waitMs`: the time from the
// server's write to the engine's apply, or null where it did not come.
async function commitsMeasure(page, count, waitMs) {
  const times = []
  for (let k = 0; k < count; k++) {
    let version
    control.commit(['board'], (db) => { version = ++db.board.version; db.board.cards.push({ id: 'm' + version, text: 'x' }) })
    const written = Date.now()
    let applied = null
    for (let t = 0; t < waitMs && applied === null; t += 25) {
      applied = (await page.js(`window.__applied['Board ${version}'] ?? null`).catch(() => null)) ?? null
      if (applied === null) await sleep(25)
    }
    times.push(applied === null ? null : applied - written)
    await sleep(200)
  }
  return times
}
const settled = (page, expression, ms) => within(
  page.js(`(() => { const t0 = performance.now(); return (${expression}).then(() => 'resolved after ' + Math.round(performance.now() - t0) + ' ms', (e) => 'rejected ' + e.name + ' (' + (e.detail || e.message) + ') after ' + Math.round(performance.now() - t0) + ' ms') })()`),
  ms, `pending after ${ms} ms`)

async function proxyMeasure() {
  await caddyStart()
  const browser = await launchers[browserName].launch(insecure)
  console.log(`\n== a live page through caddy (${browser.name}, ${browser.browser}) ==`)
  try {
    const targets = [{ name: 'no proxy', base: `http://127.0.0.1:${upstream}` }, ...proxies]
    for (const target of targets) {
      control.reset()
      const line = { to: target.name }
      if (!await load(browser, target.base + '/board')) { console.log(JSON.stringify({ ...line, loaded: false })); continue }
      line.protocol = await browser.js(`performance.getEntriesByType('navigation')[0].nextHopProtocol`)
      const opened = await within((async () => { while (!control.streams().some((s) => s.op === 'get_board')) await sleep(25); return true })(), 3000, false)
      line.streamReachedServer = opened
      const times = await commitsMeasure(browser, target.holds ? 2 : 8, target.holds ? 3000 : 3000)
      const arrived = times.filter((t) => t !== null)
      line.events = `${arrived.length} of ${times.length} arrived`
      if (arrived.length > 0) line.writeToApplyMs = { median: round(median(arrived)), max: round(Math.max(...arrived)) }
      // An event that did not come in 3 s and no proxy holding it: waited
      // for past the server's next heartbeat (every 15 s).
      if (arrived.length < times.length && !target.holds) {
        const [late] = await commitsMeasure(browser, 1, 20000)
        line.oneMoreWaitedForMs = late === null ? 'not within 20 s' : round(late)
        line.heartbeatEveryMs = ctl.heartbeatMs
      }
      // What the proxy sent the browser for the stream, read by a fetch of the page's own.
      line.streamHeaders = await within(browser.js(`(async () => { const c = new AbortController(); const r = await fetch('/board', { headers: { 'Kissly-Request': '${'9'.repeat(32)} 0', 'Kissly-Build': kissly.debug.build(), 'Kissly-Stream': '1' }, signal: c.signal }); const h = {}; for (const n of ['content-type', 'content-encoding', 'x-accel-buffering']) h[n] = r.headers.get(n); c.abort(); return h })()`).catch((e) => String(e.message).split('\n').at(-1)), 4000, 'no headers within 4 s')
      line.call = await settled(browser, `kissly.operation.board_add(null, { text: 'called' })`, 5000)
      console.log(JSON.stringify(line))
      if (!target.holds) continue
      // A stream held back: the document's own stream has no call to
      // reject; a call of a live operation waits on its first event.
      const held = { to: target.name }
      // The server ends the stream (as at its lifetime, ten minutes): what
      // the proxy held is let go.
      const last = ctl.db.board.version
      control.kill()
      const ended = Date.now()
      for (let t = 0; t < 3000 && held.atTheStreamsEnd === undefined; t += 25) {
        const applied = await browser.js(`window.__applied['Board ${last}'] ?? null`).catch(() => null)
        if (applied !== null && applied !== undefined) held.atTheStreamsEnd = `the newest state shown ${applied - ended} ms after the server ended the stream`
        else await sleep(25)
      }
      held.atTheStreamsEnd ??= 'nothing shown within 3 s'
      await load(browser, target.base + '/shop')
      held.liveCall = await settled(browser, `kissly.operation.get_inventory(null, { filter: '' })`, 40000)
      held.requestsOfThatCall = ctl.log.filter((l) => l.kind === 'stream-request' && l.op === 'get_inventory').length
      held.inventoryDrawnBy = await browser.js(`document.getElementById('inventory').dataset.drawnBy ?? 'the stream'`)
      console.log(JSON.stringify(held))
    }
  } finally {
    await browser.close()
    await caddyStop()
  }
}

// --- tabs --------------------------------------------------------------------

// `count` tabs of one profile on the live page /board. What each shows, a
// commit, then a call from the first tab.
async function tabsMeasure(label, base, streamsPerVisitor, options) {
  control.reset()
  ctl.streamsPerVisitor = streamsPerVisitor
  const count = tabsCount
  const browser = await launchers[browserName].launch({ ...options, pages: count })
  try {
    const tabs = [browser]
    const loaded = [await load(browser, base + '/board')]
    for (let k = 1; k < count; k++) {
      const tab = await browser.newPage()
      tabs.push(tab)
      loaded.push(await load(tab, base + '/board', 4000))
      trace('tab', k + 1, loaded[k])
      await sleep(300)
    }
    await sleep(1500)
    const line = { what: label, streamsOfAVisitorAtMost: streamsPerVisitor }
    line.protocol = await browser.js(`performance.getEntriesByType('navigation')[0].nextHopProtocol`)
    line.loaded = loaded.map((yes, k) => (yes ? k + 1 : null)).filter((k) => k !== null)
    const pages = []
    for (const [k, tab] of tabs.entries()) pages.push(loaded[k] ? await within(tab.js('kissly.debug.pageId').catch(() => null), 2000, null) : null)
    const open = control.streams().map((s) => s.key.split(' ')[1])
    line.live = pages.map((page, k) => (page !== null && open.includes(page) ? k + 1 : null)).filter((k) => k !== null)
    line.refusedForRoom = ctl.log.filter((l) => l.kind === 'stream-refused').length
    let version
    control.commit(['board'], (db) => { version = ++db.board.version })
    await sleep(1500)
    const showed = []
    for (const [k, tab] of tabs.entries()) {
      if (loaded[k] && await within(tab.js(`document.getElementById('title').textContent === 'Board ${version}'`).catch(() => false), 2000, false)) showed.push(k + 1)
    }
    line.showedTheCommit = showed
    line.notLoadedShows = []
    for (const [k, tab] of tabs.entries()) {
      if (!loaded[k]) line.notLoadedShows.push([k + 1, await within(tab.js(`location.href + ' ' + document.readyState + ' ' + document.body.textContent.length + ' characters'`).catch(() => 'no answer from the tab'), 2000, 'no answer from the tab')])
    }
    line.callFromTab1 = await settled(browser, `kissly.operation.board_add(null, { text: 'from tab 1' })`, 40000)
    // One tab closed: does a tab that waited get its turn?
    if (loaded.includes(false)) {
      await tabs[1].closePage().catch(() => {})
      await sleep(3000)
      const last = tabs[count - 1]
      line.afterTab2Closed = await within(last.js(`location.pathname + ' ' + !!(window.kissly && kissly.ready)`).catch(() => 'no answer'), 2000, 'no answer')
    }
    console.log(JSON.stringify(line))
  } finally {
    await browser.close()
    ctl.streamsPerVisitor = 4
  }
}

try {
  if (runs('proxy')) await proxyMeasure()
  if (runs('tabs')) {
    console.log(`\n== ${tabsCount} tabs of one profile on one live page (${browserName}) ==`)
    const direct = `http://127.0.0.1:${upstream}`
    await tabsMeasure('HTTP/1.1, no proxy', direct, 4, {})
    await tabsMeasure('HTTP/1.1, no proxy, the visitor\'s limit lifted', direct, 100, {})
    await caddyStart()
    const h2 = proxies.find((proxy) => proxy.scheme === 'https').base
    await tabsMeasure('HTTP/2, through caddy', h2, 4, insecure)
    await tabsMeasure('HTTP/2, through caddy, the visitor\'s limit lifted', h2, 100, insecure)
  }
} finally {
  await caddyStop()
  server.close()
  server.closeAllConnections()
  fs.rmSync(scratch, { recursive: true, force: true })
}
