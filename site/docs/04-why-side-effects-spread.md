# Why side effects spread

Here's a plain function that checks whether a todo is taken. It's pure and easy to test:

```rust
fn is_taken(todos: &[Todo], title: &str) -> bool
```

Now say it has to look in the database itself:

```rust
async fn is_taken(db: &Db, title: &str) -> Result<bool>
```

It's async now, it can fail, and it needs a connection. Every function that calls it has to change the same way, and so does every function that calls those. One side effect spreads to everything around it, until most of your code is hard to test or play back.

Every style of programming runs into this. Object-oriented code hides the side effect inside a method. Functional code wraps it in a type, and that type spreads the same way. Functional core, imperative shell and hexagonal architecture push it to the edges. None of them has figured out how to stop unsafe, hard-to-test side effect code from spreading.

Kissly gives side effects their own place, between the phases. Prefetch says what it needs and stays pure. Kissly runs the queries. Handle gets the rows and stays pure. Nothing on either side of a side effect has to change shape to use it.

And it isn't a habit you have to keep. Kissly refuses any code that crosses the line, so it holds for every operation, whoever wrote it.
