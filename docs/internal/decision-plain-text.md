# Decision: what Kissly tells a developer is plain text

The owner, 2026-12-27: "We believe plain text is stronger than GUI, like
the Linux way." The people who read Kissly's output are developers and
their agents, in a terminal, over ssh, in CI and in a review. Text is the
one form that all of them read, search, compare and keep.

What follows from it:

- **No screens to run or look at Kissly.** No dashboard, no web page of
  results, no editor plugin that knows something the command does not.
  The failure page that `dev` shows in the browser stays: the developer is
  there already, and it gives the command that says the same.
- **What is worth keeping is a file in the project**, committed and
  compared by git: `schema.sql`, `tests/*.test`, the list that `check`
  writes for an auditor. Review happens where review happens already.
- **One fact, one line, whole by itself**, in a fixed order, wherever
  output is a list. `grep`, `sort`, `wc` and `diff` are then the search
  box, the filter, the counter and the history. Errors are the exception:
  they show the code, and take several lines.
- **Results to stdout, the rest to stderr, an exit code that says what
  happened.** No colour that a pipe would have to take out.
- **A command that takes long says so while it does.** A step that is over
  soon says nothing. One that is not is said on standard error after ten
  seconds, every thirty after that, and at its end: a whole line each time,
  which begins `working: ` or `done: ` (`src/working.zig`). Before, a first
  build said one line and then nothing for 150 seconds (2026-12-28: four to
  seven minutes on a rented machine), and an agent, or a person reading a
  log, could not tell it from one that hangs. What is said was measured: how
  long it has taken, and how many of how many where they are counted. Never a
  percentage and never how long it will take: a build does not know.
- **A command says how it is used** when given `--help`, at each command.
- **No `--json` beside the text** until something real needs it: a second
  form is a second thing to keep true. The exception is one that exists: a
  call as text, which is JSON because it is edited and run again.
- **Not a language of pipes.** Commands stay few. Something is left to
  `grep` because `grep` does it, not split up so that it can be joined.

Where Kissly fell short of it on 2026-12-27: no command but the first took
`--help`; `check` could not be given one test; the auditor's list had been
sketched with headings and indented lines, which `grep` finds without
their action; a trace can only be opened in a browser's tool.
