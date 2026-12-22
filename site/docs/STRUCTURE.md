# How the Kissly docs are split (internal, not built into the site)

The docs have three families. build.py's GROUPS list sets which page goes where.

## Fast track
High level. Hooks the reader and gives them enough value to stay. Short pages, read in order, the why and a gist of the how.
Pages: Why Kissly, Operations, Constraints, Any language, Replay, Speed, Promises.
No Get started yet: these are public docs for a private alpha.

## Deep dive
The real docs. Keeps the reader long term: the full API, rules, limits and tools.
Pages: Don't fail, Testing, Workers, Crons, Limits, Dev tools, Credits.
Later: a page on what goes back to the user (live pages, sessions), under a less web-centric name.

## Essays
Beliefs and concepts that don't fit into the docs: the ideas behind Kissly, written out at length. Files live in essays/.
Pages: Determinism (philosophy, not SDK detail).

## Where new content goes
- Would it hook a new reader in a few minutes? Fast track.
- Does someone need it to build with Kissly? Deep dive.
- Is it a belief or an argument, not something to look up? Essays.
