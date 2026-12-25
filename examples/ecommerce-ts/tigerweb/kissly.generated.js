"use strict";
(() => {
// ./dom.js
const module0 = (() => {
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
const nodeType = getter(ofNode, 'nodeType')
const nodeName = getter(ofNode, 'nodeName')
const isConnected = getter(ofNode, 'isConnected')
const parentNode = getter(ofNode, 'parentNode')
const parentElement = getter(ofNode, 'parentElement')
const firstChild = getter(ofNode, 'firstChild')
const nextSibling = getter(ofNode, 'nextSibling')
const childNodes = getter(ofNode, 'childNodes')
const nodeValue = getter(ofNode, 'nodeValue')
const nodeValueSet = setter(ofNode, 'nodeValue')
const textContent = getter(ofNode, 'textContent')
const textContentSet = setter(ofNode, 'textContent')
const contains = method(ofNode, 'contains')
const appendChild = method(ofNode, 'appendChild')
const insertBefore = method(ofNode, 'insertBefore')
const removeChild = method(ofNode, 'removeChild')
const isEqualNode = method(ofNode, 'isEqualNode')
const addEventListener = method(EventTarget.prototype, 'addEventListener')
const dispatchEvent = method(EventTarget.prototype, 'dispatchEvent')

// An element.
const tagName = getter(ofElement, 'tagName')
const localName = getter(ofElement, 'localName')
const namespaceURI = getter(ofElement, 'namespaceURI')
const attributes = getter(ofElement, 'attributes')
const firstElementChild = getter(ofElement, 'firstElementChild')
const childElementCount = getter(ofElement, 'childElementCount')
const innerHTML = getter(ofElement, 'innerHTML')
const innerHTMLSet = setter(ofElement, 'innerHTML')
const getAttribute = method(ofElement, 'getAttribute')
const setAttribute = method(ofElement, 'setAttribute')
const hasAttribute = method(ofElement, 'hasAttribute')
const hasAttributes = method(ofElement, 'hasAttributes')
const removeAttribute = method(ofElement, 'removeAttribute')
const toggleAttribute = method(ofElement, 'toggleAttribute')
const querySelector = method(ofElement, 'querySelector')
const querySelectorAll = method(ofElement, 'querySelectorAll')
const closest = method(ofElement, 'closest')
const matches = method(ofElement, 'matches')
const append = method(ofElement, 'append')
const prepend = method(ofElement, 'prepend')
const before = method(ofElement, 'before')
const after = method(ofElement, 'after')
const remove = method(ofElement, 'remove')
const insertAdjacentElement = method(ofElement, 'insertAdjacentElement')
// Moving a node without resetting its state, where the browser has it.
const moveBefore = 'moveBefore' in ofElement ? method(ofElement, 'moveBefore') : null
const style = getter(HTMLElement.prototype, 'style')
// An element's id is its attribute's value, and '' with none.
function id(element) {
  return getAttribute(element, 'id') ?? ''
}

// A document: the page's, or one an answer's markup was parsed into.
const body = getter(ofDocument, 'body')
const documentElement = getter(ofDocument, 'documentElement')
const title = getter(ofDocument, 'title')
const titleSet = setter(ofDocument, 'title')
const readyState = getter(ofDocument, 'readyState')
const getElementById = method(ofDocument, 'getElementById')
const createElement = method(ofDocument, 'createElement')
const createElementNS = method(ofDocument, 'createElementNS')
const createTextNode = method(ofDocument, 'createTextNode')
const createDocumentFragment = method(ofDocument, 'createDocumentFragment')
const createTreeWalker = method(ofDocument, 'createTreeWalker')
const importNode = method(ofDocument, 'importNode')
const querySelectorAllOf = method(ofDocument, 'querySelectorAll')
// Under a document or an element.
function querySelectorAllIn(root, selector) {
  return nodeType(root) === Node.DOCUMENT_NODE ?
    querySelectorAllOf(root, selector) : querySelectorAll(root, selector)
}

return { nodeType, nodeName, isConnected, parentNode, parentElement, firstChild, nextSibling, childNodes, nodeValue, nodeValueSet, textContent, textContentSet, contains, appendChild, insertBefore, removeChild, isEqualNode, addEventListener, dispatchEvent, tagName, localName, namespaceURI, attributes, firstElementChild, childElementCount, innerHTML, innerHTMLSet, getAttribute, setAttribute, hasAttribute, hasAttributes, removeAttribute, toggleAttribute, querySelector, querySelectorAll, closest, matches, append, prepend, before, after, remove, insertAdjacentElement, moveBefore, style, id, body, documentElement, title, titleSet, readyState, getElementById, createElement, createElementNS, createTextNode, createDocumentFragment, createTreeWalker, importNode, querySelectorAllOf, querySelectorAllIn };
})();
// ./vendor/morph.js
const module1 = (() => {
// The swap: the morph of Datastar 1.0.5, copied (the owner: "as little
// changes as possible"). MIT, Copyright Star Federation: LICENSE.txt beside
// this file. Below the definitions that follow this header, the text is
// lines 291-826 of Datastar's patchElements.ts with its type
// annotations replaced by spaces (node's stripTypeScriptTypes, mode
// strip). The seven names those lines imported from the rest of Datastar
// are defined here with the values they have in 1.0.5 (engine/consts.ts,
// engine/csp.ts, utils/dom.ts, utils/text.ts); getElementId is copied from
// line 19 of the same file.
//
// One change runs through it, and no other: every read of a node, and
// every call of one of its methods, goes through ../dom.js, where the
// original wrote the property (`el.parentElement`, `el.getAttribute(...)`).
// The original guards `id` alone against a form's controls (getElementId,
// below); a control named `attributes`, `children` or `parentNode` shadows
// the form's property as well, and the swap then throws or walks into the
// control. Each line is still the original's line: a line that grew was
// not split, so a diff against Datastar's file shows the reads and nothing
// else. Left as written: the properties of a control that no form has
// (`value`, `type`, `checked`, `defaultValue`), read from an element only
// after it is known to be an input, a textarea or an option, and a
// template's `content`.
const dom = module0;
const DATASTAR_PROP_CHANGE_EVENT = 'datastar-prop-change'
const DATASTAR_SCOPE_CHILDREN_EVENT = 'datastar-scope-children'
const DOCUMENT = document
const HTMLInput = HTMLInputElement
// csp.ts returns the html through a Trusted Types policy when the page has
// one; no policy here, so its other branch.
const createHTML = (html        )      => html
const isHTMLOrSVG = (el      )          =>
  el instanceof HTMLElement ||
  el instanceof SVGElement ||
  el instanceof MathMLElement
// text.ts: ALIAS is a build-time option of Datastar's bundle, unset.
const aliasify = (name        ) => `data-${name}`

// Use a dedicate function because named form controls can shadow the form’s `id` property.
const getElementId = (el         )         => dom.id(el)

                     
                               
                                  
                            
                        
                                       
 
const morphOwnership = new WeakMap                               ()
const setMorphOwnership = (
  host         ,
  ownership                      ,
) => {
  if (ownership) morphOwnership.set(host, ownership)
  else morphOwnership.delete(host)
}
// Morphing is synchronous, so helpers can share one active context without
// passing it through every recursive call. A nested morph replaces the whole
// context, then restores the outer morph's maps and pantry in `finally`.
let ctx              

const hasOwnedAncestor = (
  node                      ,
  ownContentRoot                       ,
) => {
  for (
    let ancestor = dom.parentElement(node);
    ancestor;
    ancestor = dom.parentElement(ancestor)
  ) {
    if (ancestor === ownContentRoot) return false
    if (morphOwnership.get(ancestor)) return true
  }
  return false
}

const aliasedIgnoreMorph = aliasify('ignore-morph')
const aliasedIgnoreMorphAttr = `[${aliasedIgnoreMorph}]`
const morph = (
  oldElt                      ,
  newContent                            ,
  mode                    = 'outer',
  ownContent = false,
)       => {
  if (!ownContent) {
    const ownership = morphOwnership.get(oldElt           )
    if (ownership && mode === 'inner') return
    if (hasOwnedAncestor(oldElt)) return
  }
  if (
    (isHTMLOrSVG(oldElt) &&
      isHTMLOrSVG(newContent) &&
      dom.hasAttribute(oldElt, aliasedIgnoreMorph) &&
      dom.hasAttribute(newContent, aliasedIgnoreMorph)) ||
    (!ownContent && dom.parentElement(oldElt) && dom.closest(dom.parentElement(oldElt), aliasedIgnoreMorphAttr))
  ) {
    return
  }

  const normalizedElt = dom.createElement(DOCUMENT, 'div')
  dom.appendChild(normalizedElt, newContent)
  const outerCtx = ctx
  ctx = {
    idMap: new Map(),
    idElements: new Map(),
    persistentIds: new Set(),
    pantry: dom.createElement(DOCUMENT, 'div'),
    ownContentRoot: ownContent ? oldElt : undefined,
  }
  dom.setAttribute(ctx.pantry, 'hidden', '')
  dom.insertAdjacentElement(dom.body(DOCUMENT), 'afterend', ctx.pantry)

  try {
    const duplicateIds = new Set        ()

    // Computes the set of IDs that persist between the two contents excluding duplicates
    const oldIdElements = [...dom.querySelectorAll(oldElt, '[id]')].filter(
      (el) => !hasOwnedAncestor(el, ctx.ownContentRoot),
    )
    for (const elt of oldIdElements) {
      const id = getElementId(elt)
      if (ctx.idElements.has(id)) {
        duplicateIds.add(id)
      } else if (id) {
        ctx.idElements.set(id, elt)
      }
    }
    const oldId = oldElt instanceof Element ? getElementId(oldElt) : ''
    if (oldId) {
      if (ctx.idElements.has(oldId)) {
        duplicateIds.add(oldId)
      } else {
        ctx.idElements.set(oldId, oldElt           )
      }
    }

    const newIdElements = [...dom.querySelectorAll(normalizedElt, '[id]')].filter(
      (el) => !hasOwnedAncestor(el),
    )
    for (const elt of newIdElements) {
      const id = getElementId(elt)
      if (ctx.persistentIds.has(id)) {
        duplicateIds.add(id)
      } else if (ctx.idElements.has(id) && dom.tagName(ctx.idElements.get(id)) === dom.tagName(elt)) {
        ctx.persistentIds.add(id)
      }
    }

    for (const id of duplicateIds) {
      ctx.persistentIds.delete(id)
    }

    const parent = mode === 'outer' ? dom.parentElement(oldElt)  : oldElt
    populateIdMapWithTree(parent, oldIdElements)
    populateIdMapWithTree(normalizedElt, newIdElements)

    morphChildren(
      parent,
      normalizedElt,
      mode === 'outer' ? oldElt : null,
      dom.nextSibling(oldElt),
    )
  } finally {
    dom.remove(ctx.pantry)
    ctx = outerCtx
  }
}

// This is the core algorithm for matching up children.
// The idea is to use ID sets to try to match up nodes as faithfully as possible.
// We greedily match, which allows us to keep the algorithm fast,
// but by using ID sets, we are able to better match up with content deeper in the DOM.
const morphChildren = (
  oldParent                      , // the old content that we are merging the new content into
  newParent         , // the parent element of the new content
  insertionPoint              = null, // the point in the DOM we start morphing at (defaults to first child)
  endPoint              = null, // the point in the DOM we stop morphing at (defaults to after last child)
)       => {
  // normalize
  if (
    oldParent instanceof HTMLTemplateElement &&
    newParent instanceof HTMLTemplateElement
  ) {
    // we can pretend the DocumentElement is an Element
    oldParent = oldParent.content                      
    newParent = newParent.content                      
  }
  insertionPoint ??= dom.firstChild(oldParent)

  // run through all the new content
  for (const newChild of dom.childNodes(newParent)) {
    // once we reach the end of the old parent content skip to the end and insert the rest
    if (insertionPoint && insertionPoint !== endPoint) {
      const bestMatch = findBestMatch(newChild, insertionPoint, endPoint)
      if (bestMatch) {
        // if the node to morph is not at the insertion point then remove/move up to it
        if (bestMatch !== insertionPoint) {
          let cursor              = insertionPoint
          // Remove nodes between the start and end nodes
          while (cursor && cursor !== bestMatch) {
            const tempNode = cursor
            cursor = dom.nextSibling(cursor)
            removeNode(tempNode)
          }
        }
        morphNode(bestMatch, newChild)
        insertionPoint = dom.nextSibling(bestMatch)
        continue
      }
    }

    // if the matching node is elsewhere in the original content
    const newChildId = newChild instanceof Element ? getElementId(newChild) : ''
    if (ctx.persistentIds.has(newChildId)) {
      // move it and all its children here and morph, will always be found
      // Use the element retained by this morph so a nested morph cannot take
      // a node temporarily stored by another morph.
      const movedChild = ctx.idElements.get(newChildId) 

      // Removes an element from its ancestors' ID maps.
      // This is needed when an element is moved from the "future" via `moveBeforeId`.
      // Otherwise, its erstwhile ancestors could be mistakenly moved to the pantry rather than being deleted,
      // preventing their removal hooks from being called.
      let current = movedChild
      while ((current = dom.parentNode(current))) {
        const idSet = ctx.idMap.get(current)
        if (idSet) {
          idSet.delete(newChildId)
          if (!idSet.size) {
            ctx.idMap.delete(current)
          }
        }
      }

      moveBefore(oldParent, movedChild, insertionPoint)
      morphNode(movedChild, newChild)
      insertionPoint = dom.nextSibling(movedChild)
      continue
    }

    // This performs the action of inserting a new node while handling situations where the node contains
    // elements with persistent IDs and possible state info we can still preserve by moving in and then morphing
    if (ctx.idMap.has(newChild)) {
      // node has children with IDs with possible state so create a dummy elt of same type and apply full morph algorithm
      const namespaceURI = dom.namespaceURI(newChild)
      const tagName = dom.tagName(newChild)
      const newEmptyChild =
        namespaceURI && namespaceURI !== 'http://www.w3.org/1999/xhtml'
          ? dom.createElementNS(DOCUMENT, namespaceURI, tagName)
          : dom.createElement(DOCUMENT, tagName)
      dom.insertBefore(oldParent, newEmptyChild, insertionPoint)
      morphNode(newEmptyChild, newChild)
      insertionPoint = dom.nextSibling(newEmptyChild)
    } else {
      // optimization: no id state to preserve so we can just insert a clone of the newChild and its descendants
      const newClonedChild = dom.importNode(DOCUMENT, newChild, true) // importNode to not mutate newParent
      dom.insertBefore(oldParent, newClonedChild, insertionPoint)
      insertionPoint = dom.nextSibling(newClonedChild)
    }
  }

  // remove any remaining old nodes that didn't match up with new content
  while (insertionPoint && insertionPoint !== endPoint) {
    const tempNode = insertionPoint
    insertionPoint = dom.nextSibling(insertionPoint)
    removeNode(tempNode)
  }
}

// Scans forward from the startPoint to the endPoint looking for a match for the node.
// It looks for an id set match first, then a soft match.
// We abort soft matching if we find two future soft matches, to reduce churn.
const findBestMatch = (
  node      ,
  startPoint             ,
  endPoint             ,
)              => {
  let bestMatch                          = null
  let nextSibling = dom.nextSibling(node)
  let siblingSoftMatchCount = 0
  let displaceMatchCount = 0

  // Max ID matches we are willing to displace in our search
  const nodeMatchCount = ctx.idMap.get(node)?.size || 0

  let cursor = startPoint
  while (cursor && cursor !== endPoint) {
    // soft matching is a prerequisite for id set matching
    if (isSoftMatch(cursor, node)) {
      let isIdSetMatch = false
      const oldSet = ctx.idMap.get(cursor)
      const newSet = ctx.idMap.get(node)

      if (newSet && oldSet) {
        for (const id of oldSet) {
          // a potential match is an id in the new and old nodes that
          // has not already been merged into the DOM
          // But the newNode content we call this on has not been
          // merged yet and we don't allow duplicate IDs so it is simple
          if (newSet.has(id)) {
            isIdSetMatch = true
            break
          }
        }
      }

      if (isIdSetMatch) {
        return cursor // found an id set match, we're done!
      }

      // we haven’t yet saved a soft match fallback
      // the current soft match will hard match something else in the future, leave it
      if (!bestMatch && !ctx.idMap.has(cursor)) {
        // optimization: if node can't id set match, we can just return the soft match immediately
        if (!nodeMatchCount) {
          return cursor
        }
        // save this as the fallback if we get through the loop without finding a hard match
        bestMatch = cursor
      }
    }

    // check for IDs we may be displaced when matching
    displaceMatchCount += ctx.idMap.get(cursor)?.size || 0
    if (displaceMatchCount > nodeMatchCount) {
      // if we are going to displace more IDs than the node contains then
      // we do not have a good candidate for an ID match, so return
      break
    }

    if (bestMatch === null && nextSibling && isSoftMatch(cursor, nextSibling)) {
      // The next new node has a soft match with this node, so
      // increment the count of future soft matches
      siblingSoftMatchCount++
      nextSibling = dom.nextSibling(nextSibling)

      // If there are two future soft matches, block soft matching for this node to allow
      // future siblings to soft match. This is to reduce churn in the DOM when an element
      // is prepended.
      if (siblingSoftMatchCount >= 2) {
        bestMatch = undefined
      }
    }

    cursor = dom.nextSibling(cursor)
  }

  return bestMatch || null
}

// Non-element nodes have no `tagName`; only elements need an ID comparison.
const isSoftMatch = (oldNode      , newNode      )          =>
  dom.nodeType(oldNode) === dom.nodeType(newNode) &&
  (dom.nodeType(oldNode) !== 1 || dom.tagName(oldNode) === dom.tagName(newNode)) &&
  // If oldElt has an `id` with possible state and it doesn’t match newElt's ID then avoid morphing.
  // We'll still match an anonymous node with an IDed newElt, though, because if it got this far,
  // its not persistent, and new nodes can't have any hidden state.
  (dom.nodeType(oldNode) !== 1 ||
    !getElementId(oldNode           ) ||
    getElementId(oldNode           ) === getElementId(newNode           ))

// Gets rid of an unwanted DOM node; strategy depends on nature of its reuse:
// - Persistent nodes will be moved to the pantry for later reuse
// - Other nodes will have their hooks called, and then are removed
const removeNode = (node      )       => {
  // Don't morph the pantry out of existence when morphing the document root.
  if (node === ctx.pantry) {
    return
  }

  // are we going to id set match this later?
  ctx.idMap.has(node)
    ? // skip callbacks and move to pantry
      moveBefore(ctx.pantry, node, null)
    : // remove for realsies
      dom.parentNode(node) && dom.removeChild(dom.parentNode(node), node)
}

// Moves an element before another element within the same parent.
// Uses the proposed `moveBefore` API if available (and working), otherwise falls back to `insertBefore`.
// This is essentially a forward-compat wrapper.
const moveBefore = (parentNode      , node      , after             )       => {
  if (dom.moveBefore && parentNode instanceof Element) {
    const moveableParent = parentNode            
                                                          
     
    try {
      dom.moveBefore(moveableParent, node, after)
      return
    } catch {
      // moveBefore throws when the nodes do not share a root, such as when
      // morphing a detached subtree. Fall back to the traditional move.
    }
  }
  dom.insertBefore(parentNode, node, after)
}

const aliasedPreserveAttr = aliasify('preserve-attr')

// syncs the oldNode to the newNode, copying over all attributes and
// inner element state from the newNode to the oldNode
const morphNode = (
  oldNode      , // root node to merge content into
  newNode      , // new content to merge
)       => {
  const type = dom.nodeType(newNode)

  // if is an element type, sync the attributes from the
  // new node into the new node
  if (type === 1 /* element type */) {
    const oldElt = oldNode           
    const newElt = newNode           
    const ownership =
      oldElt === ctx.ownContentRoot ? false : morphOwnership.get(oldElt)
    if (ownership === true) return oldNode
    const shouldScopeChildren = dom.hasAttribute(oldElt, 'data-scope-children')
    const rocketHost = dom.hasAttribute(oldElt, 'data-rocket-host')
    if (
      dom.hasAttribute(oldElt, aliasedIgnoreMorph) &&
      dom.hasAttribute(newElt, aliasedIgnoreMorph)
    ) {
      return oldNode
    }

    // The following logic for handling inputs, textareas, and options is finnicky.
    // Only change with extreme caution and lots of testing!
    // --
    //  many bothans died to bring us this information:
    //  https://github.com/patrick-steele-idem/morphdom/blob/master/src/specialElHandlers.js
    //  https://github.com/choojs/nanomorph/blob/master/lib/morph.js#L113
    // --

    const preserveAttrs = (
      dom.getAttribute(newNode, aliasedPreserveAttr) ?? ''
    ).split(' ')

    const updateElementProp = (
      oldElt         ,
      newElt         ,
      name        ,
    )          => {
      const newEltHasAttr = dom.hasAttribute(newElt, name)
      if (
        dom.hasAttribute(oldElt, name) !== newEltHasAttr &&
        !preserveAttrs.includes(name)
      ) {
        // @ts-expect-error - setting dynamic property for native DOM properties
        oldElt[name] = newEltHasAttr
        return true
      }
      return false
    }

    let shouldDispatchPropChangeEvent = false
    if (
      oldElt instanceof HTMLInput &&
      newElt instanceof HTMLInput &&
      newElt.type !== 'file'
    ) {
      // Modify the value only if the new element’s value attribute is different from the old element’s value attribute
      const newValue = dom.getAttribute(newElt, 'value')
      if (
        dom.getAttribute(oldElt, 'value') !== newValue &&
        !preserveAttrs.includes('value')
      ) {
        oldElt.value = newValue ?? ''
        shouldDispatchPropChangeEvent = true
      }
      // Update checked and disabled properties
      shouldDispatchPropChangeEvent =
        updateElementProp(oldElt, newElt, 'checked') ||
        shouldDispatchPropChangeEvent
      updateElementProp(oldElt, newElt, 'disabled')
    } else if (
      oldElt instanceof HTMLTextAreaElement &&
      newElt instanceof HTMLTextAreaElement
    ) {
      // Modify the value only if the new element’s value is different from the old element’s default value
      const newValue = newElt.value
      if (oldElt.defaultValue !== newValue) {
        oldElt.value = newValue
        shouldDispatchPropChangeEvent = true
      }
    } else if (
      oldElt instanceof HTMLOptionElement &&
      newElt instanceof HTMLOptionElement
    ) {
      shouldDispatchPropChangeEvent =
        updateElementProp(oldElt, newElt, 'selected') ||
        shouldDispatchPropChangeEvent
    }

    for (const { name, value } of dom.attributes(newElt)) {
      if (
        dom.getAttribute(oldElt, name) !== value &&
        !preserveAttrs.includes(name)
      ) {
        dom.setAttribute(oldElt, name, value)
      }
    }

    // Create a static copy, so we can iterate forward safely as we remove attributes
    for (const { name } of Array.from(dom.attributes(oldElt))) {
      if (!dom.hasAttribute(newElt, name) && !preserveAttrs.includes(name)) {
        dom.removeAttribute(oldElt, name)
      }
    }

    if (shouldDispatchPropChangeEvent) {
      const dispatchElt =
        oldElt instanceof HTMLOptionElement ? dom.closest(oldElt, 'select') : oldElt
      dispatchElt && dom.dispatchEvent(dispatchElt, 
        new Event(DATASTAR_PROP_CHANGE_EVENT, { bubbles: true }),
      )
    }

    // Preserve the scope marker even if the incoming markup doesn't carry it.
    if (shouldScopeChildren && !dom.hasAttribute(oldElt, 'data-scope-children')) {
      dom.setAttribute(oldElt, 'data-scope-children', '')
    }

    if (rocketHost && !dom.hasAttribute(oldElt, 'data-rocket-host')) {
      dom.setAttribute(oldElt, 'data-rocket-host', '')
    }
    if (ownership === 'children') return oldNode

    if (
      oldElt instanceof HTMLTemplateElement &&
      newElt instanceof HTMLTemplateElement
    ) {
      dom.innerHTMLSet(oldElt, createHTML(dom.innerHTML(newElt)))
    } else if (!dom.isEqualNode(oldElt, newElt)) {
      morphChildren(oldElt, newElt)
    }

    if (shouldScopeChildren) {
      dom.dispatchEvent(oldElt, 
        new CustomEvent(DATASTAR_SCOPE_CHILDREN_EVENT, { bubbles: false }),
      )
    }
  }

  if (type === 8 /* comment */ || type === 3 /* text */) {
    if (dom.nodeValue(oldNode) !== dom.nodeValue(newNode)) {
      dom.nodeValueSet(oldNode, dom.nodeValue(newNode))
    }
  }

  return oldNode
}

// A bottom-up algorithm that populates a map of Element -> IdSet.
// The ID set for a given element is the set of all IDs contained within its subtree.
// As an optimization, we filter these IDs through the given list of persistent IDs,
// because we don't need to bother considering IDed elements that won't be in the new content.
const populateIdMapWithTree = (
  root                             ,
  elements                   ,
)       => {
  for (const elt of elements) {
    const id = getElementId(elt)
    if (ctx.persistentIds.has(id)) {
      let current                 = elt
      // walk up the parent hierarchy of that element, adding the ID of element to the parent's ID set
      while (current && current !== root) {
        let idSet = ctx.idMap.get(current)
        // if the ID set doesn’t exist, create it and insert it in the map
        if (!idSet) {
          idSet = new Set()
          ctx.idMap.set(current, idSet)
        }
        idSet.add(id)
        current = dom.parentElement(current)
      }
    }
  }
}

return { setMorphOwnership, morph };
})();
// ./wire.js
const module2 = (() => {
// What the engine reads off the wire (docs/plans/client-travel.md, section
// 3): server-sent events, the `kissly` event's lines, and the answer script
// a document ends with. No DOM.
//
// A call's answer and a live event, one event:
//   event: kissly
//   data: at <build> <sum>
//   data: html <the first line of an item of markup>
//   data: + <its next line>
//   data: js {"code":"...","values":{...}}
//   data: signals {...}
//   data: append <selector>      (prepend, before, after alike)
//   data: + <the first line of its markup>
//   data: remove <selector>
//   <blank line>
// A document's answer script, appended after the document:
//   <script type="kissly-answer">
//   at <build> <sum>[ live]
//   js {...}
//   signals {...}
//   </script>
// An empty line of markup is `html` or `+` with nothing after it, with or
// without the space: both read the same. A placement's item reads as its
// selector, a line feed and its markup, as the server's list holds it; a
// document's answer script holds none (protocol 23).

class WireError extends Error {}

// What bounds the text of one event the reader holds: the largest buffer
// the server writes an answer from (a call's, borrowed, 131,072 bytes;
// section 4). A character is at least one byte, so an answer the server
// sent always fits; an event past it is no answer, and the response
// carrying it is read no further. The engine is one file with no build
// of the server's beside it, so the number is written here, and held to
// the server's (`response_large_max` in packages/vectors/primitives.json,
// which the Zig server writes) by test/vectors_test.js.
const eventSizeMax = 131072

// Server-sent events as the HTML standard reads them: a line ends at CR LF,
// LF or CR; a line that begins with `:` is a comment (a heartbeat);
// `field: value`, one space after the colon taken off; an event is
// dispatched at a blank line.
class EventReader {
  constructor() {
    this.buffer = ''
    this.data = []
    this.size = 0
    this.event = ''
    this.hasData = false
    this.retry = null
    this.pendingCR = false
  }

  // The events this chunk completes: [{ event, data }].
  feed(chunk) {
    const out = []
    let text = this.buffer + chunk
    if (this.pendingCR && text.charCodeAt(0) === 10) text = text.slice(1)
    this.pendingCR = false
    let start = 0
    for (let i = 0; i < text.length; i++) {
      const code = text.charCodeAt(i)
      if (code !== 10 && code !== 13) continue
      this.line(text.slice(start, i), out)
      if (code === 13) {
        if (i + 1 === text.length) this.pendingCR = true
        else if (text.charCodeAt(i + 1) === 10) i++
      }
      start = i + 1
    }
    this.buffer = text.slice(start)
    if (this.size + this.buffer.length > eventSizeMax) {
      throw new WireError(`an event of more than ${eventSizeMax} characters`)
    }
    return out
  }

  line(line, out) {
    if (line === '') {
      if (this.hasData) out.push({ event: this.event || 'message', data: this.data.join('\n') })
      this.data = []
      this.size = 0
      this.event = ''
      this.hasData = false
      return
    }
    if (line.charCodeAt(0) === 58) return
    const colon = line.indexOf(':')
    const field = colon < 0 ? line : line.slice(0, colon)
    let value = colon < 0 ? '' : line.slice(colon + 1)
    if (value.charCodeAt(0) === 32) value = value.slice(1)
    if (field === 'event') this.event = value
    if (field === 'retry' && /^\d{1,9}$/.test(value)) this.retry = Number(value)
    if (field === 'data') {
      this.size += value.length + 1
      if (this.size > eventSizeMax)
        throw new WireError(`an event of more than ${eventSizeMax} characters`)
      this.data.push(value)
      this.hasData = true
    }
  }

  // Part of an event was read and the event did not end (a cut response).
  get partial() {
    return this.buffer !== '' || this.hasData
  }
}

const stampLine = /^at ([0-9a-f]{32}) ([0-9a-f]{32})$/
const scriptStampLine = /^at ([0-9a-f]{32}) ([0-9a-f]{32})( live)?$/

// The data of a `kissly` event -> { build, sum, items: [{ kind, text }] }.
function answerRead(data) {
  const lines = data.split('\n')
  const stamp = stampLine.exec(lines[0])
  if (stamp === null) throw new WireError('an answer begins with its stamp: ' + excerpt(lines[0]))
  const items = []
  for (let i = 1; i < lines.length; i++) {
    const line = lines[i]
    if (line === '+' || line.startsWith('+ ')) {
      const last = items[items.length - 1]
      if (last === undefined || !(last.kind === 'html' || placements.includes(last.kind)))
        throw new WireError('a line of markup with no item above it')
      last.text += '\n' + line.slice(2)
    } else if (line === 'html' || line.startsWith('html ')) {
      items.push({ kind: 'html', text: line.slice(5) })
    } else if (targetKind(line) !== null) {
      const kind = targetKind(line)
      items.push({ kind, text: line.slice(kind.length + 1) })
    } else {
      items.push(effectRead(line))
    }
  }
  return { build: stamp[1], sum: stamp[2], items }
}

// The text of a document's answer script -> { build, sum, live, items }.
function answerScriptRead(text) {
  const lines = text.split('\n').filter((line) => line !== '')
  const stamp = scriptStampLine.exec(lines.length === 0 ? '' : lines[0])
  if (stamp === null)
    throw new WireError('an answer script begins with its stamp: ' + excerpt(lines[0] ?? ''))
  return { build: stamp[1], sum: stamp[2], live: stamp[3] !== undefined,
    items: lines.slice(1).map(effectRead) }
}

// The kinds that name an element by a selector, its kind and selector one
// line: the placements, whose markup follows on `+` lines, and a removal.
const placements = ['append', 'prepend', 'before', 'after']
function targetKind(line) {
  for (const kind of [...placements, 'remove']) if (line.startsWith(kind + ' ')) return kind
  return null
}

function effectRead(line) {
  if (line.startsWith('js ')) return { kind: 'js', text: line.slice(3) }
  if (line.startsWith('signals ')) return { kind: 'signals', text: line.slice(8) }
  throw new WireError('a line of no kind: ' + excerpt(line))
}

function excerpt(text) {
  return JSON.stringify(text.slice(0, 80))
}

return { WireError, eventSizeMax, EventReader, answerRead, answerScriptRead };
})();
// ./arrival.js
const module3 = (() => {
// The engine's arrival rules (docs/plans/client-travel.md, section 7) as
// one pure function: `arrive(state, facts)` takes the engine's bookkeeping
// and the facts of one answer and returns what to do with the answer and
// the bookkeeping after it. No DOM, no clock, no randomness: the engine
// (engine.js) reads the facts off the page, calls it, and does what the
// decision says; the model test (test/model_test.js) drives it with
// random orders of arrival and checks the rules as properties.
//
// The rules:
//   1. A stream's events are applied in the order they arrive: an event of
//      a stream instance that was replaced or closed is ignored.
//   2. What a stream draws, nothing else touches: markup for an element a
//      stream drew, for one inside it, or for one that holds it, is not
//      applied unless it comes from that stream. Another stream's markup
//      too: of two live actions, one drawing inside the other's
//      element, the first to draw keeps it and the other draws nothing.
//   3. Of two calls of one read action, an answer to the earlier is
//      ignored whole once a later one's has been applied.
//   4. Every other answer is applied whole, when it arrives.
// A placement or a removal (`page.html(markup, { append: selector })` and
// its kin, `page.remove(selector)`) names its element by a selector, which
// the engine reads at its turn; rule 2 holds for it then
// (`placementAction`).
// Within an answer: its pieces in the list's order, the order the render
// wrote them in, each top-level element of a markup piece by its own check
// and each signals and js piece in its turn. Before
// all of it, an answer of another build applies its notice alone, and a
// stream's event whose sum is the last that stream's key applied repeats
// nothing (section 5). A sum is remembered only for what the page shows:
// an event any of whose markup was not applied leaves no sum, so the same
// render sent again (the stream's next opening) is applied again, not
// taken for shown. That skip is the design's for an instance's first event
// (the document's own sum after a navigation, the last shown after a
// reopening or a live call); a later event of one instance repeating the
// last is one a server does not send (it sends no unchanged re-render), so
// it is the one skip development reports.
//
// The state:
//   build         the build of the document the engine loaded with
//   outOfDate     an answer of another build arrived: no stream opens again
//   streams       key -> { instance, lastSum, open, heard }. lastSum: the
//                 sum of the key's last event if all its markup was applied,
//                 else null. heard: an event of this instance has arrived
//                 while it was current. A key is a live
//                 action's name: the server keys a stream by (visitor,
//                 page, action), and a document has one visitor and page.
//   owner         element id -> the key of the stream that drew it. Ids, not
//                 nodes: an id survives the swap, which may replace a node.
//   documentOwner the key of the stream whose events are whole documents,
//                 or null
//   readApplied   read action -> the highest order of its calls whose
//                 answer was applied (rule 3)
//
// The facts of one answer:
//   build, sum    its stamp
//   call          { op, order, read } when it answers a call (a call of a
//                 live action is answered by its stream's first event),
//                 else null
//   stream        { key, instance } for a stream's event, else null
//   items         the answer's list, in order: { kind } for a js, signals,
//                 placement or removal item, or { kind: 'html', targets } with one target
//                 per top-level element of its markup:
//                   { kind: 'document', holds }
//                   { kind: 'element', id, onPage, owner, holds }
//                 id: null for an element with no id. onPage: an element of
//                 that id is on the page, or an earlier item of this answer
//                 brings one. owner: the key that drew the element or one of
//                 its ancestors, else null. holds: the keys that drew
//                 elements inside the element on the page (for a document,
//                 inside <body>).
//
// The decision:
//   apply        false: the answer is ignored whole, nothing of it applied
//   reason       why, in words (development reports it; tests read it)
//   steps        what to do, in the list's order: { item, target, action }
//                for each target of an html item ('apply', 'skip-no-id',
//                'skip-missing', 'skip-drawn', 'skip-nested' (a stream's
//                markup where another stream drew), 'skip-out-of-date'), and
//                { item, action: 'run' } for every other item, in its place
//                among them
//   resolve      the call's promise resolves: every answer the engine
//                finished with, an ignored one too, but an event of a
//                replaced stream (its call was resolved when it was replaced)
//   stopStreams  close every stream and open none again
//   report       an ignored answer development says: one the rules do not
//                expect. Rules 1 and 3 and an instance's first event that
//                repeats the last are the design's ordinary course (races
//                of arrival, a navigation, a reopening) and are not said;
//                the record keeps every decision with its reason.

const failureId = 'kissly-failure'

function initial(build) {
  assert(typeof build === 'string')
  return { build, outOfDate: false, streams: {}, owner: {}, documentOwner: null, readApplied: {} }
}

// A stream is opened (a document stamped live, a call of a live action,
// a reopening): a new instance, whose start makes every older one's events
// ignored. A live document's stream starts with the document's sum, so its
// first event repeats nothing, and draws the body from the load.
function opened(state, key, { sum = null, ownsDocument = false } = {}) {
  assert(typeof key === 'string' && key !== '')
  if (ownsDocument) assert(sum !== null)
  const next = copy(state)
  const previous = next.streams[key]
  const instance = previous ? previous.instance + 1 : 1
  const lastSum = sum !== null ? sum : previous ? previous.lastSum : null
  next.streams[key] = { instance, lastSum, open: true, heard: false }
  if (ownsDocument) next.documentOwner = key
  return { state: next, instance }
}

// A stream ended (the server ended it, it was cut, the page went into the
// back/forward cache): its instance's events no longer count. What it drew
// stays its own: the next instance of its key draws it again.
function closed(state, key) {
  assert(Object.hasOwn(state.streams, key))
  const next = copy(state)
  next.streams[key].open = false
  return next
}

// The facts of one top-level element of an answer's markup, read off the
// page: of the element with the id `id` (null or '': it has none), or of a
// whole document (`id` null and `whole`). The engine and the model test
// read them with this one function, each through its own `page`:
//   byId(id)          the element of that id on the page, or null
//   id(element)       its id, '' for none
//   parent(element)   its parent element, null above the root
//   contains(a, b)    whether b is a or inside it
//   isBody(element)   whether it is the page's <body>
// `brought`: the ids an earlier item of the same answer brings.
function targetFacts(state, page, id, brought) {
  if (id === null) return { kind: 'document', holds: heldBy(state, page, null) }
  if (id === '') return { kind: 'element', id: null, onPage: false, owner: null, holds: [] }
  const element = page.byId(id)
  if (element === null)
    return { kind: 'element', id, onPage: brought.has(id), owner: null, holds: [] }
  return { kind: 'element', id, onPage: true, owner: ownerOf(state, page, element),
    holds: heldBy(state, page, element) }
}

// The key of the stream that drew `element` or one of its ancestors.
function ownerOf(state, page, element) {
  for (let e = element; e !== null; e = page.parent(e)) {
    if (page.isBody(e)) return state.documentOwner
    const id = page.id(e)
    if (id !== '' && Object.hasOwn(state.owner, id)) return state.owner[id]
  }
  return null
}

// The keys of the streams that drew elements inside `element` (null: on the
// page at all).
function heldBy(state, page, element) {
  const keys = []
  for (const [id, key] of Object.entries(state.owner)) {
    const drawn = page.byId(id)
    if (drawn === null || drawn === element) continue
    if (element === null || page.contains(element, drawn)) keys.push(key)
  }
  return keys
}

// Whether the stream of `key` is open: its current instance's events count.
function isOpen(state, key) {
  return state.streams[key].open
}

function arrive(state, facts) {
  assert(facts.call === null || (facts.call.order > 0 && typeof facts.call.read === 'boolean'))
  assert(facts.stream === null || facts.stream.instance > 0)
  const next = copy(state)

  if (facts.build !== next.build) {
    next.outOfDate = true
    for (const key of Object.keys(next.streams)) next.streams[key].open = false
    const steps = markupSteps(facts, (target) =>
      target.kind === 'element' && target.id === failureId && target.onPage ? 'apply' :
        'skip-out-of-date')
    return decided(next, true, 'an answer of another build: its notice alone', steps, true, true)
  }

  const key = facts.stream === null ? null : facts.stream.key
  if (key !== null) {
    const stream = next.streams[key]
    const current = !next.outOfDate && stream !== undefined && stream.open &&
      stream.instance === facts.stream.instance
    if (!current) return decided(next, false, 'rule 1: an event of a replaced or closed stream',
      [], false, false)
  }
  // Whether this event is its instance's first: what it repeats is then
  // the page as it was loaded, reopened or called for (section 5).
  const first = key !== null && !next.streams[key].heard
  if (key !== null) next.streams[key].heard = true

  if (facts.call !== null && facts.call.read) {
    const applied = next.readApplied[facts.call.op]
    if (applied !== undefined && applied > facts.call.order) {
      return decided(next, false, 'rule 3: a later call of this read action was applied', [],
        true, false)
    }
  }

  const steps = markupSteps(facts, (target) => targetAction(next, target, key))
  if (key !== null) claim(next, facts, steps, key)
  if (facts.call !== null && facts.call.read) next.readApplied[facts.call.op] = facts.call.order

  if (key !== null && next.streams[key].lastSum === facts.sum) {
    if (first) return decided(next, false, sameSumFirst, [], true, false)
    return decided(next, false, sameSumLater, [], true, false, true)
  }
  if (key !== null)
    next.streams[key].lastSum = steps.every((step) => step.action === 'apply') ? facts.sum : null
  return decided(next, true, 'applied', inOrder(facts, steps), true, false)
}

// The markup steps with a run step for each other item, in the
// list's order: the order the render wrote them in is the order they are
// applied in (docs/internal/decision-render-writes-to-page.md).
function inOrder(facts, markup) {
  const steps = []
  let next = 0
  facts.items.forEach((item, index) => {
    if (item.kind !== 'html') { steps.push({ item: index, action: 'run' }); return }
    for (; next < markup.length && markup[next].item === index; next++) steps.push(markup[next])
  })
  assert(next === markup.length)
  return steps
}

// An answer whose application stopped at a piece that failed (engine.js,
// `received`): the pieces after it were not applied, so the page does not
// show its stream's render, and the same render sent again is applied
// again, not taken for shown (as for markup not applied, above).
function unshown(state, key) {
  assert(Object.hasOwn(state.streams, key))
  const next = copy(state)
  next.streams[key].lastSum = null
  return next
}

// The check of one top-level element (section 7, step 2, and rule 2).
function targetAction(state, target, key) {
  const drawnByOther = (owner) => owner !== null && owner !== key
  if (target.kind === 'element' && target.id === null) return 'skip-no-id'
  if (target.kind === 'element' && !target.onPage) return 'skip-missing'
  // The failure notice's element is the engine's, kept outside every
  // stream's drawing (section 3).
  if (target.kind === 'element' && target.id === failureId) return 'apply'
  const owner = target.kind === 'document' ? state.documentOwner : target.owner
  if (drawnByOther(owner) || target.holds.some(drawnByOther))
    return key === null ? 'skip-drawn' : 'skip-nested'
  return 'apply'
}

// The check of a placement or a removal at its turn (rule 2), on the one
// element its selector named then: what it changes is inside `element`
// (append, prepend, remove) or beside it, in its parent (before, after).
// What a stream drew, or holds inside what is removed, is changed only by
// that stream. 'apply', 'skip-drawn' (a call's), or 'skip-nested' (another
// stream's). What a stream places is not claimed for it: its next event
// draws its part again whole.
function placementAction(state, page, element, kind, key) {
  assert(['append', 'prepend', 'before', 'after', 'remove'].includes(kind))
  const drawnByOther = (owner) => owner !== null && owner !== key
  const changed = kind === 'before' || kind === 'after' ? page.parent(element) : element
  const owner = changed === null ? null : ownerOf(state, page, changed)
  const held = kind === 'remove' ? heldBy(state, page, element) : []
  if (drawnByOther(owner) || held.some(drawnByOther)) return key === null ? 'skip-drawn' : 'skip-nested'
  return 'apply'
}

function markupSteps(facts, actionOf) {
  const steps = []
  facts.items.forEach((item, index) => {
    if (item.kind !== 'html') return
    item.targets.forEach((target, t) =>
      steps.push({ item: index, target: t, action: actionOf(target) }))
  })
  return steps
}

// What a stream's event puts in place becomes the stream's own, from an
// event that repeats the last too: it is what the page shows.
function claim(state, facts, steps, key) {
  for (const step of steps) {
    if (step.action !== 'apply') continue
    const target = facts.items[step.item].targets[step.target]
    if (target.kind === 'document') state.documentOwner = key
    else if (target.id !== failureId) state.owner[target.id] = key
  }
}

// The two skips by sum, by whether the event is its instance's first.
const sameSumFirst = 'the same sum as the last event of this stream'
const sameSumLater =
  'the same sum as the previous event of this stream instance (a server sends no unchanged ' +
  're-render)'

function decided(state, apply, reason, steps, resolve, stopStreams, report = false) {
  if (!apply) assert(steps.length === 0)
  if (apply) assert(!report)
  return { state, decision: { apply, reason, steps, resolve, stopStreams, report } }
}

function copy(state) {
  const streams = {}
  for (const [key, stream] of Object.entries(state.streams)) streams[key] = { ...stream }
  return {
    build: state.build,
    outOfDate: state.outOfDate,
    streams,
    owner: { ...state.owner },
    documentOwner: state.documentOwner,
    readApplied: { ...state.readApplied },
  }
}

function assert(ok) {
  if (!ok) throw new Error('kissly: arrival: an assertion failed')
}

return { failureId, initial, opened, closed, targetFacts, isOpen, arrive, unshown, placementAction, sameSumFirst, sameSumLater };
})();
// ./project.generated.js
const module4 = (() => {
// Generated by `tiger-web build` from the project's handlers: each client
// piece's id and its compiled function (docs/plans/client-travel.md).
const development = false
const routes = {
  add_collection_member: {"method":"POST","path":"/collections/:id/members","params":[],"live":false,"read":false},
  cancel_order: {"method":"POST","path":"/orders/:id/cancel","params":[],"live":false,"read":false},
  complete_order: {"method":"POST","path":"/orders/:id/complete","params":[],"live":false,"read":false},
  create_collection: {"method":"POST","path":"/collections","params":[],"live":false,"read":false},
  create_order: {"method":"POST","path":"/orders","params":[],"live":false,"read":false},
  create_product: {"method":"POST","path":"/products","params":[],"live":false,"read":false},
  delete_collection: {"method":"DELETE","path":"/collections/:id","params":[],"live":false,"read":false},
  delete_product: {"method":"DELETE","path":"/products/:id","params":[],"live":false,"read":false},
  get_collection: {"method":"GET","path":"/collections/:id","params":[],"live":false,"read":true},
  get_order: {"method":"GET","path":"/orders/:id","params":[],"live":true,"read":true},
  get_product: {"method":"GET","path":"/products/:id","params":[],"live":false,"read":true},
  get_product_inventory: {"method":"GET","path":"/products/:id/inventory","params":[],"live":false,"read":true},
  list_collections: {"method":"GET","path":"/collections","params":[],"live":false,"read":true},
  list_orders: {"method":"GET","path":"/orders","params":[],"live":false,"read":true},
  list_products: {"method":"GET","path":"/products","params":["q"],"live":false,"read":true},
  logout: {"method":"POST","path":"/logout","params":[],"live":false,"read":true},
  logout_everywhere: {"method":"POST","path":"/logout/everywhere","params":[],"live":false,"read":false},
  page_load_dashboard: {"method":"GET","path":"/","params":[],"live":false,"read":true},
  page_load_login: {"method":"GET","path":"/login","params":[],"live":false,"read":true},
  remove_collection_member: {"method":"DELETE","path":"/collections/:id/members/:sub_id","params":[],"live":false,"read":false},
  request_login_code: {"method":"POST","path":"/login/request","params":[],"live":false,"read":false},
  retry_payment: {"method":"POST","path":"/orders/:id/retry_payment","params":[],"live":false,"read":false},
  transfer_inventory: {"method":"POST","path":"/products/:id/transfer-inventory/:sub_id","params":[],"live":false,"read":false},
  update_product: {"method":"PUT","path":"/products/:id","params":[],"live":false,"read":false},
  verify_login_code: {"method":"POST","path":"/login/verify","params":[],"live":false,"read":false},
}
const codes = {
}
const handlers = {
  // handlers/get_order.ts:81:52
  0: { e: "click", t: "button", f: function ($ks, $kf, action, event) {
$kf.retry()
} },
}
const texts = {
  // handlers/get_order.ts:81:71
  0: { k: "a", f: function ($ks, $kf) { return ($ks.retrying) } },
  // handlers/get_order.ts:112:51
  1: { k: "t", f: function ($ks, $kf) { return ($ks.retryMessage) } },
}
const attrs = {
  // handlers/get_order.ts:81:71
  0: { n: "disabled", t: "button", b: true, p: [0] },
}
const scripts = {
  // handlers/get_order.ts:100:23
  0: { names: ["orderId", "retrying", "retryMessage"], first: [null, false, ""], functions: ["retry"], make: function ($ks, $kf, action) {
async function retry() {
  $ks.retrying = true;
  $ks.retryMessage = "";
  try { await action.retry_payment($ks.orderId, {}); }
  finally { $ks.retrying = false; }
}
return { retry }
} },
}

return { development, routes, codes, handlers, texts, attrs, scripts };
})();
// ./engine.js
const module5 = (() => {
// The engine: the browser's side of a page (docs/plans/client-light-state.md
// and client-travel.md). It reads the markers the build wrote into the
// project's markup, ties each to the function the build compiled for it,
// holds the page's signals, sends `action.<name>(id, data)` as an
// ordinary request, keeps a live page's stream, and puts every answer in
// place by the arrival rules (arrival.js), in one uninterrupted step.
//
// The page is the build's: what it wrote and compiled, the engine runs, and
// nothing else. The markers, each naming a compiled function by its id:
//   data-k-h-<event>="<id>"          a handler (`on<event>`)
//   <!--k:<id>-->text<!--/k-->       a `{{ }}` in text
//   data-k-a-<id>=1                  an attribute with `{{ }}` in its value
//                                    (the 1 is not read: it ends the name)
//   <script type=application/json data-k-s=<id>>[...]</script>
//                                    where a signals script was written:
//                                    the first values the server sends,
//                                    in the names' order, as a JSON list
// The build's table (`project.generated.js`, made in the single file
// beside this one by bundle.js) gives:
//   development  true in development: reports, and the record tests read
//   routes       action -> { method, path, params, live, read }
//   handlers     id -> { e: the event, t: the element's tag,
//                f: function ($ks, $kf, action, event), `this` the element }
//   texts        id -> { k: 't' in text (a comment marker) or 'a' in an
//                attribute's value, f: function ($ks, $kf), `this` the element }
//   attrs        id -> { n: the attribute's name (`_content`: the
//                element's text), t: the element's tag, b: true-or-false,
//                p: its parts, text and the ids of texts }
//   In development every entry also says where its piece is written
//   (`w`: file:line:column).
// A marker is the build's only where the build wrote it: a handler's on
// the element and for the event of its entry, an attribute's on the
// element of its entry, a text's as the kind of its entry. Anywhere else
// it runs and binds nothing, in every mode (`placeOf`).
//   scripts      id -> { names: the script's signals, first: each one's
//                first value (null: the page's list brings it),
//                functions: its functions' names, make:
//                function ($ks, $kf, action) -> its functions }
//   codes        a js item's code -> function (values)
// $ks is the page's signals by name, $kf the signals scripts' functions.
const dom = module0;
const { morph } = module1;
const { EventReader, WireError, answerRead, answerScriptRead } = module2;
const arrival = module3;
const { development, routes, handlers, texts, attrs, scripts, codes } = module4;

// No reply (section 6): a call whose response has not begun within this
// rejects with NoReply. A waiting policy, set beside the server's bound on a
// whole request (10 s), its two CALLs of 5 s and the kernel's limits: a
// response that began is waited for, since rejecting a slow answer invites
// a second press of a write that was applied.
const replyBeginMs = 30000
// A stream's waits (section 5). The server's numbers are constants.zig's
// `live_*`.
//
// Silence: the server writes to every open stream at least once a
// heartbeat (live_heartbeat_ms, 30 s: an event, or an empty comment). A
// stream that gave no byte for two heartbeats and 10 s more (one heartbeat
// may be late behind a send of up to live_send_max_ms; 10 s for the network)
// is not one the server is writing to that reaches this page: something
// between holds it, or the connection died without a word. The engine
// closes it and opens it again as it does one that ended. The timer is set
// again at every chunk, so a browser that runs timers late (a tab in the
// background) only finds a silent stream later, never a live one silent.
const streamSilenceMs = 2 * 30000 + 10000
// The wait before a stream is opened again: what the server said in
// `retry:`, held to this range. The least is the least the server says
// (live_session_retry_ms, 1 s), and what the engine waits when the server
// said nothing: `retry: 0` or a server that ends every stream at once is
// one request a second from a page, not a loop. The most is above the most
// the server says (live_retry_max_ms, 60 s, spread up by 20 %: 72 s): a
// larger number is not the server's, and a page told to wait a day would
// be dead.
const streamRetryMinMs = 1000
const streamRetryMaxMs = 120000
// A stream that fails again and again (an opening that ends without an
// event: refused for room, cut, an error page; one that cannot be read; a
// silent one) is opened more slowly each time: the least wait doubled per
// failure in a row, up to this, and never less than the server said. 60 s
// is the server's own longest wait for room (live_retry_max_ms): a page
// left open asks a server that cannot serve it once a minute. Spread by
// live_spread_percent either way, as the server spreads its own, so the
// pages a restart cut do not come back in step.
const streamBackoffMaxMs = 60000
const streamSpreadPercent = 20
// After this many failures in a row of one stream the page says so. Two: one
// failure is an ordinary cut or a deploy, met by the next opening; a second
// in a row is a page that is not being updated, for at least a few seconds
// and by silence for over two minutes.
const streamFailuresNotice = 2
const liveNoticeText = 'This page is not receiving live updates.'
// The order of dispatch is a u32 in the CALL; 0 is no page. A page that has
// made this many calls makes no more.
const orderMax = 2 ** 32 - 1
// Development keeps the last of each kind of record and the last lines of
// its box: a page left open for a day must not grow without bound.
const recordMax = 1000
const reportLinesMax = 50

const htmlNamespace = 'http://www.w3.org/1999/xhtml'
const failureId = arrival.failureId
const handlerPrefix = 'data-k-h-'
const attributePrefix = 'data-k-a-'
const markerId = /^\s*(\d{1,9})\s*$/
// The element a marker is on, as the table names it: its tag in lower
// case, an svg `<image>` as `img` (HTML's parser makes an `<image>` an
// `<img>` outside svg; the build writes `img` for both).
function placeOf(element) {
  const name = dom.localName(element).toLowerCase()
  return name === 'image' ? 'img' : name
}
const whereOf = (entry) => (typeof entry.w === 'string' ? ` (${entry.w})` : '')
const attributeMarker = /^data-k-a-(\d{1,9})$/
const scriptAttribute = 'data-k-s'
// The list of first values one signals script's element holds, in UTF-16
// units. An answer is at most the server's large response (128 KiB), so a
// longer list is not the build's page: refused before it is parsed.
const scriptValuesMax = 256 * 1024
// A whole document, as the SDK says (packages/ts/src/items.ts).
const documentStart = /^\s*<(?:!doctype|html)/i
const has = (object, key) => Object.prototype.hasOwnProperty.call(object, key)

// A second copy of the engine on one page (a second head glued into a page)
// does nothing. The first leaves its mark under a symbol: the window gives
// an element its id as a name (`<html id="kissly">` is `window.kissly`
// before the engine sets it), and no markup names a symbol.
const mark = Symbol.for('kissly')
const second = globalThis[mark] === true

// --- development: reports and the record -----------------------------------

const record = { decisions: [], reports: [], effects: [], errors: [], applyMs: [], answers: [],
  waits: [] }
let reportsHeld = []
let answerScriptDone = false

function remember(list, entry) {
  if (!development) return
  list.push(entry)
  if (list.length > recordMax) list.shift()
}

// In development, said on the console and in a box after <body>, outside
// what any swap draws. A report made while the parser runs (the policy's,
// as an attribute is set) waits until the answer script is read: a box
// placed then would stand after it, and it would no longer be the
// document's last node.
function report(kind, detail) {
  if (!development) return
  remember(record.reports, { kind, detail })
  const line =
    `kissly (development): ${kind}: ${typeof detail === 'string' ? detail : JSON.stringify(detail)}`
  console.warn(line)
  if (!answerScriptDone || dom.body(document) === null) reportsHeld.push(line)
  else reportLine(line)
}

function reportLine(line) {
  let box = dom.getElementById(document, 'kissly-development')
  if (box === null) {
    box = dom.createElement(document, 'div')
    dom.setAttribute(box, 'id', 'kissly-development')
    dom.setAttribute(box, 'role', 'status')
    dom.insertAdjacentElement(dom.body(document), 'afterend', box)
  }
  const paragraph = dom.createElement(document, 'p')
  dom.textContentSet(paragraph, line)
  dom.append(box, paragraph)
  while (dom.childElementCount(box) > reportLinesMax) dom.remove(dom.firstElementChild(box))
}

function failed(what, error) {
  remember(record.errors, String(error && error.message !== undefined ? error.message : error))
  console.error('kissly:', what, error)
}

// --- signals ---------------------------------------------------------------

const store = new Map() // name -> { value }
let functions = Object.create(null)
let instances = new Map() // a script's id -> { functions }
let ready = false
let inStep = false
let redrawing = false

function primitive(value) {
  const type = typeof value
  return type === 'string' || type === 'boolean' || (type === 'number' && Number.isFinite(value))
}

class PageError extends Error {}

// A signal's assignment redraws at once, so the page is redrawn before the
// next line runs; inside the step of an answer, once at its end.
const signalsByName = new Proxy(Object.create(null), {
  get(_, name) {
    if (typeof name !== 'string') return undefined
    const entry = store.get(name)
    // A name nothing declares reads as undefined, as a bare name would.
    return entry === undefined ? undefined : entry.value
  },
  set(_, name, value) {
    if (!primitive(value)) {
      throw new TypeError(`${String(name)}: a signal holds a boolean, a finite number or a string, not ${value === null ? 'null' : typeof value}`)
    }
    const entry = store.get(name)
    if (entry === undefined) {
      report('a signal no script on the page declares (not set)', name); return true
    }
    // A binding shows signals and sets none: one that did would change
    // what the bindings drawn before it in the same pass were given.
    if (redrawing) {
      report('a binding assigned a signal while the page was drawn (not set)', name); return true
    }
    if (!Object.is(entry.value, value)) { entry.value = value; if (!inStep) redraw() }
    return true
  },
})
const functionsByName = new Proxy(Object.create(null), { get: (_, name) => functions[name] })

// The signals scripts' elements under `root` (a document or an element),
// `root` itself included.
function scriptElements(root) {
  const selector = `script[${scriptAttribute}]`
  const found = [...dom.querySelectorAllIn(root, selector)]
  if (dom.nodeType(root) === Node.ELEMENT_NODE && dom.matches(root, selector)) found.unshift(root)
  return found.filter((script) => dom.namespaceURI(script) === htmlNamespace)
}

// What the signals scripts' elements declare: each signal's first value,
// and the scripts' ids. The engine parses JSON and nothing else: the names
// and the code are the table's. Refused whole (a PageError) when an element
// names no script of the table, a script is there twice, its list is not
// the list the table says (a JSON list of as many values as the script has
// from the server, each a boolean, a finite number or a string), or two
// scripts declare one signal or one function.
function declarations(elements) {
  const values = new Map()
  const ids = []
  const functionsSeen = new Set()
  for (const script of elements) {
    const id = markerId.exec(dom.getAttribute(script, scriptAttribute))
    if (id === null || !has(scripts, id[1])) throw new PageError(
      `a signals script the build never wrote: ${scriptAttribute}="${dom.getAttribute(script, scriptAttribute)}"`)
    if (ids.includes(id[1])) throw new PageError(
      `the signals script ${id[1]} is on this page twice`)
    const { names, first, functions: declared } = scripts[id[1]]
    const text = dom.textContent(script)
    if (text.length > scriptValuesMax) throw new PageError(
      `the first values of the signals script ${id[1]} are longer than ${scriptValuesMax}`)
    let sent
    try { sent = JSON.parse(text) } catch {
      throw new PageError(`the first values of the signals script ${id[1]} are not JSON`)
    }
    let expected = 0
    for (const value of first) if (value === null) expected++
    if (!Array.isArray(sent) || sent.length !== expected) throw new PageError(
      `the signals script ${id[1]} takes ${expected} first values from the server`)
    let next = 0
    names.forEach((name, index) => {
      if (values.has(name))
        throw new PageError(`the signal "${name}" is declared twice on this page`)
      const value = first[index] === null ? sent[next++] : first[index]
      if (!primitive(value)) throw new PageError(
        `the first value of "${name}" is not a boolean, a finite number or a string`)
      values.set(name, value)
    })
    for (const name of declared) {
      if (functionsSeen.has(name)) throw new PageError(
        `the function "${name}" is declared by two signals scripts on this page`)
      functionsSeen.add(name)
    }
    ids.push(id[1])
  }
  return { values, ids }
}

// A signal not yet live is made with its first value; a live one keeps its
// value; one no script declares any more ends (client-light-state.md,
// "When an answer arrives", 7). A script's functions are made once while it
// is on the page.
function declarationsApply() {
  const { values, ids } = declarations(scriptElements(document))
  for (const [name, value] of values) if (!store.has(name)) store.set(name, { value })
  for (const name of [...store.keys()]) if (!values.has(name)) store.delete(name)
  const next = new Map()
  const nextFunctions = Object.create(null)
  for (const id of ids) {
    const instance = instances.get(id) ??
      { functions: scripts[id].make(signalsByName, functionsByName, action) }
    next.set(id, instance)
    Object.assign(nextFunctions, instance.functions)
  }
  instances = next
  functions = nextFunctions
}

// What the page's signals scripts will be after each markup piece of an
// answer is in place, checked before any of it is: the elements the page
// keeps (those outside what the answer has replaced so far) and the ones
// it has brought. The page is read again after each markup piece
// (`piecesApply`), so each of those pages must stand, not only the last.
// An answer whose scripts cannot stand together on one of them (a script
// twice, a signal or a function declared twice, a list that is not the
// table's) is refused whole, and the page stays as it was. Returns why,
// or null.
function declarationsRefusal(parsed, steps) {
  const replaced = []
  const brought = []
  for (const [index, step] of steps.entries()) {
    const placement = step.action === 'run' ? parsed[step.item] : undefined
    if (step.action === 'run' && placement === undefined) continue
    if (placement !== undefined) {
      if (!declarationsPlacement(placement, replaced, brought)) continue
    } else {
      if (step.action === 'apply') declarationsStep(parsed, step, replaced, brought)
      const last = index + 1 === steps.length || steps[index + 1].item !== step.item
      if (!last) continue
    }
    const stay = [...scriptElements(document), ...brought.flatMap((root) => scriptElements(root))]
      .filter((script) => !replaced.some((element) => dom.contains(element, script)))
    try {
      declarations(stay)
    } catch (error) {
      if (error instanceof PageError) return error.message
      throw error
    }
  }
  return null
}

// What a placement brings, and a removal takes away, for
// `declarationsRefusal`: a removal's element as its selector names it
// now, when it names one (one that names none or several stops the
// answer at its turn). False when it changes no signals script.
function declarationsPlacement(placement, replaced, brought) {
  if (placement.malformed) return false
  if (placement.kind !== 'remove') { brought.push(...placement.tops); return true }
  let found
  try { found = [...dom.querySelectorAllOf(document, placement.selector)] } catch { return false }
  if (found.length !== 1) return false
  replaced.push(found[0])
  return true
}

// What one markup step replaces and brings, for `declarationsRefusal`.
function declarationsStep(parsed, step, replaced, brought) {
  const markup = parsed[step.item]
  if (markup.document !== null) {
    replaced.push(dom.body(document)); brought.push(dom.body(markup.document)); return
  }
  const top = markup.tops[step.target]
  // The element it replaces: the page's, or one an earlier item of this
  // answer brings.
  const id = dom.id(top)
  let old = dom.getElementById(document, id)
  for (const root of brought) {
    if (old !== null) break
    old = dom.id(root) === id ? root :
      [...dom.querySelectorAll(root, '[id]')].find((element) => dom.id(element) === id) ?? null
  }
  if (old !== null) replaced.push(old)
  brought.push(top)
}

// --- handlers --------------------------------------------------------------

const wired = new WeakMap() // element -> the event types listened to
// On <body> some events are the window's (HTML, "window-reflecting body
// element event handler set" and the window's own handlers): the browser's
// own `<body onload>` is `window.onload`. The engine listens on the window
// for the ones the body names; the handler's `this` is the window.
//
// Which events they are is the browser's to say, not a list kept here. An
// `on<event>` property that the body element's own interface declares and
// the window has too is one (HTML gives the body the window's handlers by
// that interface; Chromium and WebKit declare the reflecting ones there as
// well). For the rest the browser is asked: a handler set on a body
// element through a reflecting property is the window's afterwards. Asked
// once, of a body element that is in no document; the window's own handler
// is put back at once.
function windowEventsFind() {
  const found = new Set()
  const probe = dom.createElement(document, 'body')
  const mark = () => {}
  for (const name in window) {
    if (!name.startsWith('on') || !(name in probe)) continue
    if (Object.hasOwn(HTMLBodyElement.prototype, name)) { found.add(name.slice(2)); continue }
    const before = window[name]
    probe[name] = mark
    if (window[name] !== mark) continue
    window[name] = before
    found.add(name.slice(2))
  }
  return found
}
const windowEvents = windowEventsFind()
const windowWired = new Set()
// An image or a frame may load, or fail to, when no handler can run: before
// the first fill (the signals are not read), or inside an answer's step (a
// frame fires its load as the swap inserts it). Its `load` or `error` is
// kept and its handler run right after the first fill or the step, the
// event by then past its dispatch (no `currentTarget`). Other events then
// run nothing: before the first fill the page is hidden, and inside a step
// the page is half drawn. Bounded: a page with more such events than this
// before its first fill, or in one step, loses the rest.
const keptTypes = new Set(['load', 'error'])
const keptMax = 256
const kept = [] // { holder, self, event }

function listener(event) {
  const element = event.currentTarget
  if (element === dom.body(document) && windowEvents.has(event.type)) return
  handlerRun(element, element, event)
}

function windowListener(event) {
  if (dom.body(document) !== null) handlerRun(dom.body(document), window, event)
}

// The handler `holder` names for the event, run with `self` as its `this`.
// A handler that awaits is an async function: what it throws arrives as a
// rejected promise, and is reported as a plain handler's throw is.
function handlerRun(holder, self, event) {
  const text = dom.getAttribute(holder, handlerPrefix + event.type)
  // The element has no handler of this type now (an answer's markup took
  // it away; the listener stays): the event is the browser's, a form's own
  // submit too.
  if (text === null) return
  // A native form is kept for Enter, autofill and validation; the browser's
  // own submit is not.
  if (event.type === 'submit') event.preventDefault()
  if (!ready || inStep) {
    if (keptTypes.has(event.type) && kept.length < keptMax) kept.push({ holder, self, event })
    return
  }
  const id = markerId.exec(text)
  if (id === null || !has(handlers, id[1])) {
    report('a handler the build never marked (nothing runs)', text); return
  }
  const entry = handlers[id[1]]
  if (entry.e !== event.type || entry.t !== placeOf(holder)) {
    report('a handler\'s marker on another element or event than the build wrote it for ' +
      '(nothing runs)', `${handlerPrefix}${event.type}="${id[1]}" on <${placeOf(holder)}>: ` +
      `the handler is on${entry.e} of <${entry.t}>${whereOf(entry)}`)
    return
  }
  let result
  try {
    result = entry.f.call(self, signalsByName, functionsByName, action, event)
  } catch (error) { failed('a handler threw', error); return }
  if (result === false) event.preventDefault()
  else if (result instanceof Promise) result.catch((error) => failed('a handler threw', error))
}

function keptRun() {
  for (const { holder, self, event } of kept.splice(0)) {
    if (dom.isConnected(holder)) handlerRun(holder, self, event)
  }
}

function wire(element) {
  if (!dom.hasAttributes(element)) return
  for (const attribute of dom.attributes(element)) {
    if (attribute.name.startsWith(handlerPrefix))
      wireType(element, attribute.name.slice(handlerPrefix.length))
  }
}

function wireType(element, type) {
  // Only for the events the body names: a listener for `unload` or
  // `beforeunload` costs a page its place in the back/forward cache.
  if (element === dom.body(document) && windowEvents.has(type)) {
    if (!windowWired.has(type)) { windowWired.add(type); addEventListener(type, windowListener) }
    return
  }
  let types = wired.get(element)
  if (types === undefined) wired.set(element, (types = new Set()))
  if (types.has(type)) return
  types.add(type)
  dom.addEventListener(element, type, listener)
}

// An element is wired when the engine sees it: the MutationObserver's turn
// after markup is inserted, and the page read again after an answer's
// markup. That turn can come after the element's first event: a frame fires
// its load inside its own insertion (the parser's, the swap's, a handler's
// `append`), a control focused as soon as it is inserted fires its focus in
// the same task, and nothing in the platform orders an element's events
// after a microtask. An event dispatched at an element in the document
// passes the document's capture phase before it reaches the element and
// each of its ancestors, and the listener of each is read only when the
// event reaches it (DOM, "inner invoke"). So the engine listens there, from
// before the page has a body, for every event a handler of the build names,
// and wires the elements on the event's way that carry a handler for it and
// are not yet wired. The element's own listener then runs where the
// browser's handler would: in its target or bubbling phase, in its order.
// The target as the document sees it: an element in a shadow tree is its
// host, as the engine binds nothing inside one.
function arriving(event) {
  const attribute = handlerPrefix + event.type
  for (let node = event.target; node !== null && node !== document; node = dom.parentNode(node)) {
    if (dom.nodeType(node) === Node.ELEMENT_NODE && dom.hasAttribute(node, attribute))
      wireType(node, event.type)
  }
}

function wireTree(node) {
  if (dom.nodeType(node) !== Node.ELEMENT_NODE) return
  wire(node)
  for (const element of dom.querySelectorAll(node, '*')) wire(element)
}

// --- {{ }} -----------------------------------------------------------------

let textBindings = [] // { node, element, part }
let attributeBindings = [] // { element, name, kind, parts }

// `kind`: 't' for a comment marker, 'a' for a part of a bound attribute.
function textPart(id, kind) {
  if (!has(texts, id)) {
    report('a {{ }} the build never marked (left as the server wrote it)', id); return null
  }
  if (texts[id].k !== kind) {
    report('a {{ }}\'s marker where the build did not write it (left as the server wrote it)',
      `${id}${whereOf(texts[id])}`); return null
  }
  return { id, fn: texts[id].f }
}

// `_content` is the build's name for a textarea's text, which is its value,
// and for the text of another element whose text holds no markers (a
// raw-text element such as <title>).
// Whether an attribute is one of HTML's true-or-false ones (present or
// absent) is the build's word, in the table's entry (`b`).
function kindOf(element, name, boolean) {
  if (name === '_content') return element instanceof HTMLTextAreaElement ? 'value' : 'text'
  if (name === 'value' && (element instanceof HTMLInputElement ||
    element instanceof HTMLSelectElement ||
    element instanceof HTMLTextAreaElement)) return 'value'
  if (name === 'checked' && element instanceof HTMLInputElement) return 'checked'
  return boolean ? 'boolean' : 'attribute'
}

function attributeParts(element) {
  let byName = null
  for (const attribute of dom.attributes(element)) {
    if (!attribute.name.startsWith(attributePrefix)) continue
    const id = attributeMarker.exec(attribute.name)
    if (id === null || !has(attrs, id[1])) {
      report('a bound attribute the build never marked (nothing bound)',
        attribute.name); continue
    }
    const entry = attrs[id[1]]
    if (entry.t !== placeOf(element)) {
      report('a bound attribute\'s marker on another element than the build wrote it for ' +
        '(nothing bound)', `${attribute.name} on <${placeOf(element)}>: the attribute is ` +
        `${entry.n} of <${entry.t}>${whereOf(entry)}`)
      continue
    }
    const parts = entry.p.map((part) =>
      (typeof part === 'number' ? textPart(String(part), 'a') : part))
    if (parts.includes(null)) continue
    byName ??= new Map()
    // One attribute of an element is bound by one marker: a second is
    // not the build's (it refuses the attribute twice on a tag), and
    // neither binds.
    if (byName.has(entry.n)) {
      report('two markers bind one attribute of an element (neither bound)',
        `${entry.n} of <${placeOf(element)}>${whereOf(entry)}`)
      byName.set(entry.n, null); continue
    }
    byName.set(entry.n, { parts, boolean: entry.b === true })
  }
  if (byName !== null) for (const [name, bound] of byName) if (bound === null) byName.delete(name)
  return byName
}

// Every binding under `top`, found again after each answer.
function scan(top) {
  textBindings = []
  attributeBindings = []
  const walker = dom.createTreeWalker(document, top, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_COMMENT)
  for (let node = walker.currentNode; node !== null; node = walker.nextNode()) {
    if (dom.nodeType(node) === Node.COMMENT_NODE) textBindingFind(node)
    else if (dom.hasAttributes(node)) {
      const byName = attributeParts(node)
      if (byName === null) continue
      for (const [name, { parts, boolean }] of byName) {
        attributeBindings.push(
          { element: node, name, kind: kindOf(node, name.toLowerCase(), boolean), parts })
      }
    }
  }
}

// <!--k:<id>-->text<!--/k-->: the text between is the binding's. An empty
// text (no node between the markers) gets a node to hold it.
function textBindingFind(comment) {
  const data = comment.data
  if (!data.startsWith('k:')) return
  const id = markerId.exec(data.slice(2))
  if (id === null) return
  let fill = dom.nextSibling(comment)
  if (fill !== null && dom.nodeType(fill) === Node.COMMENT_NODE && fill.data === '/k') {
    fill = dom.createTextNode(document, '')
    dom.insertBefore(dom.parentNode(comment), fill, dom.nextSibling(comment))
  }
  if (fill === null || dom.nodeType(fill) !== Node.TEXT_NODE) return
  const end = dom.nextSibling(fill)
  if (end === null || dom.nodeType(end) !== Node.COMMENT_NODE || end.data !== '/k') return
  const part = textPart(id[1], 't')
  if (part === null) return
  const parent = dom.parentElement(comment)
  if (development && parent !== null && textless.has(dom.localName(parent))) {
    report('a {{ }} where a browser keeps no text (its first value was moved out of ' +
      'the element, or is never shown): write it inside a cell, an option or the body',
    `{{ }} ${part.id} in <${dom.localName(parent)}>`)
  }
  textBindings.push({ node: fill, element: parent, part })
}
// The elements whose text HTML's parser moves elsewhere (a table and its
// parts, the head) or a browser never shows (a select). The build refuses
// a `{{ }}` it sees written straight in one; when the element opens in
// another literal only the document knows where the `{{ }}` stands.
const textless = new Set(['table', 'tbody', 'thead', 'tfoot', 'tr', 'colgroup', 'select', 'head'])

function shown(value) {
  return value === null || value === undefined ? '' : String(value)
}

function evaluate(part, element) {
  try { return part.fn.call(element, signalsByName, functionsByName) } catch (error) {
    failed(`{{ }} ${part.id} threw`, error); return undefined
  }
}

// An attribute of one part is the expression's value (true or false for a
// boolean one); of several, their text joined.
function attributeValue(binding) {
  if (binding.parts.length === 1 && typeof binding.parts[0] !== 'string')
    return evaluate(binding.parts[0], binding.element)
  let text = ''
  for (const part of binding.parts)
    text += typeof part === 'string' ? part : shown(evaluate(part, binding.element))
  return text
}

// A control's value and checked state are its properties, never its
// attributes: the attribute is the server's, the property the person's.
function redraw() {
  redrawing = true
  try {
    for (const binding of textBindings) {
      const text = shown(evaluate(binding.part, binding.element))
      if (dom.nodeValue(binding.node) !== text) dom.nodeValueSet(binding.node, text)
    }
    for (const binding of attributeBindings) {
      const value = attributeValue(binding)
      const element = binding.element
      if (binding.kind === 'value') {
        const text = shown(value); if (element.value !== text) element.value = text
      }
      else if (binding.kind === 'checked') {
        if (element.checked !== Boolean(value)) element.checked = Boolean(value)
      }
      else if (binding.kind === 'text') {
        const text = shown(value)
        if (dom.textContent(element) !== text) dom.textContentSet(element, text)
      }
      else if (binding.kind === 'boolean') {
        if (dom.hasAttribute(element, binding.name) !== Boolean(value))
          dom.toggleAttribute(element, binding.name, Boolean(value))
      }
      else {
        const text = shown(value)
        if (dom.getAttribute(element, binding.name) !== text)
          dom.setAttribute(element, binding.name, text)
      }
    }
  } finally {
    redrawing = false
  }
}

// --- an answer's facts -----------------------------------------------------

let state = arrival.initial('')

// The engine keeps an empty element for the failure notice at the end of
// <body> unless the page has one (section 3). It is the engine's own: a
// whole document that arrives does not hold it, so it is taken out before
// that swap and put back after.
let failureBox = null
function failureBoxKeep() {
  if (dom.getElementById(document, failureId) !== null) return
  if (failureBox === null) {
    failureBox = dom.createElement(document, 'div')
    dom.setAttribute(failureBox, 'id', failureId)
    dom.setAttribute(failureBox, 'role', 'alert')
  }
  dom.append(dom.body(document), failureBox)
}

// -> { document: the parsed document or null, tops: its top-level elements
// (a document's: its body) }
function markupParse(text) {
  if (documentStart.test(text)) {
    const parsed = new DOMParser().parseFromString(text, 'text/html')
    return { document: parsed, tops: [dom.body(parsed)] }
  }
  const template = dom.createElement(document, 'template')
  dom.innerHTMLSet(template, text)
  const tops = []
  for (let node = dom.firstChild(template.content); node !== null; node = dom.nextSibling(node))
    if (dom.nodeType(node) === Node.ELEMENT_NODE) tops.push(node)
  return { document: null, tops }
}

// The page as the arrival rules read it (arrival.js, `targetFacts`): each
// read is dom.js's, so no name in the markup stands between a rule and the
// element it is about.
const page = {
  byId: (id) => dom.getElementById(document, id),
  id: dom.id,
  parent: dom.parentElement,
  contains: dom.contains,
  isBody: (element) => element === dom.body(document),
}

function factsOf(answer, call, stream) {
  const parsed = []
  const items = []
  const brought = new Set() // ids an earlier item of this answer brings
  answer.items.forEach((item, index) => {
    if (placed(item.kind)) {
      // Its elements are known to the pieces after it, as markup's are.
      const placement = placementParse(item)
      parsed[index] = placement
      items.push({ kind: item.kind })
      if (!placement.malformed) for (const id of placementIds(placement)) brought.add(id)
      return
    }
    if (item.kind !== 'html') { items.push({ kind: item.kind }); return }
    const markup = markupParse(item.text)
    parsed[index] = markup
    if (markup.document !== null) {
      items.push({ kind: 'html', targets: [arrival.targetFacts(state, page, null, brought)] })
      return
    }
    items.push({ kind: 'html',
      targets: markup.tops.map((top) => arrival.targetFacts(state, page, dom.id(top), brought)) })
    for (const top of markup.tops) {
      brought.add(dom.id(top))
      for (const element of dom.querySelectorAll(top, '[id]')) brought.add(dom.id(element))
    }
  })
  return { parsed, facts: { build: answer.build, sum: answer.sum, call, stream, items } }
}

// --- an answer, in one step (section 7) ------------------------------------

const ignoreMorph = 'data-ignore-morph'

// A whole document replaces <body> and sets the title; the rest of <head>
// is left (a new stylesheet is a new build). The failure notice is kept: a
// page's own element by the morph's own data-ignore-morph on both sides,
// the engine's taken out and put back.
function documentApply(parsed) {
  const body = dom.body(parsed)
  const old = dom.body(document)
  const failure = dom.getElementById(document, failureId)
  const failureNew = dom.getElementById(parsed, failureId)
  let detached = null
  if (failure !== null && failureNew !== null) {
    dom.setAttribute(failure, ignoreMorph, ''); dom.setAttribute(failureNew, ignoreMorph, '')
  }
  else if (failure !== null && failure === failureBox) { detached = failure; dom.remove(failure) }
  try { morph(old, fragmentOf(body), 'inner') } finally {
    if (failure !== null) dom.removeAttribute(failure, ignoreMorph)
  }
  for (const { name, value } of dom.attributes(body))
    if (dom.getAttribute(old, name) !== value) dom.setAttribute(old, name, value)
  for (const { name } of [...dom.attributes(old)])
    if (!dom.hasAttribute(body, name)) dom.removeAttribute(old, name)
  if (detached !== null && dom.getElementById(document, failureId) === null)
    dom.append(old, detached)
  if (dom.title(document) !== dom.title(parsed)) dom.titleSet(document, dom.title(parsed))
}

function fragmentOf(element) {
  const fragment = dom.createDocumentFragment(document)
  for (const child of [...dom.childNodes(element)]) dom.appendChild(fragment, child)
  return fragment
}

function markupApply(parsed, step) {
  const markup = parsed[step.item]
  const top = markup.tops[step.target]
  if (step.action !== 'apply') {
    const why = step.action !== 'skip-nested' ? '' :
      ': another live action drew there first and keeps it; this one draws nothing'
    report(`markup not applied (${step.action}${why})`,
      dom.getAttribute(top, 'id') ?? dom.nodeName(top).toLowerCase()); return
  }
  if (markup.document !== null) { documentApply(markup.document); return }
  // Still on the page when its turn comes, or an earlier item removed it.
  const old = dom.getElementById(document, dom.id(top))
  if (old === null) {
    report('markup not applied (skip-missing: an earlier item of the answer removed it)',
      dom.id(top)); return
  }
  morph(old, top, 'outer')
}

// A piece of an answer that could not be applied: its own words, said
// when the answer stops at it (`received`).
class PieceError extends Error {}

// One signals or js item, in its turn. One that cannot be applied (it is not
// what the server writes, its code was never compiled, its code throws)
// throws, and the answer stops at it. A signal no script on the page
// declares is not set, and said (client-light-state.md, "When an answer
// arrives", 7): the page that called is not the one whose signals the
// render named, which is no fault of the piece.
function effectApply(item) {
  let value
  try { value = JSON.parse(item.text) } catch {
    throw new PieceError(`a ${item.kind} item that is not JSON: ${item.text.slice(0, 80)}`)
  }
  // The server writes an object for either kind; anything else is not its.
  if (value === null || typeof value !== 'object' || Array.isArray(value) ||
    (item.kind === 'js' && typeof value.code !== 'string')) {
    throw new PieceError(`a ${item.kind} item that is not what the server writes: ` +
      item.text.slice(0, 80))
  }
  if (item.kind === 'signals') { signalsSet(value); return }
  if (!has(codes, value.code)) throw new PieceError(`js code the build never compiled: ${value.code}`)
  remember(record.effects, ['js', value.code])
  const result = codes[value.code](value.values)
  // Not awaited: what the code does after an `await` is outside the
  // answer's order, and its failure is reported as a handler's is.
  if (result instanceof Promise) {
    result.catch((error) => {
      failed('a js item\'s promise rejected (after the answer was applied)', error)
      report('a js item\'s promise rejected (after the answer was applied)', String(error))
    })
  }
}

// Every value is checked before any is set: a signals item is set whole or
// throws.
function signalsSet(value) {
  for (const [name, next] of Object.entries(value)) {
    if (!primitive(next)) {
      throw new PieceError(`a signal value that is not a boolean, a finite number or a string: ${name}`)
    }
  }
  for (const [name, next] of Object.entries(value)) {
    const entry = store.get(name)
    if (entry === undefined) { report('a signal no script on the page declares (not set)', name); continue }
    entry.value = next
  }
  remember(record.effects, ['signals', value])
}

// --- placement and removal ---------------------------------------------------

// The kinds that put markup next to one element a selector names
// (`page.html(markup, { append | prepend | before | after: selector })`),
// and the one that takes an element away (`page.remove(selector)`).
const placements = new Set(['append', 'prepend', 'before', 'after'])
const placed = (kind) => placements.has(kind) || kind === 'remove'

// A placement's or a removal's item as the wire carries it: its selector, a
// line feed and its markup; a removal's selector alone. The markup is
// parsed with the answer's (`factsOf`), so that its elements' ids are known
// to the pieces after it. -> { kind, selector, markup, tops, nodes, fragment } or
// { kind, malformed } for an item that is not what the server writes.
function placementParse(item) {
  if (item.kind === 'remove') {
    if (item.text.includes('\n')) return { kind: item.kind, malformed: true }
    return { kind: item.kind, selector: item.text, markup: null, tops: [], nodes: [], fragment: null }
  }
  const at = item.text.indexOf('\n')
  if (at < 1) return { kind: item.kind, malformed: true }
  const markup = item.text.slice(at + 1)
  const template = dom.createElement(document, 'template')
  dom.innerHTMLSet(template, markup)
  const fragment = template.content
  const tops = []
  const nodes = [] // its top elements and comments, for `markersMissing`
  for (let node = dom.firstChild(fragment); node !== null; node = dom.nextSibling(node)) {
    if (dom.nodeType(node) === Node.ELEMENT_NODE) tops.push(node)
    if (dom.nodeType(node) !== Node.TEXT_NODE) nodes.push(node)
  }
  return { kind: item.kind, selector: item.text.slice(0, at), markup, tops, nodes, fragment }
}

// The ids of a placement's elements, its top ones and those inside them.
function placementIds(placement) {
  const ids = []
  for (const top of placement.tops) {
    if (dom.id(top) !== '') ids.push(dom.id(top))
    for (const element of dom.querySelectorAll(top, '[id]')) ids.push(dom.id(element))
  }
  return ids
}

// The one element `selector` names on the page now. A selector the browser
// does not read, or one that names none or several, stops the answer: the
// render wrote it for one element it marked.
function placementTarget(placement) {
  let found
  try { found = [...dom.querySelectorAllOf(document, placement.selector)] } catch (error) {
    throw new PieceError(`${placement.kind}: ${JSON.stringify(placement.selector)} is no ` +
      `selector this browser reads (${error.message})`)
  }
  if (found.length !== 1) {
    throw new PieceError(`${placement.kind}: ${JSON.stringify(placement.selector)} matched ` +
      `${found.length} elements; it names exactly one`)
  }
  return found[0]
}

// A placement or a removal, in its turn. Rule 2 holds as for markup: what a
// stream drew, a call does not change (arrival.js, `placementAction`); one
// it may not is said and not applied, as markup is, and the answer goes on.
// Returns whether it was applied.
function placementApply(placement, key) {
  if (placement.malformed) {
    throw new PieceError(`a ${placement.kind} item that is not what the server writes`)
  }
  const target = placementTarget(placement)
  const action = arrival.placementAction(state, page, target, placement.kind, key)
  if (action !== 'apply') {
    const words = placement.kind === 'remove' ? 'removal' : 'placement'
    report(`${words} not applied (${action})`, `${placement.kind} ${placement.selector}`)
    return false
  }
  if (placement.kind === 'remove') {
    dom.remove(target)
    remember(record.effects, ['remove', placement.selector])
    return true
  }
  // An id is one element's: markup placed with an id the page has already
  // would make two. Markup that replaces an element by its id is
  // `page.html(markup)` with no place.
  for (const id of placementIds(placement)) {
    if (dom.getElementById(document, id) !== null) {
      throw new PieceError(`${placement.kind}: the markup holds an element of id ` +
        `${JSON.stringify(id)}, and the page has one; page.html(markup) with no place ` +
        `replaces an element by its id`)
    }
  }
  if (development) markersMissing(placement.markup, placement.nodes)
  const insert = { append: dom.append, prepend: dom.prepend, before: dom.before, after: dom.after }
  insert[placement.kind](target, placement.fragment)
  remember(record.effects, [placement.kind, placement.selector])
  return true
}

// One answer, in one uninterrupted step. `via` names how it came, for the
// record. Returns the decision, always: an answer the engine could not
// read off the page or decide on is said, and is an answer it is done with.
function receive(answer, via, call, stream) {
  try { return received(answer, via, call, stream) } catch (error) {
    failed('an answer could not be applied', error)
    return { apply: false, reason: 'could not be applied', steps: [], resolve: true,
      stopStreams: false, report: false }
  }
}

function received(answer, via, call, stream) {
  const started = performance.now()
  const { parsed, facts } = factsOf(answer, call, stream)
  const result = arrival.arrive(state, facts)
  let decision = result.decision
  // An answer is applied whole or not at all: one whose signals scripts
  // cannot stand with the page's is refused before any of it is in place,
  // and the page and what it knows of its streams stay as they were.
  const refusal = decision.apply ? declarationsRefusal(parsed, decision.steps) : null
  if (refusal === null) state = result.state
  else {
    decision = { ...decision, apply: false, reason: `refused whole: ${refusal}`, steps: [],
      report: true }
  }
  remember(record.decisions, {
    via, op: call === null ? null : call.op, order: call === null ? null : call.order,
    key: stream === null ? null : stream.key, sum: answer.sum, apply: decision.apply,
    reason: decision.reason,
    actions: decision.steps.filter((s) => s.action !== 'run').map((s) => s.action),
  })
  remember(record.answers, { via, sum: answer.sum, items: answer.items })
  if (decision.stopStreams) {
    streamsStop(); report('an answer of another build: streams closed and not opened again',
      answer.build)
  }
  // An ignored answer is said only when the rules do not expect it
  // (arrival.js, `report`): a live page's first event repeating the
  // document is the engine's ordinary course, not a fault.
  if (!decision.apply) {
    if (decision.report) report('answer ignored', decision.reason)
    return decision
  }
  if (development) {
    // A placement's are checked at its turn (`placementApply`).
    const applied = new Set(
      decision.steps.filter((step) => step.action === 'apply').map((step) => step.item))
    for (const item of applied) {
      const markup = parsed[item]
      markersMissing(answer.items[item].text,
        markup.document !== null ? [dom.documentElement(markup.document)] : markup.tops)
    }
  }
  // The engine's own line in the failure notice's element is not markup an
  // answer may morph: taken out, and put back after (liveNotice).
  if (liveNoticeElement !== null) dom.remove(liveNoticeElement)
  const { stopped, partial } = piecesApply(answer, parsed, decision.steps, stream)
  if ((stopped !== null || partial) && stream !== null) state = arrival.unshown(state, stream.key)
  liveNotice()
  remember(record.applyMs, performance.now() - started)
  if (development) unmarkedBraces(dom.body(document))
  keptRun()
  return decision
}

// The pieces of an answer in the order the render wrote them, in one
// uninterrupted step (docs/internal/decision-render-writes-to-page.md).
// After each markup piece the page is read again from what it put in place
// (its handlers, signals and bindings), and after each piece the page is
// redrawn: a js piece after a signals piece sees the page those values
// draw, and markup after a js piece is not yet there when the code runs. A
// piece that cannot be applied stops the answer there: the pieces after it
// are not applied, because each was written assuming the ones before it
// worked; what was applied stays, nothing is undone. A placement or a
// removal is read again after as markup is. Returns the error it stopped
// at, or null, and whether a placement or a removal was not applied (rule
// 2), which leaves a stream's event unshown as markup not applied does.
function piecesApply(answer, parsed, steps, stream) {
  inStep = true
  let index = 0
  let partial = false
  try {
    while (index < steps.length) {
      const step = steps[index]
      if (step.action === 'run' && placed(answer.items[step.item].kind)) {
        if (!placementApply(parsed[step.item], stream === null ? null : stream.key)) partial = true
        index += 1
        pageRead()
      } else if (step.action === 'run') {
        effectApply(answer.items[step.item])
        index += 1
      } else {
        for (; index < steps.length && steps[index].item === step.item; index++) {
          markupApply(parsed, steps[index])
        }
        pageRead()
      }
      redraw()
    }
    return { stopped: null, partial }
  } catch (error) {
    const piece = index < steps.length ? steps[index].item + 1 : steps.length
    const what = `piece ${piece} of ${answer.items.length} could not be applied; the pieces after it were not`
    failed(what, error)
    report(what, error instanceof PieceError ? error.message : String(error))
    // What was applied before it is on the page: read and drawn as it is.
    try { pageRead(); redraw() } catch (again) { failed('the page could not be read again', again) }
    return { stopped: error, partial }
  } finally {
    inStep = false
  }
}

// The page's handlers, signals and bindings, read from what is on it.
function pageRead() {
  failureBoxKeep()
  wireTree(dom.body(document))
  declarationsApply()
  scan(dom.documentElement(document))
}

// --- calls (section 6) -----------------------------------------------------

class NoReply extends Error {
  constructor(message, detail) {
    super(message)
    this.name = 'NoReply'
    this.detail = detail
  }
}

// The page's identity for its calls: drawn at load, never zero.
function pageIdDraw() {
  const bytes = new Uint8Array(16)
  crypto.getRandomValues(bytes)
  if (bytes.every((b) => b === 0)) bytes[15] = 1
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('')
}
const pageId = pageIdDraw()
let order = 0
let build = ''

// An id as the server reads one in a path (src/framework/parse.zig,
// id_parse; the SDK's idParse): 32 lowercase hexadecimal digits, dashes
// anywhere among them. The server matches a route's `:id` against nothing
// else, so nothing else is sent. Its alphabet has no dot, slash, percent or
// question mark: an id is always exactly the one segment it was written
// into, in any encoding, and never `.` or `..`, which a URL resolves away
// (`/a/../b` is `/b`: another action).
const idText = /^-*(?:[0-9a-f]-*){32}$/

// A new id, for a record the page is about to create: 32 lowercase
// hexadecimal digits, the shape `idText` takes and the server reads, and
// never all zero, which the server reads as no id (parse.zig,
// route_params_id). 128 bits from crypto.getRandomValues, taken when the
// engine loads: it is there on a page served over plain http, where
// crypto.randomUUID is not.
const randomValues = crypto.getRandomValues.bind(crypto)
const hexDigits = '0123456789abcdef'
function genId() {
  const bytes = new Uint8Array(16)
  for (;;) {
    randomValues(bytes)
    let text = ''
    for (const byte of bytes) text += hexDigits[byte >> 4] + hexDigits[byte & 15]
    if (text !== '0'.repeat(32)) return text
  }
}

// The route's path with the id in its place: each segment is the route's
// own text or the id, never text of the caller's that could hold a slash.
function pathOf(name, id) {
  const segments = routes[name].path.split('/')
  const takes = segments.includes(':id')
  if (!takes && id !== null && id !== undefined)
    throw new TypeError(`action.${name}: this action takes no id; call it with null`)
  if (takes && (id === null || id === undefined))
    throw new TypeError(`action.${name}: this action takes an id`)
  if (takes && (typeof id !== 'string' || !idText.test(id))) {
    throw new TypeError(`action.${name}: ${JSON.stringify(id)}: an id is 32 lowercase ` +
      'hexadecimal digits, with or without dashes')
  }
  return segments.map((segment) => {
    if (segment === ':id') return id
    // A second parameter of a path (`:sub_id`) has no place in a call yet.
    if (segment.startsWith(':')) throw new TypeError(
      `action.${name}: its route's path has "${segment}", which a call cannot give`)
    return segment
  }).join('/')
}

function requestOf(name, id, data) {
  const route = routes[name]
  const path = pathOf(name, id)
  // cache 'no-store': an answer is never the browser's cache's, and a request
  // does not wait on the cache's entry for its address. Firefox holds a
  // second request of an address until the first has ended, and a stream
  // does not end: a second tab of a live page would have no stream. Without
  // it Firefox's fetch also resolves at the first byte of a body, not at
  // the headers, and a response would begin later there than elsewhere.
  const init = { method: route.method, headers: {}, credentials: 'same-origin', cache: 'no-store' }
  if (route.method !== 'GET') {
    init.headers['content-type'] = 'application/json'
    init.body = JSON.stringify(data ?? {})
    return { url: path, init }
  }
  const query = new URLSearchParams()
  for (const [key, value] of Object.entries(data ?? {})) {
    if (!route.params.includes(key))
      throw new TypeError(`action.${name}: the route does not declare "${key}"`)
    if (!primitive(value))
      throw new TypeError(`action.${name}: "${key}" is not a string, a number or a boolean`)
    // URLSearchParams writes a lone surrogate as U+FFFD: another value.
    if (typeof value === 'string' && !value.isWellFormed())
      throw new TypeError(`action.${name}: "${key}" is not well-formed text`)
    query.set(key, typeof value === 'string' ? value : JSON.stringify(value))
  }
  const search = query.toString()
  return { url: search === '' ? path : path + '?' + search, init }
}

function headersOf(request, callOrder, extra) {
  return { ...request.init.headers, 'Kissly-Request': `${pageId} ${callOrder}`,
    'Kissly-Build': build, ...extra }
}

// Every call the page made and the engine has not finished with, by its
// order. An entry is made in one place (callMake) and leaves in one
// (settle), so a promise handed out always settles:
//   call      { op, order, read }
//   expire    what its carrier does when the time for a response to begin
//             is up (a request: callPlain; a stream: callExpire)
//   expired   that time is up and a response under way is waited for
//   stream    the stream it rides on, null for a call that is not live and
//             while its own answer is applied
const callsOpen = new Map()

function callMake(call) {
  const entry = { call, settled: false, resolve: null, reject: null, timer: null, expire: null,
    expired: false, stream: null }
  const promise = new Promise((resolve, reject) => { entry.resolve = resolve; entry.reject = reject })
  callsOpen.set(call.order, entry)
  entry.timer = setTimeout(() => { if (!entry.settled) entry.expire() }, options.replyBeginMs)
  return { entry, promise }
}

// The one way a call ends: resolved when the engine finished with its
// answer, rejected with the NoReply given.
function settle(entry, noReply) {
  if (entry.settled) return
  entry.settled = true
  clearTimeout(entry.timer)
  callsOpen.delete(entry.call.order)
  if (noReply === undefined) entry.resolve()
  else entry.reject(noReply)
}

// Development: a call riding on a stream is on a stream that will act (a
// request under way, a wait, or the page's return from the cache). Looked
// at after every change to a stream; a call found with nothing to settle
// it is the engine's bug, said and rejected.
function callsCheck() {
  if (!development) return
  for (const entry of [...callsOpen.values()]) {
    const stream = entry.stream
    if (stream === null) continue
    if (streams[stream.key] === stream && !stream.stopped && stream.riding === entry &&
      (stream.controller !== null || stream.timer !== null || stream.paused)) continue
    report('engine: a call was left with nothing to settle it', entry.call)
    settle(entry, new NoReply(`action.${entry.call.op}: left unanswered by the engine`, 'engine'))
  }
}

// A call of an action that is not live: one event on a response that
// ends. Applied at the event's blank line, not at the response's end.
// Every way out of it returns what settles the call: nothing (the engine
// finished with its answer) or the NoReply.
async function callPlain(entry, request) {
  const name = entry.call.op
  const controller = new AbortController()
  let begun = false
  entry.expire = () => {
    // A response that began is waited for (section 6).
    if (begun) return
    controller.abort()
    settle(entry, new NoReply(
      `action.${name}: no response began within ${options.replyBeginMs} ms`, 'timeout'))
  }
  settle(entry, await plainAnswer(entry, request, controller, () => { begun = true }))
}

async function plainAnswer(entry, request, controller, began) {
  const name = entry.call.op
  let response
  try {
    response = await fetch(request.url, { ...request.init,
      headers: headersOf(request, entry.call.order, {}), signal: controller.signal })
  } catch {
    return new NoReply(`action.${name}: the connection failed`, 'connection')
  }
  const events = new EventReader()
  let how = 'ended'
  try {
    const reader = response.body.pipeThrough(new TextDecoderStream()).getReader()
    for (;;) {
      const { value, done } = await reader.read()
      if (done) break
      // A response begins at the first byte of its body, which the engine
      // reads itself: browsers differ in when they give the headers of a
      // response whose body has not begun (Firefox holds a chunked one's
      // until its first byte), and the time to begin must not.
      began()
      for (const event of events.feed(value)) {
        if (event.event !== 'kissly') continue
        const answer = answerRead(event.data)
        reader.cancel().catch(() => {})
        const decision = receive(answer, 'call', entry.call, null)
        return decision.resolve ? undefined : new NoReply(
          `action.${name}: its answer was not one the engine finishes with (${decision.reason})`,
          'unresolved')
      }
    }
  } catch (error) {
    how = error instanceof WireError ? 'unreadable: ' + error.message : 'cut'
  }
  return new NoReply(`action.${name}: the response ${how === 'ended' ? 'ended' : how === 'cut' ? 'was cut' : 'was ' + how} before its answer was whole`,
    how + (events.partial ? ', with part of an event' : ', with no part of an event'))
}

// --- live streams (section 5) ----------------------------------------------

// key -> its stream:
//   key, request   the action and the request that opens it
//   instance       the number of its opening, in the arrival rules' state
//   controller     the request under way, or null
//   begun          that request's response has given a byte of its body
//   timer          the wait before it is opened again, or null
//   paused         closed while the page is in the back/forward cache
//   stopped        replaced, or stopped with every stream: nothing more
//                  happens on it
//   riding         the call it answers with its first event, or null
//   told           the wait the server gave in `retry:`, or null
//   silence        the timer of the request under way: no byte for
//                  streamSilenceMs closes it
//   delivered      that request has given a whole event
//   failures       how many of its requests in a row failed (streamRetry)
//   silentBefore   the last of them by silence
// A stream that is not stopped has a request under way, a wait, or is
// paused: there is always something that will act on it, and so on the
// call riding on it (callsCheck).
const streams = {}
let hidden = false

function streamOpened(key, options) {
  const result = arrival.opened(state, key, options)
  state = result.state
  return result.instance
}

// The call riding on a stream, until it is settled.
function riding(stream) {
  return stream.riding !== null && !stream.riding.settled ? stream.riding : null
}

// The request under way and the wait, ended; what its request had read no
// longer counts.
function streamQuiet(stream) {
  clearTimeout(stream.timer)
  stream.timer = null
  clearTimeout(stream.silence)
  stream.silence = null
  if (stream.controller !== null) stream.controller.abort()
  stream.controller = null
  stream.begun = false
}

// Opens the stream of `key` with `request`, or replaces it: the server
// takes the same key's request as the end of the old one. A call rides on
// it, and its promise resolves at the stream's first event.
function streamOpen(key, request, { sum = null, ownsDocument = false, entry = null } = {}) {
  const previous = streams[key]
  if (previous !== undefined) {
    streamQuiet(previous)
    previous.stopped = true
    // A live call replaced before its first event: the engine is done with it.
    const replaced = riding(previous)
    if (replaced !== null) {
      remember(record.decisions, { via: 'stream', op: replaced.call.op,
        order: replaced.call.order, key, reason: 'replaced before its answer: resolved' })
      settle(replaced)
    }
  }
  const stream = {
    key, request, instance: streamOpened(key, { sum, ownsDocument }), controller: null,
    begun: false, timer: null, paused: false, stopped: false, riding: entry, told: null,
    silence: null, delivered: false,
    // A stream that replaces a failing one is the same page's part, still
    // not updated: it has to deliver to be taken for working.
    failures: previous === undefined ? 0 : previous.failures,
    silentBefore: previous === undefined ? false : previous.silentBefore,
  }
  streams[key] = stream
  if (entry !== null) {
    entry.stream = stream
    entry.expire = () => callExpire(entry, stream)
  }
  streamConnect(stream)
  callsCheck()
}

// A live call's time to begin is up. A response that began is waited for,
// and the call rejected if it ends without the answer (streamRetry); with
// none under way the call has no reply, and its stream goes on as the
// page's, no longer a call.
function callExpire(entry, stream) {
  if (stream.begun) { entry.expired = true; return }
  const connecting = stream.controller !== null
  settle(entry, new NoReply(
    `action.${entry.call.op}: no response began within ${options.replyBeginMs} ms`, 'timeout'))
  if (!connecting) return
  streamQuiet(stream)
  streamRetry(stream, 'ended')
}

// Another build's answer arrived: every stream is closed and none opens
// again. A call riding on one is finished with.
function streamsStop() {
  for (const stream of Object.values(streams)) {
    streamQuiet(stream)
    stream.stopped = true
    const entry = riding(stream)
    if (entry !== null) settle(entry)
    if (arrival.isOpen(state, stream.key)) state = arrival.closed(state, stream.key)
  }
  liveNotice()
  callsCheck()
}

// The request under way is closed if it gives no byte for the silence's
// time, and its stream opened again.
function silenceArm(stream, controller) {
  clearTimeout(stream.silence)
  stream.silence = setTimeout(() => {
    stream.silence = null
    if (stream.controller !== controller) return
    report('a stream that gave nothing, not a heartbeat (closed, to be opened again)',
      { action: stream.key, ms: options.silenceMs })
    streamQuiet(stream)
    streamRetry(stream, 'silent')
  }, options.silenceMs)
}

// The stream works: its failures are behind it.
function streamHeard(stream) {
  stream.silentBefore = false
  if (stream.failures === 0) return
  stream.failures = 0
  liveNotice()
}

// The page says that a part of it is not being updated, in the failure
// notice's element, while any of its streams has failed twice in a row;
// the line goes when that stream delivers again. A page of another build
// has its own notice.
let liveNoticeElement = null
function liveNotice() {
  const failing = !state.outOfDate && Object.values(streams).some((stream) =>
    !stream.stopped && stream.failures >= streamFailuresNotice)
  const box = dom.getElementById(document, failureId)
  if (!failing || box === null) {
    if (liveNoticeElement !== null) dom.remove(liveNoticeElement)
    liveNoticeElement = null
    return
  }
  if (liveNoticeElement === null) {
    liveNoticeElement = dom.createElement(document, 'p')
    dom.setAttribute(liveNoticeElement, 'data-kissly-notice', 'live')
    dom.textContentSet(liveNoticeElement, liveNoticeText)
    report('a stream failed twice in a row: the page says it is not receiving live updates',
      Object.values(streams).filter((s) => !s.stopped && s.failures > 0).map((s) => s.key))
  }
  if (dom.parentNode(liveNoticeElement) !== box) dom.append(box, liveNoticeElement)
}

async function streamConnect(stream) {
  // In the back/forward cache nothing is opened; the return opens it.
  if (hidden) { stream.paused = true; return }
  const controller = new AbortController()
  stream.controller = controller
  const instance = stream.instance
  const events = new EventReader()
  // A call's order goes on every request of its stream until its first
  // event: a refusal for room ran nothing, so the retry is still the call.
  // The document's own stream, and a reopening after the call is answered,
  // send 0: they are not calls.
  const entry = riding(stream)
  const callOrder = entry === null ? 0 : entry.call.order
  let ended = 'ended'
  stream.delivered = false
  silenceArm(stream, controller)
  try {
    const response = await fetch(stream.request.url, { ...stream.request.init,
      headers: headersOf(stream.request, callOrder, { 'Kissly-Stream': '1' }),
      signal: controller.signal })
    const reader = response.body.pipeThrough(new TextDecoderStream()).getReader()
    for (;;) {
      const { value, done } = await reader.read()
      // Ended by the engine (replaced, stopped, paused, out of time):
      // whoever ended it says what happens next.
      if (stream.controller !== controller) return
      if (done) break
      silenceArm(stream, controller)
      stream.begun = true
      // Heard from again after an event: no stream that lets one event
      // through and then holds the rest.
      if (stream.delivered) streamHeard(stream)
      for (const event of events.feed(value)) streamEvent(stream, instance, event)
      if (events.retry !== null) stream.told = events.retry
    }
  } catch (error) {
    if (stream.controller !== controller) return
    // An event over the size the engine reads (wire.js): the response is
    // read no further, and the next opening would bring the same.
    if (error instanceof WireError) {
      ended = 'unreadable'
      report('a stream that cannot be read (closed, to be opened again)',
        { action: stream.key, why: error.message })
    }
    controller.abort()
  }
  if (events.retry !== null) stream.told = events.retry
  clearTimeout(stream.silence)
  stream.silence = null
  stream.controller = null
  stream.begun = false
  streamRetry(stream, ended)
}

function streamEvent(stream, instance, event) {
  if (event.event !== 'kissly') return
  let answer
  try { answer = answerRead(event.data) } catch (error) {
    report('an event that does not parse', String(error)); return
  }
  stream.delivered = true
  if (!stream.silentBefore) streamHeard(stream)
  // The call riding on the stream is taken off it while its answer is
  // applied: the answer's own js may replace the stream, and the call is
  // this answer's, not one replaced before its answer.
  const entry = riding(stream)
  stream.riding = null
  if (entry !== null) entry.stream = null
  const decision = receive(answer, 'stream', entry === null ? null : entry.call,
    { key: stream.key, instance })
  if (entry === null) return
  settle(entry, decision.resolve ? undefined : new NoReply(
    `action.${entry.call.op}: its stream was closed before its answer`, 'stream'))
  // A live call answered with the failure notice failed as any call
  // does: the server opened no stream and ended its answer. The call is
  // not sent again, and no stream of its key is opened again.
  if (decision.resolve && streams[stream.key] === stream && !stream.stopped && noticeOnly(answer))
    streamDrop(stream, entry.call)
  callsCheck()
}

// The framework's failure notice alone: one html item, its one element.
function noticeOnly(answer) {
  const [item, second] = answer.items
  if (item === undefined || second !== undefined || item.kind !== 'html') return false
  const markup = markupParse(item.text)
  const [top, other] = markup.tops
  return markup.document === null && top !== undefined && other === undefined &&
    dom.id(top) === failureId
}

function streamDrop(stream, call) {
  streamQuiet(stream)
  stream.stopped = true
  if (arrival.isOpen(state, stream.key)) state = arrival.closed(state, stream.key)
  remember(record.decisions, { via: 'stream', op: call.op, order: call.order, key: stream.key,
    reason: 'a live call answered with the notice: no stream opened' })
  liveNotice()
}

// How long before the stream is opened again (the numbers' reasons are
// beside them, at the top).
function streamWait(stream) {
  const told = stream.told === null ? options.retryMinMs :
    Math.min(Math.max(stream.told, options.retryMinMs), options.retryMaxMs)
  if (stream.failures === 0) return told
  const doubled = Math.min(options.backoffMaxMs,
    options.retryMinMs * 2 ** Math.min(stream.failures - 1, 30))
  const spread = 1 + (Math.random() * 2 - 1) * streamSpreadPercent / 100
  return Math.max(told, options.retryMinMs, doubled * spread)
}

// Ended (its lifetime, the server, a cut, a refusal for room, silence, an
// event that cannot be read): opened again with the same request, as a new
// instance, after streamWait. A request that ended as the server ends one,
// having given an event, worked; any other failed. A call riding on it
// waits through the retries until its time.
function streamRetry(stream, ended) {
  if (stream.stopped) return
  if (ended !== 'ended' || !stream.delivered) stream.failures++
  stream.silentBefore = ended === 'silent'
  liveNotice()
  if (arrival.isOpen(state, stream.key)) state = arrival.closed(state, stream.key)
  const entry = riding(stream)
  if (entry !== null && entry.expired) {
    settle(entry, new NoReply(
      `action.${entry.call.op}: no answer within ${options.replyBeginMs} ms`, 'stream'))
  }
  const wait = streamWait(stream)
  remember(record.waits, { key: stream.key, ended, failures: stream.failures, wait })
  stream.timer = setTimeout(() => {
    stream.timer = null
    stream.instance = streamOpened(stream.key, {})
    streamConnect(stream)
    callsCheck()
  }, wait)
  callsCheck()
}

const action = Object.freeze(Object.fromEntries(
  Object.keys(routes).map((name) => [name, (id, data) => {
  const request = requestOf(name, id, data)
  if (order >= orderMax) throw new RangeError('this page has made its last call')
  order += 1
  const { entry, promise } = callMake({ op: name, order, read: routes[name].read })
  // A page that is out of date opens no stream: its call of a live
  // action goes as any call, and is answered with the notice.
  if (routes[name].live && !state.outOfDate) streamOpen(name, request, { entry })
  else callPlain(entry, request)
  return promise
}])))

// The document's own action, by its address: the key of its stream.
function documentAction() {
  for (const [name, route] of Object.entries(routes)) {
    if (route.method !== 'GET') continue
    const pattern = route.path.replace(/[.*+?^${}()|[\]\\]/g, '\\$&').replace(':id', '[^/]+')
    if (new RegExp('^' + pattern + '$').test(location.pathname)) return name
  }
  return null
}

// --- the back/forward cache (section 5) ------------------------------------

// A page with an open request is kept out of the cache: its streams are
// closed as it goes in and opened again when it comes back.
function pageHide(event) {
  if (!event.persisted) return
  hidden = true
  for (const stream of Object.values(streams)) {
    if (stream.stopped) continue
    streamQuiet(stream)
    stream.paused = true
    if (arrival.isOpen(state, stream.key)) state = arrival.closed(state, stream.key)
  }
  callsCheck()
}

function pageShow(event) {
  if (!event.persisted) return
  hidden = false
  for (const stream of Object.values(streams)) {
    if (!stream.paused) continue
    stream.paused = false
    stream.instance = streamOpened(stream.key, {})
    streamConnect(stream)
  }
  callsCheck()
}

// --- the first fill --------------------------------------------------------

function fatal(error) {
  failed('this page could not start', error)
  const box = dom.createElement(document, 'div')
  dom.setAttribute(box, 'id', 'kissly-error')
  dom.setAttribute(box, 'role', 'alert')
  dom.textContentSet(box, `This page could not start: ${error.message ?? error}`)
  dom.prepend(dom.body(document), box)
}

// The answer script the server appended: the document's last node, or none
// (a script of that type anywhere else is not the server's).
function answerScriptFind() {
  const all = [...dom.querySelectorAllOf(document, 'script[type="kissly-answer"]')]
  const script = all.pop()
  if (script === undefined || dom.namespaceURI(script) !== htmlNamespace) return null
  for (let node = script; node !== dom.documentElement(document); node = dom.parentNode(node))
    if (dom.nextSibling(node) !== null) return null
  try { return answerScriptRead(dom.textContent(script)) } catch (error) {
    report('an answer script that does not parse', String(error)); return null
  }
}

// A navigation's js and signals pieces, in the order the render wrote
// them, each after the page is filled and drawn: its markup is the
// document, all of it in place before the engine runs, so these come after
// every markup piece whatever their place in the list
// (docs/internal/decision-render-writes-to-page.md, "The first load"). One
// that cannot be applied stops the rest, as in an answer.
function documentPiecesApply(items) {
  for (const [index, item] of items.entries()) {
    try { effectApply(item) } catch (error) {
      const what = `piece ${index + 1} of the document's ${items.length} js and signals ` +
        'pieces could not be applied; the pieces after it were not'
      failed(what, error)
      report(what, error instanceof PieceError ? error.message : String(error))
      return
    }
    redraw()
  }
}

function init() {
  const started = performance.now()
  try {
    const answer = answerScriptFind()
    answerScriptDone = true
    for (const line of reportsHeld.splice(0)) reportLine(line)
    if (answer === null) report('this document carries no answer script of the server\'s (no stamp: its calls are told it is out of date)', location.pathname)
    build = answer === null ? '' : answer.build
    state = arrival.initial(build)
    pageRead()
    ready = true
    // The document's js and signals items, once the page is filled.
    if (answer !== null) documentPiecesApply(answer.items)
    redraw()
    keptRun()
    remember(record.applyMs, performance.now() - started)
    dom.style(dom.documentElement(document)).visibility = ''
    if (development) unmarkedBraces(dom.body(document))
    if (answer !== null && answer.live) {
      const key = documentAction()
      const request = { url: location.pathname + location.search,
        init: { method: 'GET', headers: {}, credentials: 'same-origin', cache: 'no-store' } }
      if (key === null) report('a live document whose address no route takes', location.pathname)
      else streamOpen(key, request, { sum: answer.sum, ownsDocument: true })
    }
  } catch (error) {
    fatal(error)
    dom.style(dom.documentElement(document)).visibility = ''
  }
}

// Development: the markers of one html item as the server sent it, against
// the ones in the tree the browser made of it. One that is in the text and
// not in the tree is where a browser keeps no element or reads no markup
// (a tag the parser drops, such as a <caption> outside a table; the content
// of a <template>, which is no part of the page): its piece does nothing,
// and the page says which. Counted in the text by the forms the build
// writes; a visitor's text that spells an attribute's marker
// (`data-k-a-3=1`) is counted too, and reported as missing.
const markersWritten =
  /data-k-h-([a-z]+)="(\d{1,9})"|data-k-a-(\d{1,9})=1(?=[ >])|<!--k:(\d{1,9})-->/g
function markersMissing(text, tops) {
  const counts = new Map() // 'h:<event>:<id>' | 'a:<id>' | 't:<id>' -> how many
  const add = (key, by) => counts.set(key, (counts.get(key) ?? 0) + by)
  for (const match of text.matchAll(markersWritten)) {
    if (match[1] !== undefined) add(`h:${match[1]}:${match[2]}`, 1)
    else if (match[3] !== undefined) add(`a:${match[3]}`, 1)
    else add(`t:${match[4]}`, 1)
  }
  if (counts.size === 0) return
  for (const top of tops) {
    const walker = dom.createTreeWalker(
      document, top, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_COMMENT)
    for (let node = walker.currentNode; node !== null; node = walker.nextNode()) {
      if (dom.nodeType(node) === Node.COMMENT_NODE) {
        const id = node.data.startsWith('k:') ? markerId.exec(node.data.slice(2)) : null
        if (id !== null) add(`t:${id[1]}`, -1)
        continue
      }
      for (const attribute of dom.attributes(node)) {
        if (attribute.name.startsWith(handlerPrefix))
          add(`h:${attribute.name.slice(handlerPrefix.length)}:${attribute.value}`, -1)
        else if (attributeMarker.test(attribute.name))
          add(`a:${attributeMarker.exec(attribute.name)[1]}`, -1)
      }
    }
  }
  for (const [key, count] of counts) {
    if (count <= 0) continue
    const [kind, ...rest] = key.split(':')
    const id = rest.at(-1)
    const table = kind === 'h' ? handlers : kind === 'a' ? attrs : texts
    const what = kind === 'h' ? `the handler on${rest[0]}` :
      kind === 'a' ? 'the bound attribute' : 'the {{ }}'
    report('a marker the server sent is not in the page as the browser read it (its tag ' +
      'was dropped, or it is inside a <template>): its piece does nothing',
    `${what} ${id}${has(table, id) ? whereOf(table[id]) : ''}`)
  }
}

// Development: a {{ }} the build never marked stays text, looked for after
// each answer. A handler the build never marked is refused by the policy,
// which the browser reports.
function unmarkedBraces(top) {
  const walker = dom.createTreeWalker(document, top, NodeFilter.SHOW_TEXT)
  for (let node = walker.nextNode(); node !== null; node = walker.nextNode()) {
    const open = node.data.indexOf('{{')
    if (open >= 0 && node.data.indexOf('}}', open) > open)
      report('a {{ }} the build never marked (shown as text)', node.data.slice(open, open + 80))
  }
}

function policyViolation(event) {
  if (event.effectiveDirective === 'script-src-attr' ||
    (event.effectiveDirective === 'script-src-elem' && event.blockedURI === 'inline')) {
    report('markup with a handler the build never marked (the policy refused it)', {
      element: event.target instanceof Node ? dom.nodeName(event.target).toLowerCase() : null,
      sample: event.sample,
      directive: event.effectiveDirective })
  }
}

// Tests shorten the waiting policy, in development only.
const options = { replyBeginMs, silenceMs: streamSilenceMs, retryMinMs: streamRetryMinMs,
  retryMaxMs: streamRetryMaxMs, backoffMaxMs: streamBackoffMaxMs }

if (!second) {
  // Hidden until the first fill (client-light-state.md, "The first load").
  dom.style(dom.documentElement(document)).visibility = 'hidden'
  if (development)
    dom.addEventListener(document, 'securitypolicyviolation', policyViolation, true)
  for (const type of new Set(Object.values(handlers).map((entry) => entry.e)))
    dom.addEventListener(document, type, arriving, { capture: true, passive: true })
  // Handlers on markup the developer's own code adds, wired as soon as the
  // engine has a turn (and by `arriving` if an event comes first).
  new MutationObserver((mutations) => {
    for (const mutation of mutations) for (const node of mutation.addedNodes) wireTree(node)
  }).observe(document, { childList: true, subtree: true })
  addEventListener('pagehide', pageHide)
  addEventListener('pageshow', pageShow)
  if (dom.readyState(document) === 'loading')
    dom.addEventListener(document, 'DOMContentLoaded', init)
  else init()
  globalThis[mark] = true
  // A name of the page's, as `kissly` is: a handler, a signals script's
  // function and an answer's js all read it bare, and a page's own
  // `genId`, declared in any of them, is the one its code then means.
  globalThis.genId = genId
  globalThis.kissly = {
    action,
    genId,
    get ready() { return ready },
    debug: !development ? null : {
      record, options, pageId,
      value: (name) => store.get(name)?.value,
      state: () => structuredClone(state),
      build: () => build,
      windowEvents: () => [...windowEvents].sort(),
    },
  }
}

return { action };
})();
})();
