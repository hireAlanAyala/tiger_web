CREATE TABLE products (
    id BLOB(16) PRIMARY KEY,
    name TEXT NOT NULL,
    description TEXT NOT NULL DEFAULT '',
    price_cents INTEGER NOT NULL DEFAULT 0,
    inventory INTEGER NOT NULL DEFAULT 0,
    version INTEGER NOT NULL DEFAULT 1,
    active INTEGER NOT NULL DEFAULT 1,
    weight_grams INTEGER NOT NULL DEFAULT 0,
    -- Written by the process_image worker's handler.
    image_status TEXT NOT NULL DEFAULT '',
    thumbnail_url TEXT NOT NULL DEFAULT '',
    image_url TEXT NOT NULL DEFAULT ''
);

CREATE TABLE collections (
    id BLOB(16) PRIMARY KEY,
    name TEXT NOT NULL,
    active INTEGER NOT NULL DEFAULT 1
);

CREATE TABLE collection_members (
    collection_id BLOB(16) NOT NULL,
    product_id BLOB(16) NOT NULL,
    removed INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (collection_id, product_id)
);

CREATE TABLE orders (
    id BLOB(16) PRIMARY KEY,
    total_cents INTEGER NOT NULL,
    items_len INTEGER NOT NULL,
    status INTEGER NOT NULL DEFAULT 1,
    timeout_at INTEGER NOT NULL DEFAULT 0,
    payment_ref TEXT NOT NULL DEFAULT '',
    -- Written by the charge_payment and send_order_email workers' handlers.
    payment_status TEXT NOT NULL DEFAULT '',
    charge_id TEXT NOT NULL DEFAULT '',
    email_status TEXT NOT NULL DEFAULT '',
    -- Whose order it is: the browser that placed it, and the user
    -- signed in there, if any (create_order.ts). Only they see it.
    visitor TEXT NOT NULL DEFAULT '',
    user_id TEXT
);

CREATE TABLE order_items (
    order_id BLOB(16) NOT NULL,
    product_id BLOB(16) NOT NULL,
    name TEXT NOT NULL,
    quantity INTEGER NOT NULL,
    price_cents INTEGER NOT NULL,
    line_total_cents INTEGER NOT NULL,
    PRIMARY KEY (order_id, product_id)
);

CREATE TABLE login_codes (
    email TEXT NOT NULL PRIMARY KEY,
    code TEXT NOT NULL,
    expires_at INTEGER NOT NULL
);

CREATE TABLE users (
    user_id BLOB(16) PRIMARY KEY,
    email TEXT NOT NULL UNIQUE
);
