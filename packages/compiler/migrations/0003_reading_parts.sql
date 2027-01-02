-- The facts of one file are saved in parts when they are too long for one
-- action.

CREATE TABLE reading_parts (         -- a part of a file's facts, which are too long for one action
  build INTEGER NOT NULL, path TEXT NOT NULL, text_hash TEXT NOT NULL,
  part INTEGER NOT NULL,             -- each after the one before it; the last has no row here
  version INTEGER NOT NULL,          -- `files.version`, once the last part is there
  facts_done INTEGER NOT NULL,       -- the file's facts up to and with this part's
  hashed INTEGER NOT NULL,           -- the bytes of them that were hashed
  state BLOB NOT NULL,               -- what SHA-256 had come to with those bytes
  PRIMARY KEY (build, path, text_hash, part)
) WITHOUT ROWID;
