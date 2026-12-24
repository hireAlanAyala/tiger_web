# Languages

Today you write your operations in TypeScript. Kissly's server doesn't run them inside itself: it talks to them over a binary protocol of its own, with test vectors any SDK must pass, so the server isn't tied to one language. TypeScript's is the only SDK there is so far.

## Faster than the language alone

Everything between your phases, like reading requests, running queries, saving to the database and recording failures, is done by Kissly's server, which is written in Zig.

Your code only makes the decisions. The heavy, repeated work runs at native speed. So a Kissly server can be faster than a server written entirely in your language.

With operations written in TypeScript, a Kissly server handled 57,000 requests a second on a typical mix, against 38,000 for Fastify, the fast TypeScript server, on the same machine. Those are the example shop's numbers, measured once on one two-core machine.
