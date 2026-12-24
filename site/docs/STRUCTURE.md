# How the Kissly docs are split (internal, not built into the site)

The docs have three families written by hand, and a fourth written from the code. `site/build.py`'s GROUPS list sets which page goes where.

## Fast track
High level. Hooks the reader and gives them enough value to stay. Short pages, read in order, the why and a gist of the how.
Pages: Why Kissly, Operations, Constraints, Languages, Replay, Speed, Promises.
No Get started yet: these are public docs for a private alpha.

## Deep dive
The real docs. Keeps the reader long term: the full API, rules, limits and tools.
Pages: Don't fail, Testing, Workers, Crons, Limits, Dev tools, Credits.
Later: a page on what goes back to the user (live pages, sessions), under a less web-centric name.

## Essays
Beliefs and concepts that don't fit into the docs: the ideas behind Kissly, written out at length. Files live in essays/.
Pages: Determinism (philosophy, not SDK detail).

## Reference
Looked up, not read: every command and flag, every limit. Nobody writes these pages. `./zig/zig build reference` writes them into `docs/guide/` from the code (the argument structs and their help, the limits' table beside the constants), CI fails when they are stale, and the site's build includes them.
Pages: Every command and flag, Every limit.

## How the site is built
`python3 site/build.py` builds the whole of `site/out`: the home page from `site/landing/`, the docs page from the chapters here, and the reference pages. It needs the two packages of `site/requirements.txt`. `site/out` is not committed: the deploy (`.github/workflows/site.yml`) builds it on every push to main that changes a source, and a pull request builds it without deploying.

What a chapter says is checked against the code by `./zig/zig build tidy` (`src/docs_check.zig`): a flag of the command line, a build error's name in square brackets after `error`, and a number with its unit (`5 seconds`, `64 KB`) must exist in the reference, or the check names the file and line. A number that is not a limit (a measurement, an example) is listed there with what it is.

The code in the chapters is TypeScript of today's SDK. Nothing in CI compiles it: each sample was checked by building it in a project scaffolded with `tiger-web new --ts` (`tiger-web build src/`) and running it under `tiger-web dev`. Check a new or changed sample the same way, or take it from a file the tests build (`examples/ecommerce-ts/handlers`, `templates/`). Describe only what the code does today: no plans, no SDKs that do not exist.

`snippets/` holds one operation in five languages for the language picker (`<!--LANGS name-->` in a chapter, `langs` in build.py). No chapter uses it: only the TypeScript SDK exists, and the other four files show SDKs that do not.

## Where new content goes
- Would it hook a new reader in a few minutes? Fast track.
- Does someone need it to build with Kissly? Deep dive.
- Is it a belief or an argument, not something to look up? Essays.
