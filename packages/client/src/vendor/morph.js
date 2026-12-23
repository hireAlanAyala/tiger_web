// The swap: the morph of Datastar 1.0.5, copied (the owner: "as little
// changes as possible"). MIT, Copyright Star Federation: LICENSE.txt beside
// this file. Below the definitions that follow this header, the text is
// lines 291-826 of Datastar's patchElements.ts with its type
// annotations replaced by spaces (node's stripTypeScriptTypes, mode
// strip), so every line and column is the original's. The seven names those
// lines imported from the rest of Datastar are defined here with the values
// they have in 1.0.5 (engine/consts.ts, engine/csp.ts, utils/dom.ts,
// utils/text.ts); getElementId is copied from line 19 of the same file.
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
const getElementId = (el         )         => el.getAttribute('id') ?? ''

                     
                               
                                  
                            
                        
                                       
 
const morphOwnership = new WeakMap                               ()
export const setMorphOwnership = (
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
    let ancestor = node.parentElement;
    ancestor;
    ancestor = ancestor.parentElement
  ) {
    if (ancestor === ownContentRoot) return false
    if (morphOwnership.get(ancestor)) return true
  }
  return false
}

const aliasedIgnoreMorph = aliasify('ignore-morph')
const aliasedIgnoreMorphAttr = `[${aliasedIgnoreMorph}]`
export const morph = (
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
      oldElt.hasAttribute(aliasedIgnoreMorph) &&
      newContent.hasAttribute(aliasedIgnoreMorph)) ||
    (!ownContent && oldElt.parentElement?.closest(aliasedIgnoreMorphAttr))
  ) {
    return
  }

  const normalizedElt = DOCUMENT.createElement('div')
  normalizedElt.append(newContent)
  const outerCtx = ctx
  ctx = {
    idMap: new Map(),
    idElements: new Map(),
    persistentIds: new Set(),
    pantry: DOCUMENT.createElement('div'),
    ownContentRoot: ownContent ? oldElt : undefined,
  }
  ctx.pantry.hidden = true
  DOCUMENT.body.insertAdjacentElement('afterend', ctx.pantry)

  try {
    const duplicateIds = new Set        ()

    // Computes the set of IDs that persist between the two contents excluding duplicates
    const oldIdElements = [...oldElt.querySelectorAll('[id]')].filter(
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

    const newIdElements = [...normalizedElt.querySelectorAll('[id]')].filter(
      (el) => !hasOwnedAncestor(el),
    )
    for (const elt of newIdElements) {
      const id = getElementId(elt)
      if (ctx.persistentIds.has(id)) {
        duplicateIds.add(id)
      } else if (ctx.idElements.get(id)?.tagName === elt.tagName) {
        ctx.persistentIds.add(id)
      }
    }

    for (const id of duplicateIds) {
      ctx.persistentIds.delete(id)
    }

    const parent = mode === 'outer' ? oldElt.parentElement  : oldElt
    populateIdMapWithTree(parent, oldIdElements)
    populateIdMapWithTree(normalizedElt, newIdElements)

    morphChildren(
      parent,
      normalizedElt,
      mode === 'outer' ? oldElt : null,
      oldElt.nextSibling,
    )
  } finally {
    ctx.pantry.remove()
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
  insertionPoint ??= oldParent.firstChild

  // run through all the new content
  for (const newChild of newParent.childNodes) {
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
            cursor = cursor.nextSibling
            removeNode(tempNode)
          }
        }
        morphNode(bestMatch, newChild)
        insertionPoint = bestMatch.nextSibling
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
      while ((current = current.parentNode           )) {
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
      insertionPoint = movedChild.nextSibling
      continue
    }

    // This performs the action of inserting a new node while handling situations where the node contains
    // elements with persistent IDs and possible state info we can still preserve by moving in and then morphing
    if (ctx.idMap.has(newChild)) {
      // node has children with IDs with possible state so create a dummy elt of same type and apply full morph algorithm
      const namespaceURI = (newChild           ).namespaceURI
      const tagName = (newChild           ).tagName
      const newEmptyChild =
        namespaceURI && namespaceURI !== 'http://www.w3.org/1999/xhtml'
          ? DOCUMENT.createElementNS(namespaceURI, tagName)
          : DOCUMENT.createElement(tagName)
      oldParent.insertBefore(newEmptyChild, insertionPoint)
      morphNode(newEmptyChild, newChild)
      insertionPoint = newEmptyChild.nextSibling
    } else {
      // optimization: no id state to preserve so we can just insert a clone of the newChild and its descendants
      const newClonedChild = DOCUMENT.importNode(newChild, true) // importNode to not mutate newParent
      oldParent.insertBefore(newClonedChild, insertionPoint)
      insertionPoint = newClonedChild.nextSibling
    }
  }

  // remove any remaining old nodes that didn't match up with new content
  while (insertionPoint && insertionPoint !== endPoint) {
    const tempNode = insertionPoint
    insertionPoint = insertionPoint.nextSibling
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
  let nextSibling = node.nextSibling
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
      nextSibling = nextSibling.nextSibling

      // If there are two future soft matches, block soft matching for this node to allow
      // future siblings to soft match. This is to reduce churn in the DOM when an element
      // is prepended.
      if (siblingSoftMatchCount >= 2) {
        bestMatch = undefined
      }
    }

    cursor = cursor.nextSibling
  }

  return bestMatch || null
}

