// One page of a real project, in a real browser: headless Chromium over
// the DevTools protocol (chromium.js) against a project's own built
// server, with its real sidecar. Nothing here stands in for anything:
// the page is the build's rewrite of a handler's markup, the engine is
// the file the build joined and the server serves from its binary, and
// the call's answer is the server's.
//
//   node packages/client/test/project_page.js <base url>
//
// Run by `zig build test-project` (src/project_tests_client.zig), which
// builds the project, starts its server and gives its address. The page
// is that test's `/tally`: a signals script, a handler, two `{{ }}`, a
// call of a write action whose render sends markup and a signal, and
// three files of the project's `assets/` (a stylesheet, its font, an
// image).
// No browser: the run fails, naming where it looked.
import { launch } from './chromium.js'

if (process.argv.length !== 3) {
  console.error('usage: node packages/client/test/project_page.js <base url>')
  process.exit(2)
}
const base = process.argv[2]
const { browser, cdp, js, logs, close } = await launch()
console.log(`browser: ${browser}`)

const results = []
function check(name, actual, expected) {
  const pass = JSON.stringify(actual) === JSON.stringify(expected)
  results.push({ name, pass })
  console.log(`${pass ? 'pass' : 'FAIL'}  ${name}${pass ? '' : `\n      expected ${JSON.stringify(expected)}\n      actual   ${JSON.stringify(actual)}`}`)
}
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
async function until(expression, what, ms = 8000) {
  for (let t = 0; t < ms; t += 15) {
    try { if (await js(expression)) return } catch {}
    await sleep(15)
  }
  throw new Error(`timed out waiting for ${what}\n${logs.slice(-8).join('\n')}`)
}

// Before any script of the page: the policy's violations.
await cdp('Page.addScriptToEvaluateOnNewDocument', { source: `
  window.__violations = [];
  document.addEventListener('securitypolicyviolation', (e) => window.__violations.push({ directive: e.effectiveDirective, blocked: e.blockedURI, sample: e.sample }), true);
` })
const button = () => js(`document.getElementById('add').textContent`)
const last = () => js(`document.getElementById('last').textContent`)

try {
  await cdp('Page.navigate', { url: base + '/tally' })
  await until(`document.readyState === 'complete' && document.getElementById('add') !== null && !document.getElementById('add').textContent.includes('( so far')`, 'the page and its first fill')
  const src = await js(`document.querySelector('script[src^="/kissly-"]').getAttribute('src')`)
  check('the page names the engine\'s file by its digest', /^\/kissly-[0-9a-f]{32}\.js$/.test(src), true)
  check('the document carries its answer in one inert script', await js(`document.querySelectorAll('script[type="kissly-answer"]').length`), 1)
  // The project's own files, each answered with `Content-Security-Policy:
  // sandbox`: the policy of a file a page loads is the page's, not the
  // file's own, so a stylesheet, its font, an image and the engine's
  // script load as before.
  check('the stylesheet of assets/ is applied', await js(`getComputedStyle(document.getElementById('last')).color`), 'rgb(1, 2, 3)')
  check('the font the stylesheet names is fetched and loaded', await js(`document.fonts.load('16px Mark').then((faces) => faces.length === 1 && faces[0].status === 'loaded')`), true)
  check('the image of assets/ is shown', await js(`document.getElementById('mark').naturalWidth`), 16)
  const mark = await js(`document.getElementById('mark').getAttribute('src')`)
  check('the image is named by its digest', /^\/assets\/mark\.[0-9a-f]{32}\.svg$/.test(mark), true)
  const before = await button()
  const shown = /^Add \((\d+) so far, idle\)$/.exec(before)
  check('the bindings show the signals\' first values: the server\'s through `value`, and a literal', shown !== null, true)
  const total = shown === null ? 0 : Number(shown[1])
  check('before the call, the markup is the page\'s own', await last(), 'Nothing added yet.')

  await js(`document.getElementById('add').click()`)
  await until(`document.getElementById('add').textContent.includes('answered')`, 'the handler\'s code after its await')
  check('the click ran the handler, its call reached the server, and the answer\'s markup is on the page', await last(), 'Added pear.')
  check('the answer\'s signal is applied, and the call\'s promise resolved: the code after `await` ran', await button(), `Add (${total + 1} so far, answered)`)

  await js(`document.getElementById('add').click()`)
  await until(`document.getElementById('add').textContent.includes('${total + 2} so far, answered')`, 'a second call')
  check('a second call counts on', await button(), `Add (${total + 2} so far, answered)`)
  check('each answer\'s placement appended to the list, in its place', await js(`[...document.querySelectorAll('#log > li')].map((li) => li.textContent)`), ['pear', 'pear'])

  await cdp('Page.reload')
  await until(`document.readyState === 'complete' && document.getElementById('add') !== null && /\\d so far, idle/.test(document.getElementById('add').textContent)`, 'the page again')
  check('the page asked for again shows what the calls wrote', await button(), `Add (${total + 2} so far, idle)`)

  // A call over the project's limit (.tigerweb's body_max), many times
  // what a socket holds: the server answers while the browser still
  // sends, and the engine shows its notice.
  await js(`{ const sent = window.fetch; window.fetch = (url, options) => sent(url, { ...options, body: options.body + ' '.repeat(3000000) }) }`)
  await js(`document.getElementById('add').click()`)
  await until(`document.getElementById('kissly-failure')?.textContent`, 'the notice of a call that is too large')
  check('a call that is too large says so, and that nothing was changed', await js(`document.getElementById('kissly-failure').textContent`), 'What was sent is too large Nothing was changed. At most 8,192 bytes can be sent at once.')

  check('no policy violation: the page, the engine\'s file, the handler, the call and its answer', await js('window.__violations'), [])
  check('nothing in the console', logs.filter((line) => /error|EXCEPTION|violat/i.test(line)), [])

  // A form of the same size, sent as a navigation: the page that says so,
  // not the browser's own for a connection that was reset.
  await js(`{ const form = document.createElement('form'); form.method = 'post'; form.action = '/tally/add'; const text = document.createElement('textarea'); text.name = 'name'; text.value = 'a'.repeat(3000000); form.append(text); document.body.append(form); form.submit() }`)
  await until(`document.readyState === 'complete' && document.querySelector('h1') !== null`, 'the page of a form that is too large')
  check('a form that is too large is answered with the page that says so', await js(`document.querySelector('h1').textContent + ' ' + document.querySelector('p').textContent.slice(0, 20)`), 'What was sent is too large Nothing was changed.')

  // The same image opened as a document of its own: its script does not
  // run. (Checked last: the browser says so in its console.)
  await cdp('Page.navigate', { url: base + mark })
  await until(`document.readyState === 'complete' && document.documentElement.localName === 'svg'`, 'the image as a document')
  check('a file opened as a document runs no script', await js(`document.documentElement.getAttribute('data-ran')`), null)
} catch (error) {
  results.push({ name: 'the run', pass: false })
  console.log(`FAIL  the run stopped: ${error.stack ?? error}`)
}
await close()
const failed = results.filter((r) => !r.pass)
console.log(`${results.length} checks: ${results.length - failed.length} passed, ${failed.length} failed`)
process.exit(failed.length === 0 && results.length > 0 ? 0 : 1)
