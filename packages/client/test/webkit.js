// WebKitGTK's MiniBrowser driven over WebKit's own inspector protocol, with
// node's own WebSocket: no npm package and no WebKitWebDriver (a
// distribution may ship the library without it). The same small interface
// as chromium.js.
//
// WebKitGTK has no headless mode. It is given a display nobody sees: a
// Wayland compositor of its own with the headless backend (sway), in a
// runtime directory of its own, so no window opens on a desktop. Without
// both programs the run fails, naming them; it never skips. It is for a
// person's machine, not a gate: GitHub's runner has neither.
import fs from 'node:fs'
import net from 'node:net'
import os from 'node:os'
import path from 'node:path'
import { spawn } from 'node:child_process'

export const browserPaths = [
  '/usr/lib/webkit2gtk-4.1/MiniBrowser', '/usr/lib/webkitgtk-6.0/MiniBrowser',
  '/usr/lib/x86_64-linux-gnu/webkit2gtk-4.1/MiniBrowser', '/usr/lib/x86_64-linux-gnu/webkitgtk-6.0/MiniBrowser',
]
export const compositorPaths = ['/usr/bin/sway']

function find(variable, paths, what) {
  const given = process.env[variable]
  if (given !== undefined && given !== '') {
    if (!fs.existsSync(given)) throw new Error(`no browser: ${variable} is ${given}, which is not there`)
    return given
  }
  const found = paths.find((candidate) => fs.existsSync(candidate))
  if (found === undefined) {
    throw new Error(`no browser: ${what}: none of ${paths.join(', ')} is there, and ${variable} is not set. ` +
      'WebKit was asked for: the browser tests fail without it; they do not skip.')
  }
  return found
}

const startMs = 30000
const closeWaitMs = 3000
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

function portFree() {
  return new Promise((resolve) => {
    const server = net.createServer()
    server.listen(0, '127.0.0.1', () => { const { port } = server.address(); server.close(() => resolve(port)) })
  })
}

