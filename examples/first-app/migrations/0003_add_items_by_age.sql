-- The order of the archive's pages: newest first.
CREATE INDEX items_by_age ON items (created_at, id);
