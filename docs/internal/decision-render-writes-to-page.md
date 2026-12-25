# Decision: a render writes its answer on `page`, in order

**2026-12-25: Datastar was deleted from the framework; the project's own
browser engine replaced it.** A request without the engine is now always
a navigation.

## The owner's rulings (2026-12-24)

In the owner's words:

- "We want a lot of flexibility but we don't want to sacrifice order."
  One render may send any number of pieces; "the order you write them
  in is the order they stay in."
- On `return [html(...), signals(...), js(...)]`: "The array with
  called functions inside is just not a pattern seen often, it's
  confusing." "I think page has the best benefit if the methods push to
  a list that is kept in order. And gets rid of the array weirdness."
- "We don't care for many ways to do something as long as there is a
  clear primitive that is powerful."
- Placement: "We can probably assume if users want control over
  placement relative to html the html will be marked somehow before
  hand with ids classes and such"; the target is written in query
  selector syntax.
- On the name of the signals call, first written `page.set`: "I think I
  like page.sig better." It is the page script's own word for a signal
  (`sig name = value`), so the call that gives a signal a new value and
  the line that declares it read alike. `page.set` never shipped: it was
  renamed with no alias and no refusal of the old name.

## What a render writes on

```ts
// [render] .post_message
export function render(ctx: RenderContext, page: Page) {
  page.html(`<ul id="messages">${rows(ctx)}</ul>`);
  page.run("document.getElementById(id).scrollIntoView()", { id: `message-${ctx.id}` });
  page.sig({ draft: "" });
}
```

- `page.html(markup)`: markup put in place by its elements' ids.
- `page.html(markup, { append | prepend | before | after: selector })`:
  new markup placed relative to the one element the selector names
  (see "Placement").
- `page.remove(selector)`: that element removed.
- `page.sig(values)`: new values for signals (was `signals(values)`;
  first named `page.set`, renamed the same day, above).
- `page.run(code, values)`: code the browser runs in its turn (was
  `js(code, values)`).

The names are chosen, the owner's to change. Each call pushes one
piece onto one list (`packages/ts/src/items.ts`, `pageMake`); the
render returns nothing. The list is made fresh for each CALL and
sealed when the render returns (`pageSeal`): a call after that throws,
in the call's name. Each piece is one item of the handle answer, in
the order of the calls; placements and removals are item kinds 4 to 8
(protocol 23, `docs/guide/sidecar-protocol.md`).

Removed, with no alias: the returned string, the returned list, and
the SDK's exports `html`, `js` and `signals`. A render that returns a
value fails its request at run time, always (`dispatch.ts`, its words
say what to write instead); the build refuses it where it sees it.

A render that writes nothing fails its request, with a failure record:
an answer of no piece shows the visitor nothing and is always a
mistake. The build keeps its check that every status has a branch; it
adds no rule that each branch calls `page` (chosen: a branch may write
through a helper the build cannot follow, and the run time catches the
empty answer).

The limits are checked at the call that passes them, in the call's
name, nothing sent: `items_max` (16) pieces, `page_max` (130,320)
bytes of markup, and a whole document the only markup of its page. A
render that catches the throw does not get past it: the page stays
refused, and the request fails with that limit's words.

## What the build checks, and what it cannot see

The build refuses:

- `render_page_not_named`: a sidecar render whose second parameter is
  not named `page`. The client build reads `page.run(...)` and
  `page.sig(...)` by that name; a page under another name would send
  code it never compiled.
- `render_list_renamed`: an import of `html`, `js` or `signals` from
  the SDK, saying which call each is now.
- `client_render_returns_value`: a `return` of a value in the render's
  own body (not in a function inside it). `return;`, `return
  undefined` and `return void ...` pass, and so does a return of a
  call (`return helper(ctx, page)`), which may be a helper that writes
  and returns nothing.
- `client_selector_invalid`: a selector written as a literal
  (`page.remove("...")`, `page.html(m, { append: "..." })`) that no
  browser reads (`src/client_selector.zig`). The check is
  conservative: it refuses only what all three browsers refuse, so a
  selector it passes may still be one a browser does not take (Firefox
  alone refuses `:is(a]`), and inside brackets and parentheses it
  checks nothing, as CSS Syntax closes them at the end. Its cases are
  `packages/vectors/selector_vectors.json`, which the browser tests
  run in Chromium, Firefox and WebKit.
- The existing rules, now on `page.run` and `page.sig`: the code of
  `page.run` is compiled and its `values` named literally; a read's
  render may not `page.sig` a signal the browser's code assigns.

What it cannot see, and what catches it instead:

- A call that returns a value (`return helper(ctx)`): the run time.
- A helper given `page`: the build reads `page.run(...)` and
  `page.sig(...)` in every function of the file, by the receiver's
  name `page`, so a helper whose parameter is `page` is read. A helper
  that names it otherwise sends code the build never compiled, and the
  engine refuses it ("js code the build never compiled"). The read
  render's `page.sig` rule looks at the render's own body only.