// Non-element nodes have no `tagName`; only elements need an ID comparison.
const isSoftMatch = (oldNode      , newNode      )          =>
  oldNode.nodeType === newNode.nodeType &&
  (oldNode           ).tagName === (newNode           ).tagName &&
  // If oldElt has an `id` with possible state and it doesn’t match newElt's ID then avoid morphing.
  // We'll still match an anonymous node with an IDed newElt, though, because if it got this far,
  // its not persistent, and new nodes can't have any hidden state.
  (oldNode.nodeType !== 1 ||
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
      node.parentNode?.removeChild(node)
}

// Moves an element before another element within the same parent.
// Uses the proposed `moveBefore` API if available (and working), otherwise falls back to `insertBefore`.
// This is essentially a forward-compat wrapper.
const moveBefore = (parentNode      , node      , after             )       => {
  if ('moveBefore' in parentNode) {
    const moveableParent = parentNode            
                                                          
     
    try {
      moveableParent.moveBefore(node, after)
      return
    } catch {
      // moveBefore throws when the nodes do not share a root, such as when
      // morphing a detached subtree. Fall back to the traditional move.
    }
  }
  parentNode.insertBefore(node, after)
}

const aliasedPreserveAttr = aliasify('preserve-attr')

// syncs the oldNode to the newNode, copying over all attributes and
// inner element state from the newNode to the oldNode
const morphNode = (
  oldNode      , // root node to merge content into
  newNode      , // new content to merge
)       => {
  const type = newNode.nodeType

  // if is an element type, sync the attributes from the
  // new node into the new node
  if (type === 1 /* element type */) {
    const oldElt = oldNode           
    const newElt = newNode           
    const ownership =
      oldElt === ctx.ownContentRoot ? false : morphOwnership.get(oldElt)
    if (ownership === true) return oldNode
    const shouldScopeChildren = oldElt.hasAttribute('data-scope-children')
    const rocketHost = oldElt.hasAttribute('data-rocket-host')
    if (
      oldElt.hasAttribute(aliasedIgnoreMorph) &&
      newElt.hasAttribute(aliasedIgnoreMorph)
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
      (newNode               ).getAttribute(aliasedPreserveAttr) ?? ''
    ).split(' ')

    const updateElementProp = (
      oldElt         ,
      newElt         ,
      name        ,
    )          => {
      const newEltHasAttr = newElt.hasAttribute(name)
      if (
        oldElt.hasAttribute(name) !== newEltHasAttr &&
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
      const newValue = newElt.getAttribute('value')
      if (
        oldElt.getAttribute('value') !== newValue &&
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

    for (const { name, value } of newElt.attributes) {
      if (
        oldElt.getAttribute(name) !== value &&
        !preserveAttrs.includes(name)
      ) {
        oldElt.setAttribute(name, value)
      }
    }

    // Create a static copy, so we can iterate forward safely as we remove attributes
    for (const { name } of Array.from(oldElt.attributes)) {
      if (!newElt.hasAttribute(name) && !preserveAttrs.includes(name)) {
        oldElt.removeAttribute(name)
      }
    }

    if (shouldDispatchPropChangeEvent) {
      const dispatchElt =
        oldElt instanceof HTMLOptionElement ? oldElt.closest('select') : oldElt
      dispatchElt?.dispatchEvent(
        new Event(DATASTAR_PROP_CHANGE_EVENT, { bubbles: true }),
      )
    }

    // Preserve the scope marker even if the incoming markup doesn't carry it.
    if (shouldScopeChildren && !oldElt.hasAttribute('data-scope-children')) {
      oldElt.setAttribute('data-scope-children', '')
    }

    if (rocketHost && !oldElt.hasAttribute('data-rocket-host')) {
      oldElt.setAttribute('data-rocket-host', '')
    }
    if (ownership === 'children') return oldNode

    if (
      oldElt instanceof HTMLTemplateElement &&
      newElt instanceof HTMLTemplateElement
    ) {
      oldElt.innerHTML = createHTML(newElt.innerHTML)
    } else if (!oldElt.isEqualNode(newElt)) {
      morphChildren(oldElt, newElt)
    }

    if (shouldScopeChildren) {
      oldElt.dispatchEvent(
        new CustomEvent(DATASTAR_SCOPE_CHILDREN_EVENT, { bubbles: false }),
      )
    }
  }

  if (type === 8 /* comment */ || type === 3 /* text */) {
    if (oldNode.nodeValue !== newNode.nodeValue) {
      oldNode.nodeValue = newNode.nodeValue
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
        current = current.parentElement
      }
    }
  }
}
