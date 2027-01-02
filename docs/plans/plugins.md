# Plugins: whole features, copied in

An idea of the owner's, 2026-12-29: people share whole features as open source,
actions and settings and all, and somebody else takes one in: sign-in with
Google, a health page. Some are official, some are the community's. They are what
people want to have and what we do not promise to keep stable. Being
explored since 2026-12-29 (owner: now, not after the first outside person).

**Tried by hand on 2026-12-29** (`plugins/DESIGN.md` in the owner's folder of
designs): sign-in with a mailed code, sign-in with Google (against a stand-in
only) and an activity log, each copied into two applications, with `check`
passing in both. The answer it came to, approved by the owner the same day: **a folder
and a page of words, and no command.** The build already told of a missing table,
a missing file, and an action, address or table whose name is taken. Five rules
for the author do the rest:

1. ~~Every file begins with the plugin's name~~, so that a copy writes over nothing.
   **Since 2027-01-01 (owner): a plugin is a folder, `plugins/<name>/`, and its actions
   begin with its name, which the build holds.** The files inside need no prefix, and
   its actions are written as the application's are (`plugins-in-zig.md`). What is
   below about files in `src/` is how it was before.
2. What is the application's is one file that the plugin asks for and does not
   bring, so that the build refuses until it is written.
3. A choice that matters has no value until the person writes one.
4. Its tests come with it.
5. The first line of each file says its origin and version, and the database it
   is written for, which is SQLite. The author keeps a list of faults by version.

Approved with it: the files `PLUGIN.md`, `FAULTS.md`, `tables.sql`, `src/`,
`tests/`, `yours/`, and the first line `// from: activity-log 1, for Kissly
0.1.0, SQLite, 2026-12-29`. Sign-in with a mailed code is the first official one, once
the shop's is mended.

**Asked by the owner: a phase that sets a plugin up?** Recommended against, not
ruled. Its parts have a place each: the choices are in the plugin's `yours` file,
its first rows in its migration, and a key or address it cannot do without is
asked for at the top of its file, which runs once, before any request
(`if (!process.env.MAIL_KEY) throw new Error("MAIL_KEY is not set")`). A start
that fails there changes no table (`../internal/decision-start-order.md`). Seen
in the trial and to be looked into: under `dev` a migration was applied before
such a refusal.

**A gap of ours it found: the example shop's sign-in sends no mail, and counts
wrong guesses by address, so that a stranger can lock an owner out.** Our guide
says not to do the second. The shop is to follow the guide before anybody copies
from it.

## Ruled by the owner, 2026-12-29

- **The code is copied into the project, as C libraries are.** No package
  manager and no dependency that changes by itself. From then on it is the
  project's own code.
- **So we are not in charge of updates.** Whoever took a plugin in brings it
  forward: they take what they want of a newer one, and write their own
  migration for the tables.
- **A plugin may leave the work to the service it speaks to**, where that service
  does it well, in place of holding it in the application.

- **Plugins are written in Zig only**, whatever language the application is in:
  one language is what lets people pass them round, and everybody has an AI
  that writes Zig. It waits for Zig to do all that TypeScript does.
- **A phase of an action that fails never stops the server.** So Zig actions run
  outside the server, as TypeScript's do. The owner's condition: that process
  shares the processors with the others. So:
  - there is **one** such process for all Zig actions, the application's and
    every plugin's, never one for each plugin;
  - it sleeps when it has nothing to do (being built, `sleep-not-look`);
  - it grows out of `src/zig_sidecar.zig`, which speaks the protocol already
    but answers with a fixed page: running real actions in it, and replay, are
    what is missing. What it costs beside Node on two processors is to be
    measured before it is built.
- **Code that runs once can be run again** and leaves the same thing.
- **A plugin may bring its own pages**: plain HTML with our small client. Nobody
  expects them to look like the rest of the application.
- **What TigerBeetle does better is copied from it, the file as it is, and then
  changed in small edits** (said of the processes; it holds for all of the core).

