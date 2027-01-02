-- What a build of a Kissly project knows, and what it made. No row is
-- changed once written but a build's `sealed`, from 0 to 1. A text is known
-- by its hash, and a reading of one by its path, that hash and who read it,
-- so a build cut short harms nothing and a file put back costs nothing.
-- Nothing reads a build that is not sealed.

CREATE TABLE builds (
  build INTEGER PRIMARY KEY,         -- a new number at every start, also after a cut
  id TEXT NOT NULL UNIQUE,           -- given by who starts it; requests name the build by it
  made_by INTEGER NOT NULL,
  zig INTEGER NOT NULL,              -- as `files.zig`: a build reads only readings of its own
  started INTEGER NOT NULL,          -- the operation's time
  files INTEGER NOT NULL,            -- how many it will name
  sealed INTEGER NOT NULL DEFAULT 0  -- 1 only by the last save
    CONSTRAINT build_sealed_or_not CHECK (sealed IN (0, 1)),
  errors INTEGER NOT NULL DEFAULT 0,
  plans INTEGER NOT NULL DEFAULT 0   -- how many of its files have a `:plan/` beside them
);

CREATE TABLE named (                 -- a build's files, `:operations`, `:plan/<path>` and `:options`
  build INTEGER NOT NULL, path TEXT NOT NULL, text_hash TEXT NOT NULL,
  PRIMARY KEY (build, path)
) WITHOUT ROWID;

CREATE TABLE files (                 -- one reading of one text under one path
  version INTEGER PRIMARY KEY,
  path TEXT NOT NULL,
  text_hash TEXT NOT NULL,
  made_by INTEGER NOT NULL,
  language INTEGER NOT NULL,
  bytes INTEGER NOT NULL,
  facts_hash TEXT NOT NULL,
  zig INTEGER NOT NULL,              -- where the project's Zig runs: 1 the server, 2 a process
  pieces_build INTEGER NOT NULL,     -- whose pieces its text is joined from: `texts.build`
  UNIQUE (path, text_hash, made_by, zig)
);

CREATE TABLE pieces (                -- a text, as one build sent it, right or wrong
  build INTEGER NOT NULL, text_hash TEXT NOT NULL, part INTEGER NOT NULL,
  part_bytes BLOB NOT NULL,          -- bytes, not text: a cut may split a character
  PRIMARY KEY (build, text_hash, part)
) WITHOUT ROWID;

CREATE TABLE texts (                 -- this build's pieces were joined, and hash to this
  text_hash TEXT PRIMARY KEY,
  build INTEGER NOT NULL,
  bytes INTEGER NOT NULL,
  parts INTEGER NOT NULL
) WITHOUT ROWID;

CREATE TABLE hashing (               -- a step in hashing a text too long for one action
  build INTEGER NOT NULL, text_hash TEXT NOT NULL,
  pieces_done INTEGER NOT NULL,      -- from the first on; the row with the most is how far it is
  state BLOB NOT NULL,               -- what SHA-256 had come to: its eight words
  PRIMARY KEY (build, text_hash, pieces_done)
) WITHOUT ROWID;

CREATE TABLE facts (
  version INTEGER NOT NULL, seq INTEGER NOT NULL,
  kind INTEGER NOT NULL, lifecycle INTEGER NOT NULL, how INTEGER NOT NULL,
  flags INTEGER NOT NULL, under INTEGER,
  start INTEGER NOT NULL, "end" INTEGER NOT NULL, line INTEGER NOT NULL,
  number INTEGER NOT NULL, action TEXT NOT NULL, name TEXT NOT NULL, text TEXT NOT NULL,
  PRIMARY KEY (version, seq)
) WITHOUT ROWID;

CREATE TABLE reading_parts (         -- a part of a file's facts, which are too long for one action
  build INTEGER NOT NULL, path TEXT NOT NULL, text_hash TEXT NOT NULL,
  part INTEGER NOT NULL,             -- each after the one before it; the last has no row here
  version INTEGER NOT NULL,          -- `files.version`, once the last part is there
  facts_done INTEGER NOT NULL,       -- the file's facts up to and with this part's
  hashed INTEGER NOT NULL,           -- the bytes of them that were hashed
  state BLOB NOT NULL,               -- what SHA-256 had come to with those bytes
  PRIMARY KEY (build, path, text_hash, part)
) WITHOUT ROWID;

CREATE TABLE diagnostics (
  build INTEGER NOT NULL,            -- 0: a file's own, made when it was read
  version INTEGER NOT NULL,          -- the file it is said of
  seq INTEGER NOT NULL,
  kind TEXT NOT NULL, start INTEGER NOT NULL, "end" INTEGER NOT NULL,
  name TEXT NOT NULL, related_version INTEGER, related_start INTEGER, related_end INTEGER,
  PRIMARY KEY (build, version, seq)
) WITHOUT ROWID;

CREATE TABLE outputs (
  build INTEGER NOT NULL, path TEXT NOT NULL, part INTEGER NOT NULL,
  text TEXT NOT NULL,
  PRIMARY KEY (build, path, part)
) WITHOUT ROWID;