// options.pages: how many windows the browser starts with (its inspector
// cannot open one); newPage gives the next. options.insecure: a certificate
// nobody signed is accepted (a proxy's own, in a measurement).
export async function launch(options = {}) {
  const browser = find('KISSLY_WEBKIT', browserPaths, 'WebKitGTK\'s MiniBrowser')
  const compositor = find('KISSLY_WEBKIT_COMPOSITOR', compositorPaths, 'a Wayland compositor to run it unseen')
  const pagesCount = options.pages ?? 1
  // Short: a Unix socket's path holds 107 bytes.
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'kissly-webkit-'))
  const runtime = path.join(profile, 'run')
  fs.mkdirSync(runtime, { mode: 0o700 })
  fs.writeFileSync(path.join(profile, 'sway.conf'), 'output HEADLESS-1 resolution 1000x800\n')
  const environment = { ...process.env, XDG_RUNTIME_DIR: runtime, HOME: profile, XDG_DATA_HOME: path.join(profile, 'data'),
    XDG_CACHE_HOME: path.join(profile, 'cache'), XDG_CONFIG_HOME: path.join(profile, 'config') }
  for (const name of ['WAYLAND_DISPLAY', 'DISPLAY', 'HYPRLAND_INSTANCE_SIGNATURE', 'SWAYSOCK', 'I3SOCK']) delete environment[name]
  const children = []
  const run = (program, args, env) => {
    const child = spawn(program, args, { stdio: ['ignore', 'ignore', 'pipe'], detached: true, env })
    child.output = ''
    child.stderr.on('data', (data) => { child.output = (child.output + data).slice(-2000) })
    children.push(child)
    return child
  }
  const gone = (child) => { try { process.kill(-child.pid, 0); return false } catch { return true } }
  const stop = async () => {
    for (const child of [...children].reverse()) {
      try { process.kill(-child.pid, 'SIGTERM') } catch {}
      for (let waited = 0; !gone(child); waited += 100) {
        if (waited === closeWaitMs) { try { process.kill(-child.pid, 'SIGKILL') } catch {} }
        await sleep(100)
      }
    }
    fs.rmSync(profile, { recursive: true, force: true })
  }
  let port
  try {
    // WLR_BACKENDS=headless: never a window nested in the desktop's own
    // compositor. pixman: no GPU needed.
    const sway = run(compositor, ['-c', path.join(profile, 'sway.conf')],
      { ...environment, WLR_BACKENDS: 'headless', WLR_RENDERER: 'pixman', WLR_LIBINPUT_NO_DEVICES: '1' })
    let display
    for (let waited = 0; display === undefined; waited += 50) {
      display = fs.readdirSync(runtime).find((name) => /^wayland-\d+$/.test(name))
      if (display !== undefined) break
      if (sway.exitCode !== null || waited > startMs) throw new Error(`${compositor} did not start: ${sway.output}`)
      await sleep(50)
    }
    port = await portFree()
    const mini = run(browser, ['--enable-developer-extras=true', ...(options.insecure === true ? ['--ignore-tls-errors'] : []), ...Array(pagesCount).fill('about:blank')],
      { ...environment, WAYLAND_DISPLAY: display, GDK_BACKEND: 'wayland', WEBKIT_INSPECTOR_HTTP_SERVER: `127.0.0.1:${port}` })
    for (let waited = 0; ; waited += 100) {
      const listed = await fetch(`http://127.0.0.1:${port}/`).then((r) => r.text(), () => '')
      if ((listed.match(/\/socket\/\d+\/\d+\/WebPage/g) ?? []).length >= pagesCount) break
      if (mini.exitCode !== null || waited > startMs) throw new Error(`${browser} did not start: ${mini.output}`)
      await sleep(100)
    }
  } catch (error) {
    await stop()
    throw error
  }
  const listed = await (await fetch(`http://127.0.0.1:${port}/`)).text()
  const sockets = [...new Set(listed.match(/\/socket\/\d+\/\d+\/WebPage/g))]
  const open = []

  // A page's commands go to its target, wrapped; a navigation to another
  // process brings a new target, which is set up before it runs.
  async function pageOf(socketPath) {
    const socket = new WebSocket(`ws://127.0.0.1:${port}${socketPath}`)
    await new Promise((resolve, reject) => {
      socket.addEventListener('open', resolve)
      socket.addEventListener('error', () => reject(new Error(`${browser}: its inspector socket did not open`)))
    })
    open.push(socket)
    let sequence = 0
    let target = null
    let bootstrap = null
    const pending = new Map()
    const logs = []
    const targetWaiters = []
    const send = (method, params = {}, to = target) => new Promise((resolve, reject) => {
      const id = ++sequence
      pending.set(id, (data) => (data.error ? reject(new Error(`${method}: ${data.error.message}`)) : resolve(data.result)))
      socket.send(JSON.stringify({ id: ++sequence, method: 'Target.sendMessageToTarget',
        params: { targetId: to, message: JSON.stringify({ id, method, params }) } }))
    })
    const setup = async (to) => {
      await send('Runtime.enable', {}, to)
      await send('Page.enable', {}, to)
      await send('Console.enable', {}, to)
      if (bootstrap !== null) await send('Page.setBootstrapScript', { source: bootstrap }, to)
    }
    socket.addEventListener('message', (message) => {
      const outer = JSON.parse(message.data)
      if (outer.method === 'Target.targetCreated') {
        const info = outer.params.targetInfo
        if (info.type !== 'page') return
        if (target === null) { target = info.targetId; for (const waiter of targetWaiters.splice(0)) waiter() }
        else {
          setup(info.targetId).catch(() => {}).then(() => {
            if (info.isPaused) socket.send(JSON.stringify({ id: ++sequence, method: 'Target.resume', params: { targetId: info.targetId } }))
          })
        }
      }
      if (outer.method === 'Target.didCommitProvisionalTarget') target = outer.params.newTargetId
      if (outer.method !== 'Target.dispatchMessageFromTarget') return
      const data = JSON.parse(outer.params.message)
      if (data.id !== undefined && pending.has(data.id)) { pending.get(data.id)(data); pending.delete(data.id) }
      if (data.method === 'Console.messageAdded') {
        const entry = data.params.message
        logs.push(entry.source === 'console-api' ? `console.${entry.level === 'warning' ? 'warn' : entry.level}: ${entry.text}`
          : `log.${entry.level}: ${entry.text}`)
      }
    })
    if (target === null) await new Promise((resolve) => targetWaiters.push(resolve))
    await setup(target)
    // The inspector's evaluate does not wait for a promise: its value is
    // asked for after.
    const js = async (expression) => {
      const evaluated = await send('Runtime.evaluate', { expression })
      const thrown = (result) => new Error(`${expression}\n${result.result.description ?? result.result.value}`)
      if (evaluated.wasThrown) throw thrown(evaluated)
      const result = evaluated.result
      if (result.objectId === undefined) return result.value
      if (result.className === 'Promise') {
        const awaited = await send('Runtime.awaitPromise', { promiseObjectId: result.objectId, returnByValue: true })
        if (awaited.wasThrown) throw thrown(awaited)
        return awaited.result.value
      }
      const value = await send('Runtime.callFunctionOn',
        { objectId: result.objectId, functionDeclaration: 'function () { return this }', returnByValue: true })
      return value.result.value
    }
    return {
      js, logs,
      // WebKit does not say why a page was not restored.
      notRestored: [],
      preload: async (source) => { bootstrap = source; await send('Page.setBootstrapScript', { source }) },
      // The inspector has no command to navigate, to go back or to type:
      // the page's own are used.
      navigate: (url) => js(`void (location.href = ${JSON.stringify(url)})`),
      back: () => js('void history.back()'),
      type: (text) => js(`void document.execCommand('insertText', false, ${JSON.stringify(text)})`),
      closePage: () => js('void window.close()'),
    }
  }
  let first
  try { first = await pageOf(sockets[0]) } catch (error) { await stop(); throw error }
  let given = 1
  const newPage = async () => {
    if (given >= sockets.length) throw new Error(`webkit: launched with ${sockets.length} pages; ask for more with launch({ pages })`)
    return pageOf(sockets[given++])
  }
  const close = () => { for (const socket of open) socket.close(); return stop() }
  return { name: 'webkit', browser, profile, newPage, close, ...first }
}