## Written for SQLite (owner, 2026-12-31)

**A plugin is written for SQLite. Whoever uses another database changes their own
copy.** SQLite is what a Kissly project has unless it chooses another, and the
copy is the project's code: an AI rewrites its SQL.

- **For the author:** write the SQL that is best in SQLite. Do not hold back for
  a database you do not use, and bring no second version of `tables.sql` or of a
  query. The word `SQLite` in each file's first line tells whoever changes the copy
  what it is changed from.
- **For whoever changes a copy:** the plugin's tests come with it, and say what
  still has to be true. Those that read a table hold SQL too, and change with it.
- **For us, once there is a second database:** a plugin rests on what Kissly
  promises, not on its SQL alone: saves go one at a time, and an action that
  fails saves nothing. "At most ten codes an hour" is a count and then an insert:
  if two saves ran at once, both would pass the count, and the tests might not
  show it. So every database adapter has to keep those promises, and prove it
  (`../internal/decision-database-adapter.md`).

Turned down: a layer that hides which database it is, and a rule that authors
write only SQL that other databases take too. Nothing could check such a rule.

## The folder (built 2027-01-01)

**A plugin is a folder in the project's `plugins/`, and the build reads it as it
reads `src/`.** For a project in Zig. Nothing is registered, and no command was
added. It replaces the `src/` and `yours/` folders of 2026-12-29 above: a
plugin's actions are in the folder itself, and the file the person writes is
`yours.zig` beside them.

- Every action, worker and cron begins with the folder's name. The build refuses
  any other (`src/annotation_plugins.zig`).
- `check` plays `plugins/<name>/tests/` after `tests/` (`src/check_folders.zig`).
- A list of steps is played by its name, whichever folder it is in: an
  application's test signs in with the plugin's. Two of one name are refused.
- Work that was never done when a plugin is deleted is named by the next start,
  and skipped. Work that was done is not mentioned.
- The reference is `src/testdata/plugin_hello/`, which
  `src/project_tests_plugins.zig` takes into a project and out again.

Plugins in an application of another language wait (owner, 2027-01-01).

## What they are for (owner, 2026-12-31)

**"Need a function? Use a package. Need a service? Use its API. Want a whole feature you
can change? Copy a plugin."** Plugins are optional: people always have their language's
packages and any API. A feature that needs its own tables and its own pages, such as
comments or a blog, is what a plugin is for.

## The order it is built in

Each waits for the one above. **Where it stands in the whole: `roadmap.md`** (owner,
2027-01-01: after Rust, the foundation, for applications in Zig only; then Blood).

