// The reader of server-sent events (src/wire.js, EventReader) given one
// stream of bytes cut at every place a network could cut it: whatever the
// chunks, the events are the ones the uncut text gives. With each of the
// three line endings the HTML standard reads (LF, CR LF, CR), and with a
// cut between a CR and its LF, where a reader that forgot the CR would see
// an empty line and end the event early.
//
//   node test/wire_test.js
import { EventReader, WireError, eventSizeMax } from '../src/wire.js'

let failed = 0
function check(name, actual, expected) {
  const same = JSON.stringify(actual) === JSON.stringify(expected)
  if (!same) failed++
  console.log(`${same ? 'pass' : 'FAIL'}  ${name}${same ? '' : `\n      expected ${JSON.stringify(expected)}\n      actual   ${JSON.stringify(actual)}`}`)
}

const lines = ['retry: 1500', '', ': a heartbeat', '', 'event: kissly', 'data: one', 'data:  two', 'data:', '', 'data: plain', '',
  'event: kissly', 'data: three', ':', 'data: four', '', '']
const expected = { events: [{ event: 'kissly', data: 'one\n two\n' }, { event: 'message', data: 'plain' }, { event: 'kissly', data: 'three\nfour' }], retry: 1500, partial: false }

function read(chunks) {
  const reader = new EventReader()
  const events = []
  for (const chunk of chunks) events.push(...reader.feed(chunk))
  return { events, retry: reader.retry, partial: reader.partial }
}

for (const [name, ending] of [['LF', '\n'], ['CR LF', '\r\n'], ['CR', '\r']]) {
  const text = lines.join(ending)
  check(`${name}: the text whole`, read([text]), expected)
  const wrong = []
  for (let i = 1; i < text.length; i++) {
    if (JSON.stringify(read([text.slice(0, i), text.slice(i)])) !== JSON.stringify(expected)) wrong.push(i)
  }
  check(`${name}: cut in two at each of its ${text.length - 1} places`, wrong, [])
  const wrongThree = []
  for (let i = 1; i < text.length; i++) for (let j = i + 1; j < text.length; j += 7) {
    if (JSON.stringify(read([text.slice(0, i), text.slice(i, j), text.slice(j)])) !== JSON.stringify(expected)) wrongThree.push([i, j])
  }
  check(`${name}: cut in three`, wrongThree, [])
  check(`${name}: a byte at a time`, read([...text]), expected)
}

check('an event cut before its blank line is not given, and the reader says a part was read',
  read(['event: kissly\ndata: half']), { events: [], retry: null, partial: true })
const over = (chunks) => { try { read(chunks); return 'read' } catch (error) { return error instanceof WireError ? 'WireError' : String(error) } }
check('an event over the size the engine reads is refused, in one line or many, whole or in pieces',
  [over(['data: ' + 'x'.repeat(eventSizeMax)]), over(Array.from({ length: 20 }, () => 'data: ' + 'x'.repeat(eventSizeMax / 16) + '\n')), over(Array.from({ length: 40 }, () => 'x'.repeat(eventSizeMax / 32)))],
  ['WireError', 'WireError', 'WireError'])
check('an event just under it is read', read(['data: ' + 'x'.repeat(eventSizeMax - 8) + '\n\n']).events.length, 1)
console.log(failed === 0 ? 'wire test: passed' : `wire test: ${failed} FAILED`)
process.exit(failed === 0 ? 0 : 1)
