// How the engine and the swap read the page: never through a property of
// the node itself. A form's controls shadow the form's own properties (a
// form holding `<input name="id">` answers `form.id` with the input, and
// one holding `<input name="getAttribute">` has no `getAttribute` to call),
// and a document's named elements shadow the document's (`<img
// name="body">` is `document.body`). Markup decides those names, the
// project's and a visitor's sanitised text alike, so no read of the page
// may depend on them. Each function here is the platform's own getter,
// setter or method, taken from the interface's prototype when this file
// loads and called on the node: what the markup names cannot reach it.
//
// The test run holds the engine's sources to it (test/browser_test.js,
// section L): no file of the engine reads, from anything but this module,
// a property that a form or a document has.
const bound = Function.prototype.call
const getter = (prototype, name) =>
  bound.bind(Object.getOwnPropertyDescriptor(prototype, name).get)
const setter = (prototype, name) =>
  bound.bind(Object.getOwnPropertyDescriptor(prototype, name).set)
const method = (prototype, name) => bound.bind(prototype[name])
const ofNode = Node.prototype
const ofElement = Element.prototype
const ofDocument = Document.prototype

// A node.
export const nodeType = getter(ofNode, 'nodeType')
export const nodeName = getter(ofNode, 'nodeName')
export const isConnected = getter(ofNode, 'isConnected')
export const parentNode = getter(ofNode, 'parentNode')
export const parentElement = getter(ofNode, 'parentElement')
export const firstChild = getter(ofNode, 'firstChild')
export const nextSibling = getter(ofNode, 'nextSibling')
export const childNodes = getter(ofNode, 'childNodes')
export const nodeValue = getter(ofNode, 'nodeValue')
export const nodeValueSet = setter(ofNode, 'nodeValue')
export const textContent = getter(ofNode, 'textContent')
export const textContentSet = setter(ofNode, 'textContent')
export const contains = method(ofNode, 'contains')
export const appendChild = method(ofNode, 'appendChild')
export const insertBefore = method(ofNode, 'insertBefore')
export const removeChild = method(ofNode, 'removeChild')
export const isEqualNode = method(ofNode, 'isEqualNode')
export const addEventListener = method(EventTarget.prototype, 'addEventListener')
export const dispatchEvent = method(EventTarget.prototype, 'dispatchEvent')

// An element.
export const tagName = getter(ofElement, 'tagName')
export const localName = getter(ofElement, 'localName')
export const namespaceURI = getter(ofElement, 'namespaceURI')
export const attributes = getter(ofElement, 'attributes')
export const firstElementChild = getter(ofElement, 'firstElementChild')
export const childElementCount = getter(ofElement, 'childElementCount')
export const innerHTML = getter(ofElement, 'innerHTML')
export const innerHTMLSet = setter(ofElement, 'innerHTML')
export const getAttribute = method(ofElement, 'getAttribute')
export const setAttribute = method(ofElement, 'setAttribute')
export const hasAttribute = method(ofElement, 'hasAttribute')
export const hasAttributes = method(ofElement, 'hasAttributes')
export const removeAttribute = method(ofElement, 'removeAttribute')
export const toggleAttribute = method(ofElement, 'toggleAttribute')
export const querySelector = method(ofElement, 'querySelector')
export const querySelectorAll = method(ofElement, 'querySelectorAll')
export const closest = method(ofElement, 'closest')
export const matches = method(ofElement, 'matches')
export const append = method(ofElement, 'append')
export const prepend = method(ofElement, 'prepend')
export const before = method(ofElement, 'before')
export const after = method(ofElement, 'after')
export const remove = method(ofElement, 'remove')
export const insertAdjacentElement = method(ofElement, 'insertAdjacentElement')
// Moving a node without resetting its state, where the browser has it.
export const moveBefore = 'moveBefore' in ofElement ? method(ofElement, 'moveBefore') : null
export const style = getter(HTMLElement.prototype, 'style')
// An element's id is its attribute's value, and '' with none.
export function id(element) {
  return getAttribute(element, 'id') ?? ''
}

// A document: the page's, or one an answer's markup was parsed into.
export const body = getter(ofDocument, 'body')
export const documentElement = getter(ofDocument, 'documentElement')
export const title = getter(ofDocument, 'title')
export const titleSet = setter(ofDocument, 'title')
export const readyState = getter(ofDocument, 'readyState')
export const getElementById = method(ofDocument, 'getElementById')
export const createElement = method(ofDocument, 'createElement')
export const createElementNS = method(ofDocument, 'createElementNS')
export const createTextNode = method(ofDocument, 'createTextNode')
export const createDocumentFragment = method(ofDocument, 'createDocumentFragment')
export const createTreeWalker = method(ofDocument, 'createTreeWalker')
export const importNode = method(ofDocument, 'importNode')
export const querySelectorAllOf = method(ofDocument, 'querySelectorAll')
// Under a document or an element.
export function querySelectorAllIn(root, selector) {
  return nodeType(root) === Node.DOCUMENT_NODE ?
    querySelectorAllOf(root, selector) : querySelectorAll(root, selector)
}