- [x] Actions written in Zig make pages and save.
- [x] They run in a live server, in a process of their own that **sleeps when it
  has nothing to do** (#256).
- [x] Workers and crons in Zig.
- [ ] A plugin is a folder the build finds: the foundation (`plugins-in-zig.md`).
- [ ] The adapter kit passes on Zig. All but the benchmark rule and "everything". Every adapter is held to the same rule about
  sleeping: with no work it uses next to no processor, and still answers the
  next call.
- [ ] **A Zig plugin inside a TypeScript application**, tried from end to end. It
  waits for many languages in one project, which is on hold
  (`many-languages.md`).
- [ ] **The build reads each plugin file's first line** (owner, 2027-01-02: "Do we require the
  kissly version in plugins and adapters", then "Yes" to this). Today nothing reads
  `// from: comments 1, for Kissly 0.1.0, SQLite, 2026-12-29`.
  - Missing, or not of that form: refused, and the error shows the line to write. It is what a
    person holds against the author's `FAULTS.md`. `yours.zig` is the project's own and has none.
  - Another Kissly than `version` in `.framework`, or another database than the project's: said
    once for a plugin, and not refused. The copy is the developer's, and the build and its tests
    say what broke.
  - An adapter is held already: it states its protocol in READY, and the server refuses another.
    What one from outside states, and the build refuses, is in `todo.md`, "Keeping adapters alive".
- [ ] Sign-in with a mailed code: the first official plugin.
- [ ] Sign-in with a passkey, and with Google.
- [ ] Checkout, as designed below.
- [x] The guide's page, for whoever copies one in and whoever writes one
  (`../guide/plugins.md`). It grows with the first official plugin.

**When the Zig process starts.** Proposed: only when the project has an action
written in Zig. It is light enough for everybody to have (0.7 MB of its own when
idle, where Node has 34 MB), but a process that is not there cannot fail.

## How a plugin meets the application

**Through its addresses, its actions and its tables; never through a function
that both call.** The build finds a copied action as it finds any other: the
person registers nothing. A page of the application shows a plugin's part by
asking for it:

```html
<body onload="action.comments_show(${post.id}, {})">
  <div id="comments"></div>
```

This is what should let a plugin in Zig serve an application in TypeScript.

A plugin that has to touch every action, such as an activity log or teams,
cannot do so from outside. It brings a test that lists the actions it does not
cover yet.

**Every plugin's guide has one shape**, on one page: what it needs; copy it in;
make the choices; connect it to your pages; see it work; what it does not do.

**What is copied and what is not** (proposed). A feature is copied, as people
want to change it. A hard and stable part, such as encryption or reading an
image, is not: nobody should edit their own copy of that. The weak side of
copying is a security fault that nobody hears of. Later, once people do share
plugins, `kissly check` could hold each file's first line against the author's
list of faults, and warn.

## Checkout: the design of the first version

One payment for one order, on Stripe's own page. Written down 2026-12-31, not
built.

**What the person fills in:** the currency, and a view that says what an order costs,
read from their own tables. The key and the site's address are given to the server. Stripe's check of a business takes the longest; a test key works
before it.

**What happens:**

1. An action saves the payment as `opening`, with its price fixed. An order has
   one open payment at most.
2. A worker asks Stripe for a payment page, with a key that makes asking twice
   the same as asking once.
3. The buyer pays there and comes back.
4. A worker asks Stripe. **Only Stripe's answer makes a payment `paid`**, never
   the buyer's return.
5. A cron asks about every payment still open, for buyers who never come back.

**What it must get right:**

- [ ] No answer from Stripe is shown as "we do not know yet", not as a failure.
- [ ] A bank payment that takes days stays `waiting`: a finished page is not
  a paid one.
- [ ] Paid after the order was cancelled: shown to the staff as money owed back.
- [ ] A live key together with a `localhost` address stops the start.
- [ ] With a test key, every page of it says TEST in large letters.

**Not in it:** subscriptions, which are a plugin of their own, and refunds, which
the staff make at Stripe.

**The webhook follows our recipe "Ask, don't trust"** (owner, 2026-12-31;
`site/docs/recipes/ask-dont-trust.md`). The plugin brings the action that receives
Stripe's message. The message is only a reason to ask Stripe, so it needs no
signature. Connecting it at Stripe is optional: the cron finds every payment
without it, only later. Stripe's own guide says webhooks are required, and
`PLUGIN.md` says why this one works without. Kissly answers 200 even when an action
failed, so Stripe would not send again; the cron covers that too.

**What Stripe asks of a plugin** (read 2026-12-31, in their
[page on plugins](https://docs.stripe.com/stripe-apps/plugins/decide-migration)):

- [ ] It may not ask for the account's secret key. Ours takes a restricted key
  (`rk_`), which the person makes with only the rights it needs, and refuses `sk_`.
- [ ] Stripe would rather have such a key come from an app of its own, a "Stripe
  App", and allows one made by hand where an app does not fit. Which one a copied
  plugin needs is to be asked of Stripe before it is official.
- [ ] Its name does not hold the word Stripe.

**A gap it shows:** an action cannot know its own site's address, so the person
gives it to the server beside the key.

**Others imagined, to try the shape on:** comments, team invites, an activity
log.

## What follows

- **The core stays small and stable, and plugins may churn**: a changed plugin
  breaks nobody, as nobody is changed by it.
- **It is made of what exists**: actions, workers, crons, tables, settings,
  tests. A plugin needs no new thing to learn.
- **Its tests come with it** and run in the project's own `check`, beside the
  project's. When the copy is changed later, they say what broke. This is what
  copying has lacked elsewhere.
- **Its first line says where it came from and which version**, so that a person,
  or an agent, can see what has changed there since.

## Open

1. **Is a command needed at all?** Copying a folder is `cp`. What `cp` does not
   do: give the plugin's migration the project's next number, add its tables to
   `schema.sql`, say that a name is taken, and list what comes in (addresses,
   tables, workers, keys, outside services) before anything is written.
2. **Where it touches the application.** After a sign-in the application makes its
   own user. As the code is the project's, the simplest answer is that the
   person edits that place, and the plugin marks it.
3. **Mistakes in security.** With copies nobody is told that the sign-in they took
   last year has a hole. The least: a public list of the official plugins'
   faults, by version, which a person can hold their first lines against. We
   promise to say it, not to mend their copy.
4. **Trust.** Copied code can do all that the application can. The build lists
   what it finds; it cannot stop code that hides. Read it, as any code of
   yours. Official ones are reviewed and attacked by us.
5. **What an official one promises**: that it was right with the Kissly it names,
   on the day it names, with its tests.
6. **A health page** asks the server about itself, which no action can today
   (`repl-and-status.md`): not everything wanted is a plugin.
7. **A tool for the developer.** The code map is to be a plugin that any project can
   use, once this system is done (owner, 2026-12-31). It reads the project's files and
   serves no visitor, so it may be a program beside `kissly` and not a folder of
   actions: a proposal, in `code-map.md`, "As a plugin".

## How to begin

One by hand before anything is designed: sign-in with a mailed code, which the
example shop has, copied into two other applications. What hurts says what a
command has to do.

## The plugins we want

The owner, 2027-01-01: "Make a list of plugins. Health page, code tree,", then "Add live", and the
list is open. All come after the foundation.

**Asked for by the owner**

- [ ] **Sign-in with a mailed code.** The first; written by hand once as the example.
- [ ] **Sign-in with Google**, and **with a passkey**: with nothing changed in Kissly.
- [ ] **Checkout with Stripe.** Designed in plugins.md.
- [ ] **Health page.** What the site is doing now, and an address a monitor can ask.
      Needs something from Kissly: a plugin's action reads the database only, and not
      the server's requests, failures or waiting workers.
- [ ] **Code tree**: the map of an application's code (code-map.md). Needs something
      from Kissly: it shows source, so it must exist while developing and never on a
      live site.
- [ ] **Live.** The owner's word, 2027-01-01. What it is to do is to be asked:
      Kissly has live pages already, so this is something on top of them.
- [ ] **Analytics dashboard** (owner, 2027-01-01): "Takes our raw server inputs and boils
      out marketing analytics." Which pages people come to and from where, how many
      come back, where they stop on the way to an order: worked out on the server, so
      with no script of another company in the page.
      Needs something from Kissly: the requests. They are not kept today, and the plan
      to keep them (recent-requests.md) leaves pages out, which are most of what
      this needs. So it is either counts made as a page is served, or one small
      row a visit (the page, where from, the visitor). No address and no body kept.

**Suggested, not asked for**

- [ ] Sending mail: one place for the mail company's key, one worker, a page of what was
      sent and what failed. Sign-in needs the same, and email is in every application.
- [ ] Failures page: the recorded failures, for whoever runs the site.
- [ ] Admin tables: look at and correct rows, each change through an action.
- [ ] File upload with previews, on packed files.
- [ ] Export as a spreadsheet: an answer today is a page and nothing else, so it needs
      Kissly to change first.
- [ ] Activity log, and teams: they touch every action, which a plugin may not do yet.
