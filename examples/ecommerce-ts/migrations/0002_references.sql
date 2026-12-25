-- An order's lines name an order, and a collection's members a collection
-- and a product. SQLite adds no REFERENCES to a column that exists, so
-- each table is made again: the new one under another name, filled, the
-- old one dropped, and the new one renamed last. (Renaming the old one
-- first would rewrite whatever refers to it.)

CREATE TABLE collection_members_new (
    collection_id BLOB(16) NOT NULL REFERENCES collections (id),
    product_id BLOB(16) NOT NULL REFERENCES products (id),
    removed INTEGER NOT NULL DEFAULT 0
        CONSTRAINT member_removed_boolean CHECK (removed IN (0, 1)),
    PRIMARY KEY (collection_id, product_id)
);
INSERT INTO collection_members_new (collection_id, product_id, removed)
    SELECT collection_id, product_id, removed FROM collection_members;
DROP TABLE collection_members;
ALTER TABLE collection_members_new RENAME TO collection_members;

CREATE TABLE order_items_new (
    order_id BLOB(16) NOT NULL REFERENCES orders (id),
    product_id BLOB(16) NOT NULL,
    name TEXT NOT NULL,
    quantity INTEGER NOT NULL
        CONSTRAINT item_quantity_positive CHECK (quantity >= 1),
    price_cents INTEGER NOT NULL
        CONSTRAINT item_price_not_negative CHECK (price_cents >= 0),
    line_total_cents INTEGER NOT NULL,
    PRIMARY KEY (order_id, product_id),
    CONSTRAINT item_line_total CHECK (line_total_cents = quantity * price_cents)
);
INSERT INTO order_items_new
    (order_id, product_id, name, quantity, price_cents, line_total_cents)
    SELECT order_id, product_id, name, quantity, price_cents, line_total_cents
    FROM order_items;
DROP TABLE order_items;
ALTER TABLE order_items_new RENAME TO order_items;
