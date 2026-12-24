// The build's table for the stand-in's pages (pages/), the file step 2's
// build generates for a project (docs/plans/client-travel.md, "What changes
// in the code", step 2). Made by the sixth experiment's build from the same
// pages, and the form page's entries (ids 10 and up) written to the shape
// that build gives; it is the fixture until the build generates it from
// pages/ itself. bundle.js joins it with the engine.
const development = true
const routes = {
  get_board: {"method":"GET","path":"/board","params":[],"live":true,"read":true},
  board_add: {"method":"POST","path":"/board/add","params":[],"live":false,"read":false},
  fail: {"method":"POST","path":"/fail","params":[],"live":false,"read":false},
  get_shop: {"method":"GET","path":"/shop","params":[],"live":false,"read":true},
  get_inventory: {"method":"GET","path":"/inventory","params":["filter"],"live":true,"read":true},
  get_shop_live: {"method":"GET","path":"/shop/live","params":[],"live":true,"read":true},
  buy: {"method":"POST","path":"/buy/:id","params":[],"live":false,"read":false},
  restock: {"method":"POST","path":"/restock","params":[],"live":false,"read":false},
  restyle_shop: {"method":"POST","path":"/shop/restyle","params":[],"live":false,"read":false},
  search: {"method":"GET","path":"/search","params":["q"],"live":false,"read":true},
  select_item: {"method":"GET","path":"/select/:id","params":[],"live":false,"read":true},
  get_items: {"method":"GET","path":"/items","params":["shape","n"],"live":false,"read":true},
  get_own_failure: {"method":"GET","path":"/own-failure","params":[],"live":false,"read":true},
  get_big: {"method":"GET","path":"/big","params":[],"live":false,"read":true},
  refresh_grid: {"method":"GET","path":"/big/grid","params":["n"],"live":false,"read":true},
  get_live_big: {"method":"GET","path":"/live-big","params":[],"live":true,"read":true},
  gone: {"method":"POST","path":"/gone","params":[],"live":false,"read":false},
  get_note: {"method":"GET","path":"/note","params":[],"live":false,"read":true},
  save_note: {"method":"POST","path":"/note/save","params":[],"live":false,"read":false},
  get_events: {"method":"GET","path":"/events","params":[],"live":false,"read":true},
  get_arrivals: {"method":"GET","path":"/arrivals","params":[],"live":false,"read":true},
  arrivals_bring: {"method":"GET","path":"/arrivals/bring","params":[],"live":false,"read":true},
  get_table: {"method":"GET","path":"/table","params":[],"live":false,"read":true},
  get_markers: {"method":"GET","path":"/markers","params":["part"],"live":false,"read":true},
  get_trusted: {"method":"GET","path":"/trusted","params":[],"live":false,"read":true},
  create_thing: {"method":"POST","path":"/thing/create/:id","params":[],"live":false,"read":false},
  get_edge: {"method":"GET","path":"/edge","params":["assign"],"live":false,"read":true},
  edge_answer: {"method":"GET","path":"/edge/answer","params":["which"],"live":false,"read":false},
  get_clobber: {"method":"GET","path":"/clobber","params":["shape","root"],"live":false,"read":true},
  clobber_swap: {"method":"GET","path":"/clobber/swap","params":[],"live":false,"read":true},
  clobber_document: {"method":"GET","path":"/clobber/document","params":[],"live":false,"read":true},
  get_clobber_live: {"method":"GET","path":"/clobber/live","params":["shape"],"live":true,"read":true},
  clobber_write: {"method":"POST","path":"/clobber/write","params":[],"live":false,"read":false},
}
const codes = {
  "window.__liveRuns = (window.__liveRuns || []).concat([v])": function (values) { const { v } = values;
window.__liveRuns = (window.__liveRuns || []).concat([v])
},
  "window.__order = (window.__order || []).concat([[document.getElementById(\"c\") ? document.getElementById(\"c\").textContent : null, kissly.debug.value(\"d\")]])": function (values) { const {  } = values;
window.__order = (window.__order || []).concat([[document.getElementById("c") ? document.getElementById("c").textContent : null, kissly.debug.value("d")]])
},
  "window.__edge = (window.__edge || []).concat([s])": function (values) { const { s } = values;
window.__edge = (window.__edge || []).concat([s])
},
  "window.__invRuns = (window.__invRuns || []).concat([tag])": function (values) { const { tag } = values;
window.__invRuns = (window.__invRuns || []).concat([tag])
},
  "window.__searchJs = (window.__searchJs || []).concat([q])": function (values) { const { q } = values;
window.__searchJs = (window.__searchJs || []).concat([q])
},
  "window.__jsIds = (window.__jsIds || []).concat([genId()])": function (values) { const {  } = values;
window.__jsIds = (window.__jsIds || []).concat([genId()])
},
  "document.getElementById(id).click()": function (values) { const { id } = values;
document.getElementById(id).click()
},
  "kissly.action.get_inventory(null, { filter: next })": function (values) { const { next } = values;
kissly.action.get_inventory(null, { filter: next })
},
  "window.__seen = (window.__seen || []).concat([[document.getElementById(\"e-message\").textContent, document.getElementById(\"later\") !== null]])": function (values) { const {  } = values;
window.__seen = (window.__seen || []).concat([[document.getElementById("e-message").textContent, document.getElementById("later") !== null]])
},
  "window.__lists = (window.__lists || []).concat([[...document.getElementById(\"places\").querySelectorAll(\"li, p\")].map((e) => e.textContent)])": function (values) { const {  } = values;
window.__lists = (window.__lists || []).concat([[...document.getElementById("places").querySelectorAll("li, p")].map((e) => e.textContent)])
},
  "throw new Error(why)": function (values) { const { why } = values;
throw new Error(why)
},
  "return Promise.reject(new Error(why))": function (values) { const { why } = values;
return Promise.reject(new Error(why))
},
}
const handlers = {
  0: { e: "input", t: "input", f: function ($ks, $kf, action, event) {
$ks.draft = this.value
} },
  1: { e: "input", t: "input", f: function ($ks, $kf, action, event) {
$ks.q = this.value
} },
  10: { e: "submit", t: "form", f: function ($ks, $kf, action, event) {
$kf.save()
} },
  11: { e: "input", t: "textarea", f: function ($ks, $kf, action, event) {
$ks.body = this.value
} },
  20: { e: "resize", t: "body", f: function ($ks, $kf, action, event) {
$ks.seen += 'resize:' + (this === window) + ' '
} },
  21: { e: "load", t: "body", f: function ($ks, $kf, action, event) {
$ks.seen += 'load:' + (this === window) + ' '
} },
  22: { e: "hashchange", t: "body", f: function ($ks, $kf, action, event) {
$ks.seen += 'hashchange:' + (this === window) + ' '
} },
  23: { e: "load", t: "img", f: function ($ks, $kf, action, event) {
$ks.seen += 'img-load:' + this.id + ' '
} },
  24: { e: "error", t: "img", f: function ($ks, $kf, action, event) {
$ks.seen += 'img-error:' + this.id + ' '
} },
  25: { w: "pages/form.js:50:20", e: "click", t: "button", f: function ($ks, $kf, action, event) {
$ks.seen += 'plain '; throw new Error('plain threw')
} },
  26: { e: "click", t: "button", f: async function ($ks, $kf, action, event) {
await null; $ks.seen += 'later '; throw new Error('later threw')
} },
  27: { e: "click", t: "a", f: function ($ks, $kf, action, event) {
$ks.seen += 'stay '; return false
} },
  30: { e: "submit", t: "form", f: function ($ks, $kf, action, event) {
$ks.q = 'submitted'
} },
  31: { e: "click", t: "button", f: function ($ks, $kf, action, event) {
$ks.q = 'submitted'
} },
  32: { e: "click", t: "button", f: function ($ks, $kf, action, event) {
window.__made = genId(); action.create_thing(window.__made, {})
} },
  40: { e: "load", t: "iframe", f: function ($ks, $kf, action, event) {
$ks.seen += 'load:' + this.id + ' '
} },
  41: { e: "focus", t: "input", f: function ($ks, $kf, action, event) {
$ks.seen += 'focus:' + this.id + ' '
} },
  42: { e: "click", t: "button", f: function ($ks, $kf, action, event) {
const frame = document.getElementById('frame').cloneNode(); frame.id = 'frame-copy'
const field = document.getElementById('field').cloneNode(); field.id = 'field-copy'
document.getElementById('place').append(frame, field); field.focus()
} },
  43: { e: "click", t: "button", f: function ($ks, $kf, action, event) {
action.arrivals_bring(null, {})
} },
  44: { e: "load", t: "img", f: function ($ks, $kf, action, event) {
$ks.seen += 'load:' + this.id + ' '
} },
}
const texts = {
  0: { k: "a", f: function ($ks, $kf) { return ($ks.draft) } },
  1: { k: "t", f: function ($ks, $kf) { return ($ks.note) } },
  2: { k: "t", f: function ($ks, $kf) { return ($ks.tick) } },
  3: { k: "t", f: function ($ks, $kf) { return ($ks.message) } },
  4: { k: "a", f: function ($ks, $kf) { return ($ks.q) } },
  5: { k: "t", f: function ($ks, $kf) { return ($ks.resultsFor) } },
  10: { k: "t", f: function ($ks, $kf) { return ($kf.left()) } },
  11: { k: "t", f: function ($ks, $kf) { return ($ks.message) } },
  12: { k: "a", f: function ($ks, $kf) { return ($ks.body) } },
  13: { k: "a", f: function ($ks, $kf) { return ($ks.sending || $ks.body.length === 0) } },
  14: { k: "a", f: function ($ks, $kf) { return ($ks.noteId) } },
  20: { w: "pages/form.js:53:14", k: "t", f: function ($ks, $kf) { return ($ks.seen) } },
  21: { k: "a", f: function ($ks, $kf) { return ($ks.seen) } },
  30: { k: "t", f: function ($ks, $kf) { return ($ks.q = 'set by a binding') } },
  31: { k: "t", f: function ($ks, $kf) { return ($ks.extra) } },
  32: { k: "a", f: function ($ks, $kf) { return ($ks.message) } },
  33: { k: "t", f: function ($ks, $kf) { return ($ks.q) } },
}
const attrs = {
  0: { n: "value", t: "input", b: false, p: [0] },
  1: { n: "value", t: "input", b: false, p: [4] },
  10: { n: "_content", t: "textarea", b: false, p: [12] },
  11: { n: "disabled", t: "button", b: true, p: [13] },
  12: { n: "href", t: "a", b: false, p: ["/n/",14,"/view"] },
  15: { n: "href", t: "a", b: false, p: ["/other/",14] },
  16: { n: "title", t: "p", b: false, p: ["seen: ",21] },
  20: { n: "class", t: "form", b: false, p: ["m-",32] },
}
const scripts = {
  0: { names: ["note", "draft"], first: ["", ""], functions: [], make: function ($ks, $kf, action) {

return {  }
} },
  1: { names: ["d"], first: ["before"], functions: [], make: function ($ks, $kf, action) {
return {  }
} },
  2: { names: ["tick"], first: [0], functions: [], make: function ($ks, $kf, action) {
return {  }
} },
  3: { names: ["message", "resultsFor", "q"], first: ["", "", ""], functions: [], make: function ($ks, $kf, action) {

return {  }
} },
  4: { names: ["seen"], first: [""], functions: [], make: function ($ks, $kf, action) {
return {  }
} },
  5: { names: ["noteId", "body", "message", "sending"], first: [null, null, "", false], functions: ["left", "save"], make: function ($ks, $kf, action) {
    function left() { return 20 - $ks.body.length; }
    async function save() {
      $ks.sending = true;
      try { await action.save_note(null, { body: $ks.body }); }
      finally { $ks.sending = false; }
    }
return { left, save }
} },
  6: { names: ["d"], first: ["other"], functions: [], make: function ($ks, $kf, action) {
return {  }
} },
  7: { names: ["extra"], first: ["e"], functions: [], make: function ($ks, $kf, action) {
return {  }
} },
}
export { development, routes, codes, handlers, texts, attrs, scripts }
