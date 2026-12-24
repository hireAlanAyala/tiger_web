// A headless Chromium driven over the DevTools protocol, with node's own
// WebSocket: no npm package. The browser tests fail where no browser is
// found; they never skip (docs/plans/client-travel.md, step 3).
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { spawn } from 'node:child_process'

// Where a browser is looked for, in order: the path in KISSLY_BROWSER, then
// Google's package, then the names Linux distributions install Chromium
// under. Chrome first: GitHub's Ubuntu runner has both, and its
// /usr/bin/chromium is a snapshot of Chromium's main branch, not a release
// (it once printed D-Bus errors there and never listened).
export const browserPaths = [
  '/usr/bin/google-chrome', '/usr/bin/google-chrome-stable', '/usr/bin/chromium', '/usr/bin/chromium-browser',
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
]

function browserFind() {
  const given = process.env.KISSLY_BROWSER
  if (given !== undefined && given !== '') {
    if (!fs.existsSync(given)) throw new Error(`no browser: KISSLY_BROWSER is ${given}, which is not there`)
    return given
  }
  const found = browserPaths.find((candidate) => fs.existsSync(candidate))
  if (found === undefined) {
    throw new Error(`no browser: none of ${browserPaths.join(', ')} is there, and KISSLY_BROWSER is not set. ` +
      'The browser tests fail without one; they do not skip. Install Chromium or Chrome, or set KISSLY_BROWSER to its path.')
  }
  return found
}

// One attempt waits this long for the browser to say where it listens
// (below); a browser that does not is stopped and started again in a new
// profile, this many times in all. A start that hangs once (a loaded
// runner, a first-run step that waits on a service that is not there) is
// not a failed test; one that hangs every time is, with every attempt's
// output. KISSLY_BROWSER_START_MS: another wait, for a slower machine.
export const startMs = Number(process.env.KISSLY_BROWSER_START_MS ?? 60000)
export const attempts = 3
const closeWaitMs = 3000
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

// A browser installed as a snap sees a /tmp of its own and, of the home
// directory, only what is not hidden: its profile goes there, so that this
// process can read and remove it.
export function confined(browser) {
  try {
    if (fs.realpathSync(browser).includes('/snap')) return true
    const head = Buffer.alloc(1024)
    const file = fs.openSync(browser, 'r')
    const read = fs.readSync(file, head, 0, head.length, 0)
    fs.closeSync(file)
    const text = head.subarray(0, read).toString('latin1')
    return text.startsWith('#!') && text.includes('/snap/')
  } catch { return false }
}
export function profileMake(browser, prefix) {
  return fs.mkdtempSync(path.join(confined(browser) ? os.homedir() : os.tmpdir(), prefix))
}
export function groupStop(child, profile) {
  return new Promise((resolve) => {
    const signal = (name) => { try { process.kill(-child.pid, name) } catch {} }
    const gone = () => { try { process.kill(-child.pid, 0); return false } catch { return true } }
    signal('SIGTERM')
    let waited = 0
    const wait = () => {
      if (gone()) { fs.rmSync(profile, { recursive: true, force: true, maxRetries: 3 }); return resolve() }
      waited += 100
      if (waited === closeWaitMs) signal('SIGKILL')
      setTimeout(wait, 100)
    }
    wait()
  })
}

