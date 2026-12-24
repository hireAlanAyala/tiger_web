# Decision: a render writes its answer on `page`, in order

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

## The order of an answer

The browser applies an answer's pieces in the order the render wrote
them, in one pass and one synchronous task
(`packages/client/src/engine.js`, `piecesApply`; the steps in that
order are `arrival.js`'s). After each markup piece the page is read
again from what it put in place (its handlers, its signals scripts, its
bindings), and after each piece the page is redrawn. So a `run` written
after a `set` sees the page those values draw, and markup written after
a `run` is not there yet when its code runs. Before that pass the
engine still refuses the answer whole when its signals scripts cannot
stand together, now on the page as it is after each markup piece, not
only after the last.

What changed with it, on purpose:

- A signals script that one piece brings and a later piece of the same
  answer replaces keeps the values the first gave: the page is read
  after the first, the signal is live from then on, and a live signal is
  changed only by a `set`.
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

A `set` that names a signal no script on the page declares is not set
and is said; it does not stop the answer (the page that called is not
the one whose signals the render named).

A stream's event that stopped leaves no sum (`arrival.unshown`): the
same render sent again is applied again, not taken for shown.

A `run` whose code returns a promise is not awaited: what follows an
`await` inside it runs after the answer, outside its order, and its
rejection is caught and reported.

## The first load

A navigation's answer is the document: its markup is the page the
browser loads and shows, as any server-rendered page. Its `set` and
`run` pieces are carried in the document's inert answer script and
applied by the engine once it has read the page, in their written order,
each stopping the rest when it fails as in an answer. They come after
every markup piece whatever their place in the list, because all of a
document's markup is in place before any code of the page runs.