- A branch that writes nothing: the run time.
- A selector that is not a literal, and whether a selector matches
  exactly one element: the engine, at the piece's turn.

## The order of an answer

The browser applies an answer's pieces in the order the render wrote
them, in one pass and one synchronous task
(`packages/client/src/engine.js`, `piecesApply`; the steps in that
order are `arrival.js`'s). After each markup piece the page is read
again from what it put in place (its handlers, its signals scripts, its
bindings), and after each piece the page is redrawn. So a `run` written
after a `sig` sees the page those values draw, and markup written after
a `run` is not there yet when its code runs. Before that pass the
engine still refuses the answer whole when its signals scripts cannot
stand together, now on the page as it is after each markup piece, not
only after the last.

What changed with it, on purpose:

- A signals script that one piece brings and a later piece of the same
  answer replaces keeps the values the first gave: the page is read
  after the first, the signal is live from then on, and a live signal is
  changed only by a `sig`.
- An answer's markup was put in place before its signals and code
  (the old rule 5 of "When an answer arrives" in
  `docs/plans/client-light-state.md`); that rule is gone.

## A piece that fails stops the answer

Chosen, the owner's to change. When a piece cannot be applied (a morph
throws, a signals piece holds a value that is not a signal's, a `run`'s
code throws or was never compiled by the build, a piece is not what the
server writes), the engine stops there: none of the later pieces is
applied, and it is reported (on the console, and in development on the
page) the same way for every kind of piece. Nothing that was applied is
undone. It replaced "reported, and the rest still applies": a later
piece was written assuming the earlier ones worked.

A `sig` that names a signal no script on the page declares is not set
and is said; it does not stop the answer (the page that called is not
the one whose signals the render named).

A stream's event that stopped leaves no sum (`arrival.unshown`): the
same render sent again is applied again, not taken for shown.

A `run` whose code returns a promise is not awaited: what follows an
`await` inside it runs after the answer, outside its order, and its
rejection is caught and reported.

## Placement

From the owner's ruling: markup that goes beside what is on the page
names the spot by a selector of an element the page marked. Chosen,
the owner's to change: the option object on `page.html`
(`{ append: selector }`, one key of `append`, `prepend`, `before`,
`after`), `remove` as its own call, and the names.

- The selector is read at the piece's turn, after the pieces before it
  are applied, with `querySelectorAll`: it must match exactly one
  element. None or several stops the answer there, saying how many
  (`packages/client/src/engine.js`, `placementApply`), as a piece that
  fails does.
- Markup placed whose element has an id already on the page stops the
  answer the same way: the page's ids are how markup finds its place,
  and two elements of one id would leave the next answer for it
  ambiguous.
- What a live stream draws stays its own (rule 2 of `arrival.js`,
  `placementAction`): a placement into a stream's element (or beside
  one, in a parent it drew) or a removal of it or of what holds one,
  from a call or another stream, is not applied, and it is reported;
  the answer goes on (chosen: the same as markup for a stream's element
  today). A stream's event that is not applied whole leaves no sum.
  What a stream places is not claimed for it: its next event draws its
  part again whole.
- A navigation's answer never places or removes: the document is the
  page whole, and there is nothing yet to place into. The server fails
  it before the commit, nothing applied, cause `items_unplaceable`
  (chosen over moving placements into the answer script: a placement
  in a page's first load is markup the render can write in place).
  Datastar's and other pages without the engine fail it as for a
  `sig` or `run` (`items_undeliverable`).
- A placement's markup counts toward `page_max` with the html pieces'.
  A selector is at most `selector_max` (256) bytes, no control byte.

## The first load

A navigation's answer is the document: its markup is the page the
browser loads and shows, as any server-rendered page. Its `sig` and
`run` pieces are carried in the document's inert answer script and
applied by the engine once it has read the page, in their written order,
each stopping the rest when it fails as in an answer. They come after
every markup piece whatever their place in the list, because all of a
document's markup is in place before any code of the page runs.

This settles a contradiction between two rules: "the order you write
them in is the order they stay in", and a first load that shows the
page the server rendered. The other way to keep the order on the first
load is to send an empty document and apply every piece, markup too,
in order after the engine loads. That gives up server-side rendering:
nothing shows until the script runs, and a page without the engine
shows nothing. So server-side rendering is kept, and the order holds
among the `sig` and `run` pieces and after all the markup. A render
that needs code to run before some markup is shown writes that markup
in a later answer, or writes it hidden and shows it from the code.

A whole document is `page.html(document)`, the only markup of its
page. A navigation to a page without the engine (a Datastar request,
a page with no engine script) cannot carry a `sig` or `run` piece: its
answer fails, nothing applied (`items_undeliverable`).
