-- How many wrong guesses a login code has had: the fifth ends it
-- (verify_login_code.ts). The codes there are count from none; none of
-- them lives longer than ten minutes.
--
-- The shop's other rules of this change get no constraint: an order
-- confirmed without being paid, or cancelled after it was, may be in
-- the table already (schema.sql, `orders`). No row is changed.

ALTER TABLE login_codes ADD COLUMN wrong_guesses INTEGER NOT NULL DEFAULT 0
    CONSTRAINT login_code_guesses_bounded CHECK (wrong_guesses BETWEEN 0 AND 5);
