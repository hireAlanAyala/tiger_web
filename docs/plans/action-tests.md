# Plan: written tests, run by `tiger-web check`

A developer states "cancel the order, and the stock is back" as steps,
and Kissly plays them against the project's real handlers and a real
database, in the simulated server. Not built.

The owner, 2026-12-26: yes to the format below, to building it before
`check` makes up its own requests, and to nothing new for testing a
function alone: helpers are the language's own test tool's, and one
recorded call is `replay`'s. Designed that day in a session of its own;
TigerBeetle's reader and the architecture chat both said build it.

```
test: the stock is back after a cancel

ann POST /products {"id": "$lamp", "name": "Lamp", "price_cents": 1999, "inventory": 5}
    -> create_product ok
ann POST /orders {"id": "$order", "items": [{"product_id": "$lamp", "quantity": 2}]}
    -> create_order ok
charge_payment $order ends payment_declined {"reason": "card refused"}
    -> ok

bob POST /orders/$order/cancel
    -> cancel_order not_found
    shows "Order not found"

ann POST /orders/$order/cancel
    -> cancel_order ok
expect SELECT inventory FROM products WHERE id = $lamp
    -> 5
```

## The words

- **`test:`** its name. One test in a file, `tests/*.test`.
- **A request**: who, method, path, body. A name is a browser with its
  own cookie. `$lamp`, first used, is a new id, the same in every run.
- **`->`** what is expected: the action and its status; for a worker's
  end, the status of the action it named; for `expect`, the row.
- **`shows "..."`, `hides "..."`** what the page says and does not. The
  database can be right and the page wrong.
- **`<worker> <id> ends <action> {...}`**, or `ends threw`, `ends timed
  out`, `ends no answer`.
- **`expect SELECT ...`** for what no page shows.
- **`let code = SELECT ...`** a value to use later.
- **`at 2026-12-26 10:00`, `after 10m`** the clock, which stands still
  otherwise.

Never added: loops, conditions, arithmetic, includes, patterns, a step
that writes to the database, a handler replaced by a stub. An application
that outgrows this gets a client in its own language over the same
runner; the format does not grow.

## What it must hold

- **One type of step**, which `check`'s own requests use later, so that a
  failing run it finds is saved as a test (`tests/found/`). The text is
  that type's printer and parser, held by a round-trip fuzzer. Bounded.
- **Refused before it runs**, in the build's manner: a path no action
  has, an action the path does not reach, a status it never returns, a
  worker or an ending it does not have, SQL that does not prepare, more
  than one row with no `ORDER BY`. The body is not checked.
- **A worker still running when the test ends fails it**, unless the test
  ends it. Two running for the same worker and id are refused as
  ambiguous until a test needs to tell them apart.
- **Time runs what falls due, in order**: crons at each of their times,
  as in production and with no catch-up it does not have; a worker past
  its timeout ends. The runs of one step are bounded, and printed when
  the test fails.
- **A failure shows** the line, what was found, what the step wrote, and
  how to run that call again.
- **A run made from recorded requests may hold personal data**: it is
  kept, and never committed by the tool.

Later, and only as explicit acts: a test written from a recorded session,
and expectations rewritten to what the code does now. Never by default:
it would approve whatever the code did.

## Order

- [ ] The simulated server for any project, carried by the CLI
      (`check.md`).
- [ ] Steps, the parser and printer, and the checks before a run.
- [ ] The runner: requests, `->`, `shows`, `hides`, `expect`, `let`.
- [ ] Workers' ends, the clock, crons.
- [ ] The example shop's rules as tests; its Zig end-to-end tests of the
      same rules go when these hold them.
- [ ] The guide: a page of its own, and where helpers are tested.
