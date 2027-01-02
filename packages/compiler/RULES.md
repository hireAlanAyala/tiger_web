# The rules

What must hold in the record of builds, whoever asks. Each has a test in
`tests/` that was seen to fail with the rule broken.

1. Nothing reads a build that is not sealed. (`unsealed_unread.test`,
   `sealed_read.test`)
2. No row is changed once written but a build's `sealed`, from 0 to 1, and
   a sealed build takes nothing more. (`piece_unchanged.test`,
   `name_unchanged.test`, `sealed.test`)
3. A text has one way of being cut in pieces: every piece but the last is
   12,000 bytes. (`one_cut.test`)
4. A file's facts are saved whole or not at all. Too long for one action,
   they come in parts of whole trees, each after the one before it, and the
   file is read by nobody until the last is there and all of them hash to
   what was said. (`facts_whole.test`, `facts_parts.test`,
   `facts_parts_wrong.test`)
5. A build's number is greater than every earlier one. (`numbers_grow.test`)
6. A reading is never made twice for one path, text, reader and place where
   the project's Zig runs. (`read_once.test`, `read_by_another.test`)
7. A text counts only once every byte of it was hashed, to its name: its
   pieces in their order, 16 in one action, each action going on from the
   last; or all of it within the request that saves its file. A piece counts
   only in the build that sent it. (`long_text.test`, `long_text_steps.test`,
   `long_text_wrong.test`, `text_checked.test`,
   `piece_wrong.test`, `read_by_text.test`, `saved_at_once.test`,
   `sent_wrong.test`, `sent_before.test`,
   `sent_before_wrong.test`, `piece_beside.test`)
8. A build is sealed only when every file it said it has is named, with the
   numbers of its actions (`:operations`) and as many plans (`:plan/PATH`) as
   it said, and each of these was read by the Kissly the build is of.
   (`seal_refused.test`, `names_apart.test`, `read_by_another.test`)
9. A sealed build has both generated files, made of its own facts and of the
   options it names, and a build that can have none is not sealed. The numbers
   and the plans are facts too, kept as what they are and as nothing else; a
   plan says which source of its file it is of, and is of no other.
   (`files_made.test`, `inputs_refused.test`, `apart_saved.test`,
   `not_emittable.test`, `seal_large.test`)

## Assumptions

- Whoever sends knows the hash of a whole text. A wrong piece is found when
  the text is checked. It stays, and with it that build cannot end: the next
  one sends pieces of its own.
- What a file's facts are follows from its path, its text, the Kissly that
  read it and where the project's Zig runs, and from nothing else. If that is
  ever false, a build that finds other facts than the ones kept is refused
  (`facts_differ`), and so is every later one of that text: loud, and for
  good. Then throw the database away, which is a cache, and report it as a
  fault of Kissly's.
- What follows from more than one file (which queries the server runs before
  an action's program) is worked out outside and sent. Here it is held to its
  form, and to being of a file the build named, and not worked out again.
- A file need not be named by the build it is saved in: a reading belongs to
  the text, and not to the build.

## What the application itself is held to

It is a Kissly project like anyone's, built by `zig build compiler-app`.

- It uses only what a user's Zig project may use, and no limit is raised for
  it. What it needs and a project has not is mended for every project first.
- The scanner of the same commit accepts its source. It never reads itself
  first, so it cannot wait for a feature that only it would understand.
