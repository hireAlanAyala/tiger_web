# Plan: Kissly's compiler is built on Kissly, a step at a time

**Decided 2027-01-01.** The owner wants it: the advice is not to "deter us from using
ourselves to compile". A trial was measured, both advisers were asked, and this is how it
is done. Nothing is built yet.

**Begun the same night** (owner: "Lets work on kissly compiles kissly as our overnight goal"):
designs first, then steps 1 to 3, as far as a night goes.

## Why

Not for speed. Reading one changed file in place of all brings that part of the scan from
617 ms to 72 ms in a Kissly app and to 46 ms in a plain program: remembering is what makes
it fast. The reasons are:

- **We use our own framework for something hard**, and mend what we meet.
- **Any past build can be opened**: its errors, source and output. It cost 1 ms and 5 KB a
  save, and 1,300 of 1,300 opened as they were.
- **What the compiler knows can be asked**: who writes this table, why was this refused.
- **It shows that Kissly is useful as a small local server** behind a tool, started and stopped
  like a script, and not only for a website.

## The shape

- **A row** is one fact read from one file, kept under the file's path and the hash of its text.
- **An action** takes one changed file and replaces that file's facts. It reads no disk, or
  the call could not be replayed.
- **A build is real** when one last save finds the facts of every file it named and seals it.
  Nothing reads a build that is not sealed. One cut short is left, and the next has a new number.
- **Outside stay**: watching files, reading the disk, writing the generated file, and the
  compilers of each language.
- **A rule is one Zig function over facts.** Today's scanner and the app's action call the
  same one. So nothing is written twice, which was the danger the TigerBeetle adviser named.

## The steps

- [ ] **1. The rules, once for every language**, as functions over what a language's reader
  reports ("Written again for each language", `todo.md`). In today's scanner, with no app.
  Before Blood. Useful without any of the rest.
- [ ] **2. A record of builds.** Today's scan stays in charge and hands its facts to a Kissly app
  after each build. Nobody waits for it, and a build is the same without it. We use it every day.
- [ ] **3. The app reads the changed files**, and its output is compared with the scanner's, byte
  for byte, over every sample and generated project.
- [ ] **4. The app is in charge in `dev`.** The scanner stays: for the first build, in CI, and for
  the day the app is broken. A release can always build the next one.

- [ ] **When it is in use (from step 2), the README says so, and why** (owner, 2027-01-01):
  Kissly compiles Kissly, to have better tools for debugging, to put Kissly itself under
  stress, and to show its use as a local server for a script. Not before it is true.

An action needs a Zig package for 3 (it calls the scanner's functions), and a file over about
50 KB needs a way in. Both are gaps any application meets, and are mended as that (`todo.md`,
"What the compiler's trial found").

## Every invariant is asserted

The owner, 2027-01-01: "When we do the rewrite make sure we assert all invariants." Each is
written in words where it holds and asserted there, and again where other data can show the same.
An assert that never fires stays: it says the rule. What a caller can cause is a status. A piece
of the rewrite is not done while one of its invariants has no assert.

## It is benchmarked, and with our own tools

The owner, 2027-01-02: "We need to make sure the new compiler is being benchmarked. Use as
many framework tools as fit. Report of any missing tools or awkwardness in all agents".

- [ ] The new compiler is held against today's scanner at every step that could slow it: a
  build from nothing, a save of one file, a build with nothing changed, in small and large
  projects. First with `kissly benchmark`, whose program is the part of the build that sends
  the files. Speeds come from a rented machine of production's plan (`measuring.md`).
- [ ] Every agent uses a tool of Kissly's before one of its own, and writes down at once what
  was missing, awkward or wrong. What is worth mending goes to `todo.md`, sorted by whether
  a user of Kissly meets it too.

- [ ] **One helper for texts in parts** (owner, 2027-01-02: "Start the centralized helper. Make sure
  it's well tested as we will reuse it"): `packages/compiler/src/parts.zig`. It cuts, checks, joins
  and hashes in steps, knows nothing of the compiler, and takes the place of the copies in six
  files. It stays in the compiler's project until a second application needs it. Before the lines
  of each action are kept apart, which will use it.
- [ ] **Old builds are taken away** (found by the first benchmark, 2027-01-02): 2,000 builds of a
  project of 37 files took 156 MB, 133 of it whole copies of the generated files. The copies go
  when lines are kept an action each. What is left still grows with every build. First the rule:
  which builds go (the newest 1,000 stay), and that a file's reading or an action's lines go only
  when no kept build names them. Then the step. After projects of any size.
- [ ] With it: the facts of a file whose last part never came stay for good, as old builds do.
- [ ] **Measured again when the seal is made in parts**: a small project then takes two requests
  where it took one.

## When we stop

- A limit has to change for the compiler alone.
- A build from nothing and one after small changes differ, and the cause is not found in a day.
- The broken app holds up a mend of the framework.
- A rule has to live twice after all.

## What it does not mend

Of the waits in `todo.md`, "How long a developer waits": the fifth, and part of the fourth.
