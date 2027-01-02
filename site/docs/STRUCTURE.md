# How the Kissly docs are split (internal, not built into the site)

The docs have four families written by hand, and a fifth written from the code. `site/build.py`'s GROUPS list sets which page goes where.

## Addresses and languages
Each language has a home page, `/typescript`, and its docs, `/typescript/docs/<page>`. A page that shows no code of one language is the same in all of them, so it is kept once, at `/docs/<page>`: the list `SHARED` in `site/build.py`. The build refuses a page on the wrong side of it. The plan and its reasons: `docs/plans/languages-and-addresses.md`.

- **Under the language:** Actions, The page, Constraints, Replay, Don't fail, Testing, Workers, Small workers, Crons, Limits, Dev tools, and every recipe.
- **Shared:** Why Kissly, Any language (it shows them all), Speed, Promises, The database, Credits, every essay, and the reference.
- **The code is not in the chapter.** A chapter says `<!--CODE crons_clear-->` and the build puts in the language's own file, `snippets/crons_clear/typescript.ts`. A `.txt` there is what a command prints, and an `.html` is put in as it is. The home page does the same.
- **A recipe holds its code**, because its page is held to its app word for word. So another language has its own copy of it: `site/docs/<language>/recipes/<name>.md`.
- **A link to another page** is written `#name`, and the build gives it its address.
- **`/` opens on `LANGUAGE_OPENING`** in `site/build.py`: that one line decides it, and moves nothing else. It is to be Rust once the Rust adapter is done (owner, 2027-01-01). Its snippets were drawn before its SDK (`packages/rust/`) and call things that are not in it, so they are written again before it is published.
- **To add a language:** its row in `LANGS`, its key in `LANGUAGES`, its snippets and its recipes. The build names each file that is missing. With two, the docs show a choice of language, and a reader who changes it stays on the page.
- **An address is never taken away.** `site/addresses_old.txt` is every address from before the languages, and `python3 site/build_test.py` holds that each leads to its text. A page that moves over the line between shared and not leaves a redirect behind (`redirects` in `site/build.py`).

## Fast track
High level. Hooks the reader and gives them enough value to stay. Short pages, read in order, the why and a gist of the how.
Pages: Why Kissly, Actions, The page, Constraints, Any language, Replay, Speed, Promises.
No Get started yet: these are public docs for a private alpha.

## Deep dive
The real docs. Keeps the reader long term: the full API, rules, limits and tools.
Pages: Don't fail, Testing, Workers, Small workers, Crons, The database, Limits, Dev tools, Credits.
What is deeper than this is no page here: a page ends with one link to it on GitHub (owner, 2027-01-02).
Later: a page on what goes back to the user (live pages, sessions), under a less web-centric name.

