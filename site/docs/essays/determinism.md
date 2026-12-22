# Determinism

A server is supposed to be a function: a request goes in, an answer comes out. It almost never is.

The answer also depends on what was in the database at that moment, what the clock said, how a remote service replied, how long it took, and which other requests were running at the same time. The request is the only input anyone keeps. Everything else that decided the answer is gone the moment it's used.

## Everyone stops at the same line

Every methodology agrees side effects should be kept apart from logic. Every one of them stops at the network and the database.

- **Functional programming** marks the effect in a type, then lets the query sit in the middle of the decision anyway.
- **Hexagonal and clean architecture** put the database behind an interface, and the business logic calls it halfway through deciding.
- **ORMs** hide queries inside property access, so a line that looks like reading a field is a trip over the network.
- **Transactions** keep the data consistent, but the code inside them still reads, decides, waits and writes in one tangled flow.

The separation holds for the easy effects, like logging and formatting. It breaks exactly where the effects are most dangerous: data that changes under you, and services that fail, slow down or answer twice.

## Why it matters

When a decision reads from the world while it's being made, its inputs are never captured. A log holds what someone thought to log, not what the code actually saw.

So the questions that matter most can't be answered. What did the database return? What time did the code think it was? Which request got there first?

## Debugging becomes guessing

A bug report describes the result, not the cause. To find the cause you have to rebuild the moment it happened, from logs, memory and luck.

The worst bugs, like races, timeouts and a write that landed between two reads, are exactly the ones that won't happen again when you try. Nobody can fix what they can't see, so they're patched by guessing and closed when they stop showing up.

## Testing becomes pretending

Code that reaches into the world can only be tested by faking the world.

Mocks test your idea of the database, not the database. Integration tests run the real thing, slowly, and fail at random because the world they touch isn't the same twice. A test suite that fails at random gets ignored, and a test that's ignored isn't a test.

And you can't explore what you can't repeat. Running a million random scenarios is worthless if the one that fails can never be run again.

## The line is the problem

The network and the database aren't the edge of the problem. They're the center of it. Almost every server spends its life talking to both, and almost every serious bug lives in the space between a read, a decision and a write.

Until that line is drawn somewhere that holds, servers stay the one kind of software nobody can fully replay, and the bugs that matter most stay the ones nobody can find.
