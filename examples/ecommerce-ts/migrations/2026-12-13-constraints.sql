-- Brings a database made from schema.sql before 2026-12-13 to the
-- schema.sql of that day: the shop's CHECK constraints, `orders.status`
-- as text, and one charge per order. SQLite cannot add a constraint to
-- a table it holds, so each changed table is made again under its own
-- name and its rows copied into it. `login_codes` and `users` are as
-- they were.
--
-- Stop the server first, then, from the project's directory:
--
--   tiger-web schema --db=tiger_web.db apply migrations/2026-12-13-constraints.sql
--
-- All of it is one transaction: a row the new constraints refuse (a
-- product with negative stock, an order of an unknown status) stops it
-- with SQLite's message naming the constraint, and nothing is changed.
-- Correct that row with the sqlite3 tool and apply this again. The
-- framework's own table, the log's row, is not touched, so the
-- database keeps its write-ahead log.

BEGIN;

ALTER TABLE products RENAME TO products_before;
CREATE TABLE products (
    id BLOB(16) PRIMARY KEY,
    name TEXT NOT NULL,
    description TEXT NOT NULL DEFAULT '',
    price_cents INTEGER NOT NULL DEFAULT 0
        CONSTRAINT product_price_not_negative CHECK (price_cents >= 0),
    inventory INTEGER NOT NULL DEFAULT 0
        CONSTRAINT product_inventory_not_negative CHECK (inventory >= 0),
    version INTEGER NOT NULL DEFAULT 1
        CONSTRAINT product_version_positive CHECK (version >= 1),
    active INTEGER NOT NULL DEFAULT 1
        CONSTRAINT product_active_boolean CHECK (active IN (0, 1)),
    weight_grams INTEGER NOT NULL DEFAULT 0
        CONSTRAINT product_weight_not_negative CHECK (weight_grams >= 0),
    -- Written by the process_image worker's handler.
    image_status TEXT NOT NULL DEFAULT ''
        CONSTRAINT product_image_status_known
        CHECK (image_status IN ('', 'processing', 'ready', 'failed')),
    thumbnail_url TEXT NOT NULL DEFAULT '',
    image_url TEXT NOT NULL DEFAULT ''
);
INSERT INTO products (
    id,
    name,
    description,
    price_cents,
    inventory,
    version,
    active,
    weight_grams,
    image_status,
    thumbnail_url,
    image_url
)
SELECT
    id,
    name,
    description,
    price_cents,
    inventory,
    version,
    active,
    weight_grams,
    image_status,
    thumbnail_url,
    image_url
FROM products_before;
DROP TABLE products_before;

ALTER TABLE collections RENAME TO collections_before;
CREATE TABLE collections (
    id BLOB(16) PRIMARY KEY,
    name TEXT NOT NULL,
    active INTEGER NOT NULL DEFAULT 1
        CONSTRAINT collection_active_boolean CHECK (active IN (0, 1))
);
INSERT INTO collections (
    id,
    name,
    active
)
SELECT
    id,
    name,
    active
FROM collections_before;
DROP TABLE collections_before;

ALTER TABLE collection_members RENAME TO collection_members_before;
CREATE TABLE collection_members (
    collection_id BLOB(16) NOT NULL,
    product_id BLOB(16) NOT NULL,
    removed INTEGER NOT NULL DEFAULT 0
        CONSTRAINT member_removed_boolean CHECK (removed IN (0, 1)),
    PRIMARY KEY (collection_id, product_id)
);
INSERT INTO collection_members (
    collection_id,
    product_id,
    removed
)
SELECT
    collection_id,
    product_id,
    removed
FROM collection_members_before;
DROP TABLE collection_members_before;

ALTER TABLE orders RENAME TO orders_before;
CREATE TABLE orders (
    id BLOB(16) PRIMARY KEY,
    total_cents INTEGER NOT NULL
        CONSTRAINT order_total_not_negative CHECK (total_cents >= 0),
    items_len INTEGER NOT NULL
        CONSTRAINT order_has_items CHECK (items_len >= 1),
    status TEXT NOT NULL DEFAULT 'pending'
        CONSTRAINT order_status_known
        CHECK (status IN ('pending', 'confirmed', 'failed', 'cancelled')),
    timeout_at INTEGER NOT NULL DEFAULT 0,
    payment_ref TEXT NOT NULL DEFAULT '',
    -- Written by the charge_payment and send_order_email workers' handlers.
    payment_status TEXT NOT NULL DEFAULT ''
        CONSTRAINT order_payment_status_known
        CHECK (payment_status IN ('', 'charging', 'paid', 'unknown')),
    -- The provider's charge: an order is paid by one charge, and one
    -- charge pays one order (the partial index below).
    charge_id TEXT NOT NULL DEFAULT '',
    email_status TEXT NOT NULL DEFAULT ''
        CONSTRAINT order_email_status_known CHECK (email_status IN ('', 'sent', 'failed')),
    -- Whose order it is: the browser that placed it, and the user
    -- signed in there, if any (create_order.ts). Only they see it.
    visitor TEXT NOT NULL DEFAULT '',
    user_id TEXT,
    -- A paid order names its charge.
    CONSTRAINT order_paid_has_charge CHECK (payment_status != 'paid' OR charge_id != '')
);
INSERT INTO orders (
    id,
    total_cents,
    items_len,
    status,
    timeout_at,
    payment_ref,
    payment_status,
    charge_id,
    email_status,
    visitor,
    user_id
)
SELECT
    id,
    total_cents,
    items_len,
    status,
    timeout_at,
    payment_ref,
    payment_status,
    charge_id,
    email_status,
    visitor,
    user_id
FROM orders_before;
DROP TABLE orders_before;

ALTER TABLE order_items RENAME TO order_items_before;
CREATE TABLE order_items (
    order_id BLOB(16) NOT NULL,
    product_id BLOB(16) NOT NULL,
    name TEXT NOT NULL,
    quantity INTEGER NOT NULL
        CONSTRAINT item_quantity_positive CHECK (quantity >= 1),
    price_cents INTEGER NOT NULL
        CONSTRAINT item_price_not_negative CHECK (price_cents >= 0),
    line_total_cents INTEGER NOT NULL,
    -- One line per product of an order: the primary key.
    PRIMARY KEY (order_id, product_id),
    CONSTRAINT item_line_total CHECK (line_total_cents = quantity * price_cents)
);
INSERT INTO order_items (
    order_id,
    product_id,
    name,
    quantity,
    price_cents,
    line_total_cents
)
SELECT
    order_id,
    product_id,
    name,
    quantity,
    price_cents,
    line_total_cents
FROM order_items_before;
DROP TABLE order_items_before;

CREATE UNIQUE INDEX order_charge_once ON orders (charge_id) WHERE charge_id != '';

COMMIT;
