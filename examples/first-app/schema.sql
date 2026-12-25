-- The tables of this project. `tiger-web dev` applies this file each time
-- it starts, so every statement here can run again.

CREATE TABLE IF NOT EXISTS items (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL
    CONSTRAINT item_name_length CHECK (length(name) BETWEEN 1 AND 100),
  created_at INTEGER NOT NULL
);

-- One browser votes for an item once.
CREATE TABLE IF NOT EXISTS votes (
  item_id TEXT NOT NULL,
  visitor TEXT NOT NULL,
  PRIMARY KEY (item_id, visitor)
);

-- The order of the archive's pages: newest first.
CREATE INDEX IF NOT EXISTS items_by_age ON items (created_at, id);
