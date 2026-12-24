// The lint behind src/dom.js: in the engine's sources, a property that a
// form or a document has is read only through dom.js, or from one of the
// engine's own objects named here. A form's controls and a document's
// named elements shadow those properties (dom.js says how), so
// `element.id` anywhere in the engine is a read that markup can redirect;
// this finds it, and any new one. The names are the browser's own: every
// property on the prototype chains of a form and of a document, read in
// the browser the tests run in.
//
// It reads text, not a syntax tree: comments, strings and regular
// expressions are blanked, then every `receiver.property` is looked at. A
// receiver is the name before the dot; one that is not a name (a call's
// result, an index) is written `()`.

// The engine's own objects and the platform's that no markup can shadow,
// each with the properties read from it that a form or a document also
// has. A name here says: nothing called this in the engine's sources is
// ever a form, an element that could be one, or a document.
export const plain = {
  // src/dom.js is the one place the platform's accessors are taken.
  dom: '*', ofNode: '*', ofElement: '*', ofDocument: '*', prototype: '*',
  // Constructors and namespaces of the platform: none is a node.
  Object: '*', Function: '*', Node: '*',
  // Strings and arrays.
  list: ['length'], parts: ['length'], handlerPrefix: ['length'],
  // A decision's steps and an answer's items, in the order written.
  steps: ['length'], items: ['length'],
  // A signals script's text and the list parsed from it; the events kept
  // from before the first fill or from inside an answer's step.
  text: ['length'], sent: ['length'], kept: ['length'],
  // The elements a placement's selector matched, spread into an array.
  found: ['length'],
  // An attribute node, an event, a response, a URLSearchParams, a number.
  attribute: ['name'], event: ['target'], response: ['body'], query: ['toString'], b: ['toString'],
  // The engine's records: a binding and its part, a step of a decision, a
  // route of the build's table, a request's init, the NoReply being made.
  part: ['id'], binding: ['part', 'name'], step: ['target', 'action'], s: ['action'],
  route: ['method'], init: ['body'], this: ['name'],
}

// A module with no DOM in it at all names none of these: the arrival rules,
// the wire and the signals script are read by this instead.
const domGlobals = /\b(?:document|window|globalThis|self|Node|Element|Document|HTML[A-Za-z]*|DOMParser)\b/
export function pure(text) {
  const found = domGlobals.exec(code(text))
  return found === null ? null : found[0]
}

// The text with comments, strings, template text and regular expressions
// replaced by spaces, the code inside `${ }` kept.
export function code(text) {
  let out = ''
  const stack = [] // 'template' while inside a template's text, '{' inside its ${ }
  let i = 0
  const blank = (from, to) => { out += text.slice(from, to).replace(/[^\n]/g, ' ') }
  const lastCode = () => { const found = /[^\s]\s*$/.exec(out); return found === null ? '' : found[0][0] }
  const lastWord = () => { const found = /([A-Za-z_$][\w$]*)\s*$/.exec(out); return found === null ? '' : found[1] }
  while (i < text.length) {
    const c = text[i]
    const two = text.slice(i, i + 2)
    if (stack[stack.length - 1] === 'template') {
      let j = i
      while (j < text.length && text[j] !== '`' && text.slice(j, j + 2) !== '${') j += text[j] === '\\' ? 2 : 1
      blank(i, j)
      if (text[j] === '`') { out += ' '; stack.pop(); i = j + 1 } else { out += '  '; stack.push('{'); i = j + 2 }
      continue
    }
    if (two === '//') { let j = text.indexOf('\n', i); if (j < 0) j = text.length; blank(i, j); i = j; continue }
    if (two === '/*') { const j = text.indexOf('*/', i) + 2; blank(i, j); i = j; continue }
    if (c === '\'' || c === '"') {
      let j = i + 1
      while (text[j] !== c) j += text[j] === '\\' ? 2 : 1
      blank(i, j + 1); i = j + 1; continue
    }
    if (c === '`') { out += ' '; stack.push('template'); i++; continue }
    if (c === '{') { stack.push('block'); out += c; i++; continue }
    if (c === '}') {
      const top = stack.pop()
      out += top === '{' ? ' ' : c
      i++; continue
    }
    if (c === '/') {
      const before = lastCode()
      const regex = before === '' || '(,=:[!&|?{};'.includes(before) || ['return', 'typeof'].includes(lastWord())
      if (regex) {
        let j = i + 1
        let inClass = false
        while (text[j] !== '/' || inClass) {
          if (text[j] === '\\') j++
          else if (text[j] === '[') inClass = true
          else if (text[j] === ']') inClass = false
          j++
        }
        j++
        while (/[a-z]/.test(text[j])) j++
        blank(i, j); out = out.slice(0, -1) + '0'; i = j; continue
      }
    }
    out += c
    i++
  }
  return out
}

// -> [{ line, receiver, property }]: each read the lint refuses.
export function shadowed(text, names, allowed = plain) {
  const known = new Set(names)
  const found = []
  const stripped = code(text)
  const access = /([A-Za-z_$][\w$]*|[)\]])\s*\??\.\s*([A-Za-z_$][\w$]*)/g
  for (let match = access.exec(stripped); match !== null; match = access.exec(stripped)) {
    // `a.b.c`: look again from `b`, the receiver of `c`.
    access.lastIndex = match.index + match[0].length - match[2].length
    const receiver = /^[)\]]$/.test(match[1]) ? '()' : match[1]
    const property = match[2]
    if (!known.has(property)) continue
    const may = allowed[receiver]
    if (may === '*' || (Array.isArray(may) && may.includes(property))) continue
    found.push({ line: stripped.slice(0, match.index).split('\n').length, receiver, property })
  }
  return found
}
