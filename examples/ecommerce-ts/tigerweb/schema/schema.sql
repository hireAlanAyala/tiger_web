-- The shop's rules about one row, and what must happen once, are stated
-- here: SQLite refuses a write that breaks one, and the request it
-- belongs to is rolled back whole and recorded with the constraint's
-- name (docs/guide/where-a-rule-goes.md). Each handler still checks its
-- rows and answers its own status for what a user can cause; these are
-- the backstop for a handler that is wrong.
--
-- This file makes a new database. One that exists is brought to it by
-- migrations/, whose sum the build holds to be the same tables.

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
    -- The image update_product asked for, and how making its thumbnail
    -- went: written by the actions the process_image worker names
    -- (image_processed, image_failed).
    image_status TEXT NOT NULL DEFAULT ''
        CONSTRAINT product_image_status_known
        CHECK (image_status IN ('', 'processing', 'ready', 'failed')),
    thumbnail_url TEXT NOT NULL DEFAULT '',
    image_url TEXT NOT NULL DEFAULT ''
);

CREATE TABLE collections (
    id BLOB(16) PRIMARY KEY,
    name TEXT NOT NULL,
    active INTEGER NOT NULL DEFAULT 1
        CONSTRAINT collection_active_boolean CHECK (active IN (0, 1))
);

CREATE TABLE collection_members (
    collection_id BLOB(16) NOT NULL REFERENCES collections (id),
    product_id BLOB(16) NOT NULL REFERENCES products (id),
    removed INTEGER NOT NULL DEFAULT 0
        CONSTRAINT member_removed_boolean CHECK (removed IN (0, 1)),
    PRIMARY KEY (collection_id, product_id)
);

-- How an order's status and its payment go together is the handlers' to
-- hold (cancel_order.ts, complete_order.ts, retry_payment.ts): only a
-- paid order is confirmed, and none is cancelled or fails once it is, or
-- may be, charged. No CHECK says so, because a shop that ran before
-- those rules may hold orders that break them, and nothing makes such a
-- row right: marking it paid, or not confirmed, would be a lie, and a
-- CHECK would stop the server from starting on it.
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
    -- Written by create_order and retry_payment, and by the actions
    -- the charge_payment worker names (payment_charged,
    -- payment_declined, payment_failed).
    payment_status TEXT NOT NULL DEFAULT ''
        CONSTRAINT order_payment_status_known
        CHECK (payment_status IN ('', 'charging', 'paid', 'declined', 'unknown')),
    -- The idempotency key of the charge being attempted: the order's id
    -- for the first, kept by a retry of an attempt whose outcome is not
    -- known, and new for a retry after a decline (retry_payment.ts).
    charge_key TEXT NOT NULL
        CONSTRAINT order_has_charge_key CHECK (charge_key != ''),
    -- The provider's charge: an order is paid by one charge, and one
    -- charge pays one order (the partial index below).
    charge_id TEXT NOT NULL DEFAULT '',
    -- Written by complete_order, and by the actions the
    -- send_order_email worker names (order_email_sent,
    -- order_email_failed).
    email_status TEXT NOT NULL DEFAULT ''
        CONSTRAINT order_email_status_known
        CHECK (email_status IN ('', 'sending', 'sent', 'failed')),
    -- Whose order it is: the browser that placed it, and the user
    -- signed in there, if any (create_order.ts). Only they see it.
    visitor TEXT NOT NULL DEFAULT '',
    user_id TEXT,
    -- A paid order names its charge.
    CONSTRAINT order_paid_has_charge CHECK (payment_status != 'paid' OR charge_id != '')
);

-- One charge is recorded on one order at most: a charge recorded on a
-- second order is refused.
CREATE UNIQUE INDEX order_charge_once ON orders (charge_id) WHERE charge_id != '';

CREATE TABLE order_items (
    order_id BLOB(16) NOT NULL REFERENCES orders (id),
    -- The product as it was ordered: no REFERENCES, so an order outlives
    -- what it sold.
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

CREATE TABLE login_codes (
    email TEXT NOT NULL PRIMARY KEY,
    code TEXT NOT NULL,
    expires_at INTEGER NOT NULL,
    -- A code is ended by its fifth wrong guess (verify_login_code.ts);
    -- a new code counts from none (request_login_code.ts).
    wrong_guesses INTEGER NOT NULL DEFAULT 0
        CONSTRAINT login_code_guesses_bounded CHECK (wrong_guesses BETWEEN 0 AND 5)
);

-- One account per email: UNIQUE.
CREATE TABLE users (
    user_id BLOB(16) PRIMARY KEY,
    email TEXT NOT NULL UNIQUE
);
