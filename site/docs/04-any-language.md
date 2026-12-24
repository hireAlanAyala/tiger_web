# Any language

Kissly isn't tied to one language. You write your operations in the language you already know, like Rust, TypeScript, Go, Python or C, and they work the same way.

Here's the same operation in each:

<!--LANGS add_todo-->

These docs use Rust, but every idea on every page holds in any language.

## Mix languages in one project

You can even use more than one language in the same app. One operation can be in Rust, the next in TypeScript, a worker in Python. They share the same database and the same rules, and Kissly records and replays them all the same way.

That's handy for teams: everyone writes in the language they know best, and nobody has to rewrite anything to join in.

## Faster than the language alone

Everything between your phases, like reading requests, running queries, saving to the database and recording for replay, is done by Kissly's runtime, which is written in Zig.

Your code only makes the decisions. The heavy, repeated work runs at native speed, whatever language you write in. So a Kissly server can be faster than a server written entirely in your language.

With operations written in TypeScript, a Kissly server handled 57,000 requests a second on a typical mix, against 38,000 for Fastify, the fast TypeScript server, on the same machine.
