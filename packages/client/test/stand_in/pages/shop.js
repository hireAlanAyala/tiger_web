// A page that is not live with a live part, the inventory, which the live
// operation get_inventory draws once it is called; and the writes and reads
// that answer beside it.
import { esc } from '../../../../ts/src/types.ts'
import { html, js, signals } from '../../../../ts/src/items.ts'
import { engineElement } from './head.js'

export function inventoryMarkup(inventory, filter, drawnBy) {
  const items = inventory.items.filter((item) => item.name.includes(filter))
  const mark = drawnBy === '' ? '' : ` data-drawn-by="${drawnBy}"`
  return `<ul id="inventory" data-filter="${esc(filter)}" data-version="${inventory.version}"${mark}>` +
    items.map((item) => `<li id="item-${esc(item.id)}"><span id="qty-${esc(item.id)}">${item.qty}</span> ${esc(item.name)}</li>`).join('') +
    '</ul>'
}

export function render(ctx) {
  return `<!DOCTYPE html>
<html>
<head>${engineElement}<meta charset="utf-8"><title>Shop</title></head>
<body>
<script type="kissly">
  sig message = "";
  sig resultsFor = "";
  sig q = "";
</script>
<section id="shop-main" class="v1">
  <h2 id="shop-h">Shop</h2>
  ${inventoryMarkup(ctx.prefetched.inventory, '', 'page')}
  <p id="shop-message"><!--k:3--><!--/k--></p>
</section>
<p id="buy-note">none</p>
<input id="q" data-k-h-input="1" value="" data-k-a-1>
<p id="results-for"><!--k:5--><!--/k--></p>
<ul id="results"></ul>
<div id="detail">none</div>
</body>
</html>`
}

// The filter `replace` answers with a js item that calls the operation
// again with the filter `a`: the stream is replaced while the engine is
// still reading the events of the chunk that brought it.
// A second live operation that draws the element the inventory is inside:
// two live operations nested (client-travel.md, "Chosen here").
export function renderShopLive(ctx) {
  const inventory = ctx.prefetched.inventory
  return [html(`<section id="shop-main" class="live" data-drawn-by="shop-live" data-version="${inventory.version}">
  <h2 id="shop-h">Shop live</h2>
  ${inventoryMarkup(inventory, '', 'shop-live')}
  <p id="shop-message"><!--k:3--><!--/k--></p>
</section>`)]
}

export function renderInventory(ctx) {
  const filter = ctx.prefetched.filter
  const items = [
    html(inventoryMarkup(ctx.prefetched.inventory, filter, '')),
    js('window.__invRuns = (window.__invRuns || []).concat([tag])', { tag: ctx.prefetched.inventory.version + ':' + filter }),
  ]
  if (filter === 'replace') items.push(js('kissly.operation.get_inventory(null, { filter: next })', { next: 'a' }))
  return items
}

// A write whose render sends markup for an element inside the live part
// (not applied, rule 2), markup beside it, and a signal.
export function renderBuy(ctx) {
  const item = ctx.prefetched.item
  return [
    html(`<li id="item-${esc(item.id)}" data-drawn-by="buy"><span id="qty-${esc(item.id)}">${item.qty}</span> ${esc(item.name)} (bought)</li>`),
    html(`<p id="buy-note">Bought ${esc(item.name)}: ${item.qty} left</p>`),
    signals({ message: 'Bought ' + item.name }),
  ]
}

// Markup for the live part's own element.
export function renderRestock(ctx) {
  return [html(inventoryMarkup(ctx.prefetched.inventory, '', 'restock')), signals({ message: 'Restocked' })]
}

// Markup for an element that holds the live part, with a place for it or
// without one.
export function renderRestyle(ctx) {
  const keep = ctx.prefetched.keep
  return [html(`<section id="shop-main" class="v2" data-drawn-by="restyle">
  <h2 id="shop-h">Shop v2</h2>
  ${keep ? '<ul id="inventory" data-drawn-by="restyle"><li>stale copy</li></ul>' : ''}
  <p id="shop-message"><!--k:3--><!--/k--></p>
</section>`)]
}

export function renderSearch(ctx) {
  const q = ctx.prefetched.q
  return [
    html(`<ul id="results" data-q="${esc(q)}">${ctx.prefetched.hits.map((hit) => `<li>${esc(hit)}</li>`).join('')}</ul>`),
    signals({ resultsFor: q }),
    js('window.__searchJs = (window.__searchJs || []).concat([q])', { q }),
  ]
}

export function renderSelect(ctx) {
  return [html(`<div id="detail" data-id="${esc(ctx.id)}">Item ${esc(ctx.id)}</div>`)]
}
