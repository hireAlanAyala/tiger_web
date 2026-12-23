// The server's answers against the engine's reader and the stand-in
// (docs/plans/client-travel.md, section 3), by the vectors the Zig server
// writes (packages/vectors/answer_vectors.json, from
// src/framework/kissly.zig): for each fixed answer, the bytes of its event,
// its answer script and its document. The engine must read each back to
// its items; the stand-in must write the same bytes. One side writes, both
// test: a drift on either side fails here.
//
// The sum is the Zig server's checksum, taken from the vector: the engine
// reads it as an opaque name, and the stand-in's own (sumOf, SHA-256) is
// another 128-bit digest that only has to be stable.
import fs from 'node:fs'
import assert from 'node:assert/strict'
import { EventReader, answerRead, answerScriptRead } from '../src/wire.js'
import { eventOf, answerScriptOf, documentOf } from './stand_in/wire.js'

const vectors = JSON.parse(fs.readFileSync(new URL('../../vectors/answer_vectors.json', import.meta.url), 'utf8'))
assert.equal(vectors.label, 'tiger_web.kissly.answers.v1')
assert.ok(vectors.answers.length >= 8)

const asLF = (text) => text.replace(/\r\n?/g, '\n')
let checks = 0
for (const answer of vectors.answers) {
  const stamp = `${vectors.build} ${answer.sum}`
  const where = (what) => `${answer.name}: ${what}`

  // The stand-in writes the bytes the server writes.
  assert.equal(eventOf(stamp, answer.items), answer.event, where('the stand-in\'s event'))
  assert.equal(answerScriptOf(stamp, answer.live, answer.items), answer.script, where('the stand-in\'s answer script'))
  assert.equal(documentOf(vectors.build, stamp, answer.live, answer.items), answer.document, where('the stand-in\'s document'))

  // The engine reads the event back to the items: markup with CR LF and CR
  // as LF, every boundary kept. Fed whole, and a byte at a time.
  const want = answer.items.map((item) => ({ kind: item.kind, text: item.kind === 'html' ? asLF(item.text) : item.text }))
  for (const chunks of [[answer.event], [...answer.event]]) {
    const reader = new EventReader()
    const events = chunks.flatMap((chunk) => reader.feed(chunk))
    assert.equal(events.length, 1, where('one event'))
    assert.equal(events[0].event, 'kissly', where('its name'))
    assert.equal(reader.partial, false, where('nothing left over'))
    const read = answerRead(events[0].data)
    assert.deepEqual(read, { build: vectors.build, sum: answer.sum, items: want }, where('the engine\'s reading of the event'))
  }

  // The answer script, as the browser hands the engine its text, and the
  // document ends with it.
  assert.ok(answer.document.endsWith(answer.script), where('the document ends with its script'))
  const text = answer.script.slice('<script type="kissly-answer">'.length, -'</script>'.length)
  const scriptRead = answerScriptRead(text)
  assert.deepEqual(scriptRead, {
    build: vectors.build, sum: answer.sum, live: answer.live, items: want.filter((item) => item.kind !== 'html'),
  }, where('the engine\'s reading of the script'))
  checks += 1
}
console.log(`answer vectors: ${checks} answers, each event, script and document agreed`)
