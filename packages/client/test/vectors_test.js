// The server's answers against the engine's reader and the stand-in
// (docs/plans/client-travel.md, section 3), by the vectors the Zig server
// writes (packages/vectors/answer_vectors.json, from
// src/framework/kissly.zig): for each fixed answer, the bytes of its event,
// its answer script and its document, and the whole HTTP answers: a call's,
// a navigation's, a stream's opening and later event, its end, the
// refusal for room, and each of the framework's notices. The engine must
// read each back to its items; the stand-in must write the same bytes, its
// HTTP answers taken off a socket from the writers the stand-in serves
// with.
//
// This test reads only the JSON file; it writes nothing and runs no Zig.
// The Zig test in kissly.zig compares what the server writes with the
// committed file (and rewrites it only with TIGER_WEB_VECTORS_WRITE), so a
// drift on the server's side fails there, and one on the engine's or the
// stand-in's side fails here.
//
// The sum is the Zig server's checksum, taken from the vector: the engine
// reads it as an opaque name, and the stand-in's own (sumOf, SHA-256) is
// another 128-bit digest that only has to be stable.
import fs from 'node:fs'
import http from 'node:http'
import net from 'node:net'
import assert from 'node:assert/strict'
import { EventReader, answerRead, answerScriptRead, eventSizeMax } from '../src/wire.js'
import {
  eventOf, answerScriptOf, documentOf, targets, chunkOf, streamOpenOf, streamEndChunk, streamRefusalOf, noticeItems,
} from './stand_in/wire.js'
import { callSendWhole, documentSendWhole, streamRefusalSend } from './stand_in/server.js'

const vectors = JSON.parse(fs.readFileSync(new URL('../../vectors/answer_vectors.json', import.meta.url), 'utf8'))
// The one limit the engine writes itself is the server's.
const primitives = JSON.parse(fs.readFileSync(new URL('../../vectors/primitives.json', import.meta.url), 'utf8'))
assert.equal(eventSizeMax, primitives.constants.response_large_max, 'eventSizeMax is the server\'s response_large_max')
assert.equal(vectors.label, 'tiger_web.kissly.answers.v2')
assert.ok(vectors.answers.length >= 8)

const asLF = (text) => text.replace(/\r\n?/g, '\n')
let checks = 0
for (const answer of vectors.answers) {
  const stamp = `${vectors.build} ${answer.sum}`
  const where = (what) => `${answer.name}: ${what}`

  // The stand-in writes the bytes the server writes.
  assert.equal(eventOf(stamp, answer.items), answer.event, where('the stand-in\'s event'))
  // A list that places or removes has no document (protocol 23): the
  // server refuses a navigation's answer with one, and so does the stand-in.
  const documentless = answer.items.some((item) => targets(item.kind))
  assert.equal(answer.document === null, documentless, where('a document, unless it places'))
  if (documentless) {
    assert.throws(() => answerScriptOf(stamp, answer.live, answer.items), /places or removes nothing/, where('no script'))
  } else {
    assert.equal(answerScriptOf(stamp, answer.live, answer.items), answer.script, where('the stand-in\'s answer script'))
    assert.equal(documentOf(vectors.build, stamp, answer.live, answer.items), answer.document, where('the stand-in\'s document'))
  }

  // The engine reads the event back to the items: markup with CR LF and CR
  // as LF, every boundary kept. Fed whole, and a byte at a time.
  const want = answer.items.map((item) => ({ kind: item.kind, text: item.kind === 'html' || targets(item.kind) ? asLF(item.text) : item.text }))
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
  if (documentless) {
    assert.equal(streamOpenOf(answer.event), answer.stream_open, where('the stand-in\'s stream opening'))
    assert.equal(chunkOf(answer.event), answer.stream_event, where('the stand-in\'s stream event'))
    checks += 1
    continue
  }
  assert.ok(answer.document.endsWith(answer.script), where('the document ends with its script'))
  const text = answer.script.slice('<script type="kissly-answer">'.length, -'</script>'.length)
  const scriptRead = answerScriptRead(text)
  assert.deepEqual(scriptRead, {
    build: vectors.build, sum: answer.sum, live: answer.live, items: want.filter((item) => item.kind !== 'html'),
  }, where('the engine\'s reading of the script'))

  // A stream's opening (its headers and the first event, one chunk) and a
  // later event (one chunk), as the stand-in frames them.
  assert.equal(streamOpenOf(answer.event), answer.stream_open, where('the stand-in\'s stream opening'))
  assert.equal(chunkOf(answer.event), answer.stream_event, where('the stand-in\'s stream event'))
  checks += 1
}
assert.equal(streamEndChunk, vectors.stream_end, 'the stand-in\'s terminating chunk')
assert.equal(streamRefusalOf(vectors.stream_refusal_retry_ms), vectors.stream_refusal, 'the stand-in\'s refusal for room')

// The whole HTTP answers, as node writes them from the stand-in's writers:
// each request names what to answer, and the bytes are read off the socket
// to its close.
const answers = new Map()
const server = http.createServer((req, res) => {
  const answer = answers.get(req.url)
  if (answer.kind === 'call') callSendWhole(res, answer.event)
  else if (answer.kind === 'document') documentSendWhole(res, Buffer.from(answer.document))
  else streamRefusalSend(res, answer.retryMs)
})
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve))
function bytesOf(url, answer) {
  answers.set(url, answer)
  return new Promise((resolve, reject) => {
    const socket = net.connect(server.address().port, '127.0.0.1')
    const chunks = []
    socket.on('data', (chunk) => chunks.push(chunk))
    socket.on('error', reject)
    socket.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')))
    // One request, and the connection closed after it by the client too:
    // a document's answer keeps the connection open.
    socket.end(`GET ${url} HTTP/1.1\r\nHost: vectors\r\nConnection: keep-alive\r\n\r\n`)
  })
}
let http_checks = 0
for (const answer of vectors.answers) {
  const where = (what) => `${answer.name}: ${what}`
  assert.equal(await bytesOf(`/call/${encodeURIComponent(answer.name)}`, { kind: 'call', event: answer.event }), answer.call_response, where('the stand-in\'s call response'))
  http_checks += 1
  if (answer.document === null) { assert.equal(answer.document_response, null, where('no document response')); continue }
  assert.equal(await bytesOf(`/document/${encodeURIComponent(answer.name)}`, { kind: 'document', document: answer.document }), answer.document_response, where('the stand-in\'s document response'))
  http_checks += 1
}
assert.equal(await bytesOf('/refusal', { kind: 'refusal', retryMs: vectors.stream_refusal_retry_ms }), vectors.stream_refusal, 'the stand-in\'s refusal, written')
http_checks += 1
// The notices: the stand-in's element in an event under the vector's stamp
// (its sum is the Zig server's checksum), no cookie, no reference.
assert.equal(vectors.notices.length, 5)
for (const { notice, response } of vectors.notices) {
  const stamp = /\ndata: at ([0-9a-f]{32} [0-9a-f]{32})\n/.exec(response)[1]
  assert.equal(stamp.split(' ')[0], vectors.build, `${notice}: the server's build`)
  const event = eventOf(stamp, noticeItems(notice, null))
  assert.equal(await bytesOf(`/notice/${notice}`, { kind: 'call', event }), response, `${notice}: the stand-in's notice`)
  http_checks += 1
}
server.close()
console.log(`answer vectors: ${checks} answers, each event, script, document and stream framing agreed; ` +
  `${http_checks} whole HTTP answers (calls, documents, the refusal, ${vectors.notices.length} notices) agreed`)
