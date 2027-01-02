# Why there is so little error handling

**Most error handling cleans up after a half-done job. In Kissly no save is
left half done, so that code has nothing to do.** An action is saved whole or
not at all. What is left for you to write is what a person should be told.

## What you do not write

| Elsewhere you write | Here |
|---|---|
| A transaction, and a rollback in a `catch` | `handle` returns its writes. They are saved together, or none is |
| A `catch` around every query and save | One that fails ends the action. Nothing is saved |
| A check, at the save, that the row is still as you read it | One action at a time reads its rows and saves |
| A status code for each outcome | A name of your own, as `sold_out`, that `render` turns into words |
| A log line in each `catch`, so that you can find it later | A [record](failures.md) of what your code failed on, under the reference on the page |
| A `try` around the whole request, so that one bug does not stop the site | The server is a program apart from your code. When your code ends, it is started again |

**A `catch` you do not need does harm.** It turns a bug into an answer that
looks right, and an error you caught leaves no record. Let it fail.

## What you still write

- **What a person can cause is a status, never an error.** Sold out, name
  taken, not yours to change: `handle` returns the name, `render` writes the
  words. The build refuses a status that no `render` shows.
- **What must always be true is an `assert`.** When it is not, stopping is
  right: nothing wrong is saved ([rules](rules.md)).
- **What comes from outside may be broken.** `route` catches a body that is not
  JSON and returns `null`.
- **A worker can fail halfway**, because a payment or an email cannot be taken
  back. So a worker names the action that runs when it fails
  ([workers](workers.md)).
- **In the page, a call may get no answer.** Kissly shows a notice. Catch the
  call when you want words of your own
  ([when a call fails](after-a-write.md#when-a-call-fails)).

```ts
// [handle] .join_class
export function handle(ctx: HandleContext, db: WriteDb): string {
  const room = ctx.prefetched.room;
  if (!room) return "not_found";
  if (room.places_left === 0) return "full";
  db.execute("UPDATE rooms SET places_left = ?2 WHERE id = ?1", [ctx.id, room.places_left - 1], { rows: 1 });
  return "ok";
}
```

There is no `try` here, and nothing is missing. Two people who want the last
place cannot both get it. If the save fails, or changes another number of rows
than one, nothing is saved, and the page does not say that it was.

## The teapot: every page is 200

An old joke of the web is the status code 418, "I'm a teapot". We took the
point of it: **a code is no way to tell a person anything.** Nobody reads a
404. They read the page.

So every page Kissly sends has the code 200, also when something failed. It
says only "here is your answer". The page says what happened, in words. That
leaves one place to look instead of two that can disagree, and it is why you
never choose a code. (No 418 is sent either. A stored file may be a redirect
to where it is kept.)

When Kissly itself cannot do what was asked, it answers in the same way: a page
that says only what is known.

- Nothing was changed.
- It failed.
- It was saved, and this page could not be shown.

When the action had begun, the page carries a reference. The visitor sends it
to you, and `kissly failures` shows you why it failed.

## What this costs you

- **A program that calls your site, and a monitor, cannot go by the code.**
  They must read the answer. A monitor that only looks for 200 says "fine"
  while every action fails: let it look for a word of your own page
  ([on the internet](on-the-internet.md#when-something-is-wrong)).
- A proxy in front of your site still sends codes of its own, as a 502 when
  the server is down.
- A request too broken to read gets no answer: its connection is closed. One that
  is too large gets a page that says so, unless much of it is still being sent.
