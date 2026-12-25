CREATE TABLE items (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL
    CONSTRAINT item_name_length CHECK (length(name) BETWEEN 1 AND 100),
  created_at INTEGER NOT NULL
);
