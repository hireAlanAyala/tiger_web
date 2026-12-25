-- The tables of this project. `tiger-web dev` applies this file each time
-- it starts, so every statement here can run again.

CREATE TABLE IF NOT EXISTS items (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL
    CONSTRAINT item_name_length CHECK (length(name) BETWEEN 1 AND 100),
  created_at INTEGER NOT NULL
);
