// The first pages a developer meets, in a real browser: headless
// Chromium (chromium.js) against `tiger-web dev` with its real sidecar.
//
//   node packages/client/test/first_app_page.js starter <base url>
//   node packages/client/test/first_app_page.js first-app <base url>
//
// `starter` is what `tiger-web new` writes (templates/ts), on an empty
// database: its form, what it says of a name it refuses, and the item it
// adds, on this page and on a second one that is open. `first-app` is
// the app of docs/guide/your-first-app.md (examples/first-app), on the
// database the first run left: votes, and the list a page at a time
// (docs/guide/pagination.md).
//
// Run by `zig build test-project` (src/project_tests_first_app.zig). No
// browser: the run fails, naming where it looked.
import { launch } from './chromium.js'

const [which, base] = process.argv.slice(2)
if (process.argv.length !== 4 || !['starter', 'first-app'].includes(which)) {
  console.error('usage: node packages/client/test/first_app_page.js starter|first-app <base url>')
  process.exit(2)
}
const { browser, cdp, js, logs, newPage, close } = await launch()
console.log(`browser: ${browser}`)

const results = []
function check(name, actual, expected) {
  const pass = JSON.stringify(actual) === JSON.stringify(expected)
  results.push({ name, pass })
  const said = `\n      expected ${JSON.stringify(expected)}\n      actual   ${JSON.stringify(actual)}`
  console.log(`${pass ? 'pass' : 'FAIL'}  ${name}${pass ? '' : said}`)
}
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
// `check`, once the page shows it or the time is up.
async function shows(name, expression, expected, on = js) {
  let actual
  for (let t = 0; t < 8000; t += 25) {
    try { actual = await on(expression) } catch {}
    if (JSON.stringify(actual) === JSON.stringify(expected)) break
    await sleep(25)
  }
  check(name, actual, expected)
}

const message = `document.getElementById('message').textContent`
const rows = `[...document.querySelectorAll('#items > li')].map((li) => li.textContent.replace(/\\s+/g, ' ').trim())`
const typed = `document.getElementById('name').value`
async function add(name) {
  await js(`document.getElementById('name').focus()`)
  await cdp('Input.insertText', { text: name })
  await js(`document.querySelector('form button').click()`)
}
async function open(path) {
  await cdp('Page.navigate', { url: base + path })
  await shows(`${path} is loaded`, `location.pathname + ' ' + document.readyState`, `${path} complete`)
}

async function starter() {
  await open('/')
  check('it is empty, and says so', await js(`document.getElementById('empty').textContent`), 'No items yet.')
  const other = await newPage()
  await other.cdp('Page.navigate', { url: base + '/' })
  await shows('a second page is open', `document.getElementById('empty') !== null`, true, other.js)

  await add('')
  await shows('no name: it says what to do', message, 'Give the item a name.')
  await add('Apples')
  await shows('a name: it says so', message, 'Added Apples.')
  await shows('the item is on the page', rows, ['Apples'])
  check('the form is empty again', await js(typed), '')
  await shows('and on the second page, which asked for nothing', rows, ['Apples'], other.js)
  await add('x'.repeat(101))
  await shows('a name too long: it says the most', message, 'A name is at most 100 characters.')
  check('and keeps what was typed', (await js(typed)).length, 101)
}

async function firstApp() {
  const vote = (name) => js(`[...document.querySelectorAll('#items > li')]
    .find((li) => li.textContent.includes('${name}')).querySelector('button').click()`)
  await open('/')
  await add('Bread')
  await shows('the newest first, with no votes', rows, ['Bread: 0 Vote', 'Apples: 0 Vote'])
  await vote('Apples')
  await shows('a vote is said', message, 'You voted for Apples.')
  await shows('and counted, and the most votes come first', rows, ['Apples: 1 Vote', 'Bread: 0 Vote'])
  await vote('Apples')
  await shows('a second is refused, and said', message, 'You have already voted for Apples.')
  await shows('and not counted', rows, ['Apples: 1 Vote', 'Bread: 0 Vote'])

  // 41 items in all: two pages of 20 and one of 1.
  for (let n = 1; n <= 39; n += 1) {
    await add(`Item ${n}`)
    await shows(`item ${n} is added`, message, `Added Item ${n}.`)
  }
  const seen = []
  const names = `[...document.querySelectorAll('li')].map((li) => li.textContent)`
  const next = `document.getElementById('next')?.getAttribute('href') ?? null`
  let path = '/browse'
  const sizes = []
  while (path !== null && sizes.length < 4) {
    await cdp('Page.navigate', { url: base + path })
    await shows('the page asked for', `location.pathname + location.search + ' ' + document.readyState`, `${path} complete`)
    const found = await js(names)
    sizes.push(found.length)
    seen.push(...found)
    path = await js(next)
  }
  check('three pages, and no link past the last', sizes, [20, 20, 1])
  const expected = Array.from({ length: 39 }, (_, i) => `Item ${39 - i}`)
  check('every item once, newest first', seen, [...expected, 'Bread', 'Apples'])
}

try {
  if (which === 'starter') await starter()
  else await firstApp()
  check('nothing in the console', logs.filter((line) => /error|EXCEPTION|violat/i.test(line)), [])
} catch (error) {
  results.push({ name: 'the run', pass: false })
  console.log(`FAIL  the run stopped: ${error.stack ?? error}`)
}
await close()
const failed = results.filter((r) => !r.pass)
console.log(`${results.length} checks: ${results.length - failed.length} passed, ${failed.length} failed`)
process.exit(failed.length === 0 && results.length > 0 ? 0 : 1)
