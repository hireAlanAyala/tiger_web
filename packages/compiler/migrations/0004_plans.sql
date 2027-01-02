-- What follows from more than one file is a reading of its own beside the
-- file's, and a build says how many of those it has.

ALTER TABLE builds ADD COLUMN plans INTEGER NOT NULL DEFAULT 0;
