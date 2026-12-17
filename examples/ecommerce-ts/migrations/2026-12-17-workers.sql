-- Brings a database made from the schema.sql of 2026-12-13 to the
-- schema.sql of 2026-12-17, the shop's workers as one function each:
-- an order keeps the idempotency key of the charge being attempted
-- (`charge_key`, the order's id for an order placed before), a payment
-- can be `declined`, and an email is `sending` until its worker's
-- operation records how it went. SQLite cannot change a table's
-- constraints, so `orders` is made again under its own name and its
-- rows copied into it.
--
-- Stop the server first, then, from the project's directory:
--
--   tiger-web schema --db=tiger_web.db apply migrations/2026-12-17-workers.sql
--
-- All of it is one transaction: a row the new constraints refuse stops
-- it with SQLite's message naming the constraint, and nothing is
-- changed. The framework's own table, the log's row, is not touched, so
-- the database keeps its write-ahead log.
--
-- A worker dispatched before is not run at the next start: its failure
-- operation runs (docs/guide/workers.md). An order still `charging`
-- becomes `unknown`, and its page offers to try again with the order's
-- id as the key, the key its first attempt was made with. An email or
-- an image dispatched before stays as the old handler left it (`''`,
-- `processing`): an image is made again when the product is next given
-- one.

BEGIN;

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
    -- Written by create_order and retry_payment, and by the operations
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
    -- Written by complete_order, and by the operations the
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
INSERT INTO orders (
    id,
    total_cents,
    items_len,
    status,
    timeout_at,
    payment_ref,
    payment_status,
    charge_key,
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
    id,
    charge_id,
    email_status,
    visitor,
    user_id
FROM orders_before;
DROP TABLE orders_before;

CREATE UNIQUE INDEX order_charge_once ON orders (charge_id) WHERE charge_id != '';

COMMIT;