// One start. What is waited for: the browser has made its profile, bound
// its debugging port and said so, on stderr ("DevTools listening on") and
// in the profile's DevToolsActivePort; whichever is read first. Then its
// first page answers.
async function start(browser, options) {
  const profile = profileMake(browser, 'kissly-browser-')
  const flags = ['--headless=new', '--remote-debugging-port=0', `--user-data-dir=${profile}`, '--no-first-run',
    '--no-default-browser-check', '--disable-gpu', '--window-size=1000,800',
    // Nothing of a desktop session is asked for or waited on: no keyring,
    // no sync, no component downloads; shared memory in /tmp, since a
    // container's /dev/shm is small.
    '--password-store=basic', '--use-mock-keychain', '--disable-sync', '--disable-component-update',
    '--disable-background-networking', '--disable-dev-shm-usage', ...(options.flags ?? [])]
  // GitHub's Ubuntu runners refuse Chrome's sandbox its user namespaces
  // (AppArmor); the pages it loads are this test's own.
  if (process.env.GITHUB_ACTIONS === 'true') flags.push('--no-sandbox')
  // No session bus (a CI runner): say so, or the browser tries to start one.
  const env = { ...process.env }
  if (env.DBUS_SESSION_BUS_ADDRESS === undefined || env.DBUS_SESSION_BUS_ADDRESS === '') env.DBUS_SESSION_BUS_ADDRESS = 'disabled:'
  // Its own process group: a distribution's binary is often a launcher
  // script, so the whole group is stopped, not only the launcher.
  const chrome = spawn(browser, [...flags, 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'], detached: true, env })
  let output = ''
  let exited = null
  chrome.stderr.on('data', (data) => { output = (output + data).slice(-4000) })
  chrome.on('exit', (code, signal) => { exited = code ?? signal })
  chrome.on('error', (error) => { exited = error.message })
  try {
    let port = null
    for (let waited = 0; port === null; waited += 50) {
      const said = /DevTools listening on ws:\/\/[^:\s]+:(\d+)\//.exec(output)
      if (said !== null) port = said[1]
      else {
        try {
          const [line] = fs.readFileSync(path.join(profile, 'DevToolsActivePort'), 'utf8').split('\n')
          if (/^\d+$/.test(line) && line !== '0') port = line
        } catch {}
      }
      if (port !== null) break
      if (exited !== null) { await sleep(100); throw new Error(`exited (${exited}) before it listened`) }
      if (waited >= startMs) throw new Error(`did not listen within ${startMs} ms`)
      await sleep(50)
    }
    let target
    for (let waited = 0; target === undefined; waited += 100) {
      const targets = await fetch(`http://127.0.0.1:${port}/json/list`).then((r) => r.json(), () => [])
      target = targets.find((t) => t.type === 'page')
      if (target !== undefined) break
      if (exited !== null) throw new Error(`exited (${exited}) before it had a page`)
      if (waited >= startMs) throw new Error(`listened on ${port} and had no page within ${startMs} ms`)
      await sleep(100)
    }
    return { chrome, profile, port, target }
  } catch (error) {
    await groupStop(chrome, profile)
    throw new Error(`${error.message}; its stderr: ${output.trim() === '' ? '(nothing)' : output.trim()}`)
  }
}

export async function launch(options = {}) {
  const browser = browserFind()
  const failures = []
  let started = null
  for (let attempt = 1; attempt <= attempts && started === null; attempt++) {
    try { started = await start(browser, options) } catch (error) { failures.push(`attempt ${attempt}: ${error.message}`) }
  }
  if (started === null) throw new Error(`${browser} did not start in ${attempts} attempts.\n${failures.join('\n')}`)
  for (const failure of failures) console.log(`${browser}: ${failure} (started again)`)
  const { chrome, profile, port, target } = started
  const pages = []
  async function pageOf(socketUrl) {
    const socket = new WebSocket(socketUrl)
    await new Promise((resolve, reject) => {
      socket.addEventListener('open', resolve)
      socket.addEventListener('error', () => reject(new Error(`${browser}: the socket of a page did not open (${socketUrl})`)))
    })
    pages.push(socket)
    let sequence = 0
    const pending = new Map()
    const logs = []
    // Reasons a page was not restored from the back/forward cache.
    const notRestored = []
    socket.addEventListener('message', (message) => {
      const data = JSON.parse(message.data)
      if (data.id !== undefined && pending.has(data.id)) { pending.get(data.id)(data); pending.delete(data.id) }
      if (data.method === 'Runtime.consoleAPICalled') {
        logs.push(`console.${data.params.type}: ` + data.params.args.map((a) => a.value ?? a.description).join(' '))
      }
      if (data.method === 'Runtime.exceptionThrown') {
        const details = data.params.exceptionDetails
        logs.push('EXCEPTION ' + (details.exception?.description ?? details.text))
      }
      if (data.method === 'Log.entryAdded') logs.push(`log.${data.params.entry.level}: ${data.params.entry.text}`)
      if (data.method === 'Page.backForwardCacheNotUsed') {
        notRestored.push(...data.params.notRestoredExplanations.map((x) => x.reason))
      }
    })
    const cdp = (method, params = {}) => new Promise((resolve, reject) => {
      const id = ++sequence
      pending.set(id, (data) => (data.error ? reject(new Error(`${method}: ${data.error.message}`)) : resolve(data.result)))
      socket.send(JSON.stringify({ id, method, params }))
    })
    const js = async (expression) => {
      const result = await cdp('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true })
      if (result.exceptionDetails) {
        throw new Error(`${expression}\n${result.exceptionDetails.exception?.description ?? result.exceptionDetails.text}`)
      }
      return result.result.value
    }
    await cdp('Runtime.enable')
    await cdp('Page.enable')
    await cdp('Log.enable')
    // A headless page is not focused: without this no focus or blur fires.
    await cdp('Emulation.setFocusEmulationEnabled', { enabled: true })
    return {
      js, logs, notRestored, cdp,
      // Before any script of every page loaded from here on.
      preload: (source) => cdp('Page.addScriptToEvaluateOnNewDocument', { source }),
      navigate: (url) => cdp('Page.navigate', { url }),
      back: async () => {
        const history = await cdp('Page.getNavigationHistory')
        await cdp('Page.navigateToHistoryEntry', { entryId: history.entries[history.currentIndex - 1].id })
      },
      // The text as a person's typing puts it into the focused control.
      type: (text) => cdp('Input.insertText', { text }),
      closePage: () => cdp('Page.close'),
    }
  }
  const first = await pageOf(target.webSocketDebuggerUrl)
  // Another tab of the same profile.
  const newPage = async () => pageOf(
    (await (await fetch(`http://127.0.0.1:${port}/json/new?about:blank`, { method: 'PUT' })).json()).webSocketDebuggerUrl)
  // Resolves when the browser has exited (SIGTERM, then SIGKILL), its
  // profile removed: a run leaves no process and no directory behind.
  const close = () => { for (const socket of pages) socket.close(); return groupStop(chrome, profile) }
  return { name: 'chromium', browser, profile, newPage, close, ...first }
}
