// The build's table for the stand-in's pages (pages/), the file step 2's
// build generates for a project (docs/plans/client-travel.md, "What changes
// in the code", step 2). Made by the sixth experiment's build from the same
// pages, and the form page's entries (ids 10 and up) written to the shape
// that build gives; it is the fixture until the build generates it from
// pages/ itself. bundle.js joins it with the engine.
export const development = true
export const routes = {
  get_board: {"method":"GET","path":"/board","params":[],"live":true,"read":true},
  board_add: {"method":"POST","path":"/board/add","params":[],"live":false,"read":false},
  fail: {"method":"POST","path":"/fail","params":[],"live":false,"read":false},
  get_shop: {"method":"GET","path":"/shop","params":[],"live":false,"read":true},
  get_inventory: {"method":"GET","path":"/inventory","params":["filter"],"live":true,"read":true},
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
  get_table: {"method":"GET","path":"/table","params":[],"live":false,"read":true},
}
export const codes = {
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
  "kissly.operation.get_inventory(null, { filter: next })": function (values) { const { next } = values;
kissly.operation.get_inventory(null, { filter: next })
},
}
export const handlers = {
  0: function ($ks, $kf, operation, event) {
$ks.draft = this.value
},
  1: function ($ks, $kf, operation, event) {
$ks.q = this.value
},
  10: function ($ks, $kf, operation, event) {
$kf.save()
},
  11: function ($ks, $kf, operation, event) {
$ks.body = this.value
},
  20: function ($ks, $kf, operation, event) {
$ks.seen += 'resize:' + (this === window) + ' '
},
  21: function ($ks, $kf, operation, event) {
$ks.seen += 'load:' + (this === window) + ' '
},
  22: function ($ks, $kf, operation, event) {
$ks.seen += 'hashchange:' + (this === window) + ' '
},
  23: function ($ks, $kf, operation, event) {
$ks.seen += 'img-load:' + this.id + ' '
},
  24: function ($ks, $kf, operation, event) {
$ks.seen += 'img-error:' + this.id + ' '
},
  25: function ($ks, $kf, operation, event) {
$ks.seen += 'plain '; throw new Error('plain threw')
},
  26: async function ($ks, $kf, operation, event) {
await null; $ks.seen += 'later '; throw new Error('later threw')
},
  27: function ($ks, $kf, operation, event) {
$ks.seen += 'stay '; return false
},
}
export const texts = {
  0: function ($ks, $kf) { return ($ks.draft) },
  1: function ($ks, $kf) { return ($ks.note) },
  2: function ($ks, $kf) { return ($ks.tick) },
  3: function ($ks, $kf) { return ($ks.message) },
  4: function ($ks, $kf) { return ($ks.q) },
  5: function ($ks, $kf) { return ($ks.resultsFor) },
  10: function ($ks, $kf) { return ($kf.left()) },
  11: function ($ks, $kf) { return ($ks.message) },
  12: function ($ks, $kf) { return ($ks.body) },
  13: function ($ks, $kf) { return ($ks.sending || $ks.body.length === 0) },
  14: function ($ks, $kf) { return ($ks.noteId) },
  20: function ($ks, $kf) { return ($ks.seen) },
}
export const attrs = {
  0: {"n":"value","b":false,"p":[0]},
  1: {"n":"value","b":false,"p":[4]},
  10: {"n":"_content","b":false,"p":[12]},
  11: {"n":"disabled","b":true,"p":[13]},
  12: {"n":"href","b":false,"p":["/n/",14,"/view"]},
}
export const scripts = {
  0: { names: ["note", "draft"], first: ["", ""], functions: [], make: function ($ks, $kf, operation) {

return {  }
} },
  1: { names: ["d"], first: ["before"], functions: [], make: function ($ks, $kf, operation) {
return {  }
} },
  2: { names: ["tick"], first: [0], functions: [], make: function ($ks, $kf, operation) {
return {  }
} },
  3: { names: ["message", "resultsFor", "q"], first: ["", "", ""], functions: [], make: function ($ks, $kf, operation) {

return {  }
} },
  4: { names: ["seen"], first: [""], functions: [], make: function ($ks, $kf, operation) {
return {  }
} },
  5: { names: ["noteId", "body", "message", "sending"], first: [null, null, "", false], functions: ["left", "save"], make: function ($ks, $kf, operation) {
    function left() { return 20 - $ks.body.length; }
    async function save() {
      $ks.sending = true;
      try { await operation.save_note(null, { body: $ks.body }); }
      finally { $ks.sending = false; }
    }
return { left, save }
} },
  6: { names: ["d"], first: ["other"], functions: [], make: function ($ks, $kf, operation) {
return {  }
} },
}