## Recipes
One pattern a page: a shape a reader will build again and again, said first in plain words, then shown once in code. The example is only an example: say what changes when it is something else. A small handful of recipes, not many: before a new one, see whether it belongs in one that is here. Read in a minute, only the lines that matter. Files live in recipes/.
A recipe is one of two kinds: a chain of steps (Chaining actions, Ask, don't trust, Keep old promises), or a choice (One source of truth). Both are written in the voice below. Each kind has the same parts, in this order, so a reader who knows one can scan the next.
A chain:
1. Name: what the reader does, in two to four words.
2. The problem, in the reader's words: "Sometimes…", with real cases. Kissly's words come after.
3. "So:" and the whole answer, one bold sentence.
4. The whole code, at the top: one example a reader has met in real work, each action with its phases, one line above each saying what it does. Types and imports are left out.
5. Why each part is there, one line each. Where people will try the wrong way, name it once.
6. When it fails, and when not to use it, a sentence each.
7. Use it anywhere: the same shape in other features, a table.
8. A link to the whole app.
A choice:
1. Name: the principle, in two to four words.
2. The rule, one bold sentence. Then the harm it ends, in two short ones.
3. The default: its code, what it saves the reader, and "This is your default."
4. The other way: when to take it, its code, and every way it can end, one line each.
5. Pick one: the one question that decides, and what each answer means.
6. What the rule does not cover, so that nobody carries it too far.
7. The code: the whole of each action, with its phases.
8. A link to the whole app.
Cut every line that is not one of these.
Pages: One source of truth, Chaining actions, Ask, don't trust, Keep old promises.
The code is from a whole app, `examples/recipes/<name>`, that a test runs in a browser (`src/project_tests_recipe_<name>.zig`). A new recipe is the page, its app, its test, a line in `recipes` of `src/docs_check.zig` and a name in GROUPS.

### The voice of a recipe
Short, plain, certain. A reader should never read a sentence twice, and never wonder what we recommend.
- State the rule, then show the code. The code is the argument.
- One idea a sentence. If it has a comma and a "because", see whether it is two sentences, or whether the second half can go.
- Order the reader: "Put the card back.", not "you may want to put the card back".
- Name the default, and call it the default. Never lay out options and leave.
- One question decides. If it takes two, the choice is not clear yet.
- Say it in things, not in kinds: "The half-typed word", not "transient input state".
- Say the wrong way in the words the reader would have used: "Never say 'Cleared'."
- No hedges, no asides, no selling. Kissly is named only where the reader needs the name.
- Authority is being right in few words. A flat sentence has to be true: if it needs "usually", find the case it is always true of, and say that.

Before: "If the wait is noticeable, you can add a temporary sign, though it should only ever indicate that work is in progress."
After: "Slow action? Say 'Clearing…'. Never say 'Cleared'."

## Essays
Beliefs and concepts that don't fit into the docs: the ideas behind Kissly, written out at length. Files live in essays/.
How a new one is written: `CLAUDE.md`, "How we write an essay" (owner, 2026-12-30). Leave out a point another essay already makes. The essays from before that recipe have headings, and some have a story.
Short: read in two minutes. Plain words.
Signed "Alan Marks" by `site/build.py`: don't write the name in the file. A source is the last paragraph and begins "Source: "; the name goes before it.
Grouped by subject (owner, 2026-12-31), a drop-down each in the menu: the list `ESSAYS` in `site/build.py`. A subject has three essays or more; split one that passes about seven. The page "Essays", which lists every title under its subject, is written by the build and has no file. An essay the reader has read gets a tick. Their browser keeps, and sends nowhere, how long each was open, how far they scrolled and how much of it they saw; for now a little scroll counts as read (owner, 2026-12-31), and an essay that fits the screen after three seconds. The rule is `essay_read` in `template.html`.
- Correctness: Does it work?, Prod is untested, Safe database, unsafe server, Determinism (philosophy, not SDK detail), Check it again.
- Clear code: Hidden control flow, Implicit code, Explicitness is About Control.
- The client: Two copies of the truth, Client state sucks, I wanted to be the best UI developer (the owner's own story).
- Philosophy: The Linux way, Primitives, Responsibility, Agents should decide less, Your software is guessing.

Primitives, Implicit code and Explicitness is About Control have no story and no worked example, on purpose (owner, 2026-12-28, 2026-12-29 and 2026-12-30): each states, in as few words as it can, and is not about Kissly.

## Reference
Looked up, not read: every command and flag, every limit. Nobody writes these pages. `./zig/zig build reference` writes them into `docs/guide/` from the code (the argument structs and their help, the limits' table beside the constants), CI fails when they are stale, and the site's build includes them.
Pages: Every command and flag, Every limit.

## How the site is built
`python3 site/build.py` builds the whole of `site/out`: the home pages from `site/landing/`, the docs from the chapters here, and the reference pages. `python3 site/build_test.py` tests it, and the deploy runs that first. To see it as the host serves it: `npx wrangler pages dev site/out`. It needs the two packages of `site/requirements.txt`. `site/out` is not committed: the deploy (`.github/workflows/site.yml`) builds it on every push to main that changes a source, and a pull request builds it without deploying.

What a chapter says is checked against the code by `./zig/zig build tidy` (`src/docs_check.zig`): a flag of the command line, a build error's name in square brackets after `error`, and a number with its unit (`5 seconds`, `64 KB`) must exist in the reference, or the check names the file and line. A number that is not a limit (a measurement, an example) is listed there with what it is.

The code of a recipe is held to its app by the same check: a block that is not in the app, word for word, is refused. The code in `snippets/` is not compiled or run by anything. Its Go, Python and C show SDKs that do not exist yet, and its Rust is not that of `packages/rust/`. Its TypeScript is today's SDK, built once by hand as one project when it was written (2027-01-01), and nothing holds it there since. The way to hold it, not built: one app a language whose files hold every snippet, built by `test-project`, and `src/docs_check.zig` refusing a snippet that is not in it word for word, as it does for a recipe.

## Where new content goes
- Would it hook a new reader in a few minutes? Fast track.
- Does someone need it to build with Kissly? Deep dive.
- Is it one task someone wants done now, that code of a page's length shows? Recipes.
- Is it a belief or an argument, not something to look up? Essays.
