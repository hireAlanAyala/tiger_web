// A headless Chromium driven over the DevTools protocol, with node's own
// WebSocket: no npm package. The browser tests fail where no browser is
// found; they never skip (docs/plans/client-travel.md, step 3).
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { spawn } from 'node:child_process'

// Where a browser is looked for, in order: the path in KISSLY_BROWSER, then
// the names Linux distributions and Google's package install it under
// (GitHub's Ubuntu runner has /usr/bin/google-chrome).
export const browserPaths = [
  '/usr/bin/chromium', '/usr/bin/chromium-browser', '/usr/bin/google-chrome', '/usr/bin/google-chrome-stable',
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

const startMs = 15000
const closeWaitMs = 3000

export async function launch() {
  const browser = browserFind()
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'kissly-browser-'))
  const flags = ['--headless=new', '--remote-debugging-port=0', `--user-data-dir=${profile}`, '--no-first-run',
    '--no-default-browser-check', '--disable-gpu', '--window-size=1000,800']
  // GitHub's Ubuntu runners refuse Chrome's sandbox its user namespaces
  // (AppArmor); the pages it loads are this test's own.
  if (process.env.GITHUB_ACTIONS === 'true') flags.push('--no-sandbox')
  // Its own process group: a distribution's binary is often a launcher
  // script, so the whole group is stopped, not only the launcher.
  const chrome = spawn(browser, [...flags, 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'], detached: true })
  const group = (signal) => { try { process.kill(-chrome.pid, signal) } catch {} }
  const socketUrl = await new Promise((resolve, reject) => {
    let output = ''
    const timer = setTimeout(() => reject(new Error(`${browser} did not start within ${startMs} ms: ${output}`)), startMs)
    chrome.stderr.on('data', (data) => {
      output += data
      const found = /DevTools listening on (ws:\/\/\S+)/.exec(output)
      if (found !== null) { clearTimeout(timer); resolve(found[1]) }
    })
    chrome.on('exit', (code) => { clearTimeout(timer); reject(new Error(`${browser} exited (${code}) before it listened: ${output}`)) })
  })
  const port = new URL(socketUrl).port
  const targets = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json()
  const socket = new WebSocket(targets.find((target) => target.type === 'page').webSocketDebuggerUrl)
  await new Promise((resolve) => socket.addEventListener('open', resolve))
  let sequence = 0
  const pending = new Map()
  const logs = []
  const listeners = []
  socket.addEventListener('message', (message) => {
    const data = JSON.parse(message.data)
    for (const listener of listeners) if (listener.method === data.method) listener.fn(data.params)
    if (data.id !== undefined && pending.has(data.id)) { pending.get(data.id)(data); pending.delete(data.id) }
    if (data.method === 'Runtime.consoleAPICalled') {
      logs.push(`console.${data.params.type}: ` + data.params.args.map((a) => a.value ?? a.description).join(' '))
    }
    if (data.method === 'Runtime.exceptionThrown') {
      const details = data.params.exceptionDetails
      logs.push('EXCEPTION ' + (details.exception?.description ?? details.text))
    }
    if (data.method === 'Log.entryAdded') logs.push(`log.${data.params.entry.level}: ${data.params.entry.text}`)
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
  const on = (method, fn) => listeners.push({ method, fn })
  await cdp('Runtime.enable')
  await cdp('Page.enable')
  await cdp('Log.enable')
  // A headless page is not focused: without this no focus or blur fires.
  await cdp('Emulation.setFocusEmulationEnabled', { enabled: true })
  // Resolves when the browser has exited (SIGTERM, then SIGKILL), its
  // profile removed: a run leaves no process and no directory behind.
  const close = () => new Promise((resolve) => {
    socket.close()
    const gone = () => { try { process.kill(-chrome.pid, 0); return false } catch { return true } }
    group('SIGTERM')
    let waited = 0
    const wait = () => {
      if (gone()) { fs.rmSync(profile, { recursive: true, force: true }); return resolve() }
      waited += 100
      if (waited === closeWaitMs) group('SIGKILL')
      setTimeout(wait, 100)
    }
    wait()
  })
  return { browser, cdp, js, logs, close, on }
}
