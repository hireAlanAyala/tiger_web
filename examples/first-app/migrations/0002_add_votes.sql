-- One browser votes for an item once.
CREATE TABLE votes (
  item_id TEXT NOT NULL REFERENCES items (id),
  visitor TEXT NOT NULL,
  PRIMARY KEY (item_id, visitor)
);
