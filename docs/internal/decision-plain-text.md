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
  happened.** No colour that a pipe would have to take out: there is some at
  a terminal, and only there (below).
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

## At a terminal

The owner, 2027-01-02: the command "communicates well when it's processing
something long", is "human and agent friendly", and "very pretty in how we
show the text. And also useful in how we use colors and layout. Don't go
overboard land between practical and beautiful".

**The words are the same everywhere.** There is no second text for people.
What a terminal adds is laid over the one there is: a colour by the shape a
line has already, a mark before a line that says how something ended, and the
time it took. A test holds that the rest is the text, byte by byte, for every
error there is (`src/terminal_paint.zig`). So a bug report, a log and what an
agent was told can be compared with what was on somebody's screen.

| | It means |
|---|---|
| Green, and ✓ | It is done, or it passed |
| Red, and ✗ | It failed or was refused, and where |
| Yellow | It goes on, and somebody should look |
| Cyan | It can be typed or opened: a command, a path, an address |
| Bold | The one thing to read |
| Dim | What holds the rest in place: gutters, labels, times |

Nothing else has a colour, and no colour says anything alone: about one man in
twelve sees red and green alike. They are the terminal's own
sixteen, which its owner chose to be read on a light or a dark ground.

Three columns: a mark stands in the first two, every text begins in the third,
and times end in the seventy-second. Errors begin in the first, as compilers'
do.

**One line moves**, the last one: the step that is going on, how many of how
many, and for how long. It is drawn after 300 ms and is gone when the step is
over, which leaves `✓ compiled the server   1m 14s` if it took a second or
more. What was said stays above it. The compiler's own progress, which named
`LLVM Emit Object` to a person who wrote a web page, is not shown.

A terminal is a pipe for whoever does not want one: `TERM=dumb`, or none.
`NO_COLOR` takes the colours and leaves the marks. Where the locale is not
UTF-8 the marks are `+` and `x`. `kissly start` is never drawn: it is a
server, and its log is what it is.

How: the command runs in a process of its own and writes into a pipe, and the
first process draws (`src/terminal.zig` says why, and what the two share). So
no program that says something, ours, npm or the compiler, knows what is on
the screen, and none has to be told. Not taken: a library for it, asking
`isatty` where each text is written, a flag `--color`, and a bar with a
percentage.

Where Kissly fell short of it on 2026-12-27: no command but the first took
`--help`; `check` could not be given one test; the auditor's list had been
sketched with headings and indented lines, which `grep` finds without
their action; a trace can only be opened in a browser's tool.
