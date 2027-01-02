# How Kissly's rules shaped its compiler

Asked by the owner, 2027-01-02: "Document how the framework made the right design boil out. Likely
the size limit and others".

**Three rules of Kissly led to a better compiler than we had planned: an action holds little, it
saves all or nothing, and it can only decide from rows.** Each ruled out an easier design early,
while that was cheap. Other limits gave only work. Both are written here.

## The size of one action: work on what changed

- **The easy design.** At each save, read what is known of every file and write both generated
  files again. It worked for 37 files.
- **What refused it.** An action is given and answers at most 256 KiB. At 38 files the last step
  no longer fitted.
- **What came of it.** No action reads or writes a whole. Each action's lines are made and kept by
  themselves, and a save is to make only those that changed.
- **Why it is better.** The easy design's work grows with the project, and the new one's with the
  change. With a limit of 4 MiB we would have met this as slow saves in a large project, much
  later.

It is designed, and being built: that it is faster at 900 files is not measured yet.

The limit did not do it alone. That most of the database was the same files stored again and again
was shown by the benchmark (133 of 156 MB after 2,000 builds), and the lines are kept once because
of that.

## A save is whole or not there: one last small write

- **The easy design.** Write the parts of a build as they come, and read what is there.
- **What ruled it out.** This one we never built. A build takes several requests, and each is a
  save of its own. Between two of them anyone may read, and the process may be killed.
- **What came of it.** A build is rows that nothing reads until its last write, the seal. A file's
  facts and a long text are done the same way.
- **Why it is better.** The application has no code to recover from a crash. The next build goes
  on from the rows. In one run on GitHub its server was killed 85 times in the middle of a build,
  and no build after it was different from one made from nothing.

## An action decides from rows: what can I know now?

Our first design had this one wrong. A handle cannot look anywhere else, so its writer has to name
what it relies on. Asked of a piece of a long text, "what can I know of it now?" had the answer
"nothing": it is kept under the hash of a whole that nobody has seen. One wrong piece would have
spoiled that text for good. So a piece belongs to the build that sent it, and a text counts once
all of it was hashed.

## Where the rules gave only work, or misled

- **Long texts cut in pieces, sent as base64.** It taught us nothing. It is the same work in more
  steps.
- **What a large file needs was asked of every file.** Five requests a file, 4,508 for 900 small
  ones. The limit led us there. A test that counts the requests showed it, and what fits in one
  request now goes in one.
- **A limit said too little.** `ProjectTooLarge` named neither the limit nor how far over the
  project was.
- **The rules did not find most faults.** Of 28 findings, about half came from a person or an
  agent reading the code (`packages/compiler/FINDINGS.md`).

## When an application meets a limit

Ask in this order:

1. Does this action need the whole, or only what changed? If only that, the limit has found a
   better design.
2. Does it need the whole for real? Make it in parts, each part rows, and let one last small write
   make it count.
3. Is it neither, and the limit only costs work? Write it down. Two applications that say so are a
   reason to look at the limit.

**A limit is good when it makes an application do less work, and bad when the same work is only
cut smaller.**

Why each limit has its number: `decision-bounded-work.md` and the constant itself.
