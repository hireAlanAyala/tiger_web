# Test your rules

A test is one business rule, written as what people do and what they then
see. `kissly check` plays it against your own code and a real database.
You write no code for it and start no server.

`tests/one_vote.test`, the test of [your first app](your-first-app.md#write-the-rule-as-a-test):

```test
test: a person votes for an item once

ann POST /items/$milk {"name": "Milk"}
    -> create_item ok
ann POST /items/$milk/votes
    -> add_vote ok
    shows "You voted for Milk."
ann POST /items/$milk/votes
    -> add_vote already_voted
    shows "You have already voted for Milk."

bob POST /items/$milk/votes
    -> add_vote ok
expect SELECT count(*) FROM votes WHERE item_id = $milk
    -> 2
```

```
kissly check
```

```output
1 test passed, 5 steps
6400 random requests in 32 runs: nothing went wrong
no unit test ran: `node --import tsx --test --test-reporter=spec "src/**/*.test.ts"` found none
```

For one test, name it: `kissly check tests/one_vote.test`. When a test
fails, `check` shows the line, what happened, what was printed, the
page, and a command to repeat the call.

## Where a test goes

Does it need a person, a request, the clock or a row? Use `.test`. If not, put it beside the function.

How a refund is split is a function: `src/refund.ts`, tested in
`src/refund.test.ts`. `check` runs both kinds and fails when either
fails. Its last result is about these. A run of one `.test` by name leaves
them out.

`unit_tests` in `.framework` is the command that runs them, in at most 5
minutes. A new project has one, for Node's test tool.

## Every step

A step begins its line, and is all on that line.

| You write | It does |
|---|---|
| `test: a person votes once` | The first line: the rule, in a sentence |
| `ann GET /orders/$order` | A person opens a path. A new name is a new visitor |
| `ann POST /orders {"id": "$order"}` | She sends data: one JSON object. Also `PUT`, `DELETE` |
| `ann opens /orders/$order` | She opens the page, and its own script runs: in node, not in a browser. [Pages in a test](testing-pages.md) |
| `expect SELECT name FROM products ORDER BY name` | Reads the database: every row, in order |
| `let code = SELECT code FROM login_codes` | Keeps one value as `$code` |
| `ann plays sign_in {"email": "ann@example.com"}` | She plays the steps of `tests/sign_in.steps` |
| `ann packs $photo jpg 48213 private` | She adds a [file](files.md#test-it): its kind, its bytes, `private` or `public` |
| `after 10m` | Time passes: a whole number and `s`, `m` or `h` |
| `at 2026-12-24 18:00` | Time passes until then, in UTC. As the first step, the test begins then |
| `purge_login_codes runs 30s late` | That cron's next run comes late, once |
| `charge_payment $order ends payment_charged {"charge_id": "ch_1"}` | The worker asked for with that id ends: this action runs, with this data |
| `charge_payment $order ends threw` | It fails. Also `ends timed out`, `ends no answer` |

What you expect of a step is indented under it.

| You write | Under | It expects |
|---|---|---|
| `-> create_order ok` | a request | The action that answers, and its status. Always, and first |
| `shows "Cancelled"` | a request | The page says it |
| `shows #booking "Cancelled"` | a request | [That element](testing-pages.md#an-element-of-the-page) says it |
| `hides "39.98"` | a request | It does not. Some test `shows` it |
| `-> Lamp, 5` | `expect` | One row. A line for each row |
| `given {"amount": 3998}` | a worker's end, before `->` | The whole of what the worker was told. Always |
| `-> ok` | `ends <action>` | That action's status |
| `-> payment_failed ok` | `ends threw`, `timed out`, `no answer` | The failure action, and its status |

Workers and time have a page of their own:
[workers, crons and the clock in a test](testing-workers-and-time.md).

## People, pages and the database

**People and ids**

- A name such as `ann` is one browser, with its own cookie.
- Nobody is signed in at first. A person signs in: write that
  once, as [a list](#steps-that-many-tests-begin-with).
- A person with two browsers is two names: `ann` and `phone`.
- `$milk` is an id, as `genId()` makes one. The first step that uses it
  makes it. It is the same id in every later step, and in every run.

**What a page shows**

- `shows` and `hides` read the page as a person does: text without
  tags, a field's value.
- A misspelt `hides` would pass: `check` refuses one no test `shows`.
- Prefer `shows` to `expect`: the database can be right, the page wrong.

**What the database holds**

- A test never writes to the database. It makes rows as people do,
  through your actions.
- Use `expect` for what no page shows.
- The rows under an `expect` are all the rows there are. One more in the
  database fails the step.
- For no rows, write `SELECT count(*)` and `-> 0`.

## Steps that many tests begin with

They go in a file of their own, `tests/sign_in.steps`:

```test
steps: ask for a code by email, and give it back

they POST /login/request {"email": "$email"}
    -> request_login_code ok
let code = SELECT code FROM login_codes WHERE email = $email
they POST /login/verify {"email": "$email", "code": "$code"}
    -> verify_login_code ok
```

`they` is whoever plays the list. The list sees only the values its line
gives, here `$email`. An id is given too: `"ask": "$ann_ask"`. Play a list
only for what the test is not about.

## One test for each rule

Say each rule of your shop in one sentence, as you would to someone who
works there. Each sentence is one test file, and its first line. Then ask
what a person would do to get round the rule, and write that as the
steps: do it twice, as someone else, too late, in the other order, or
undo it and do it again.

- **A rule about a person needs a second person.** Without Bob, the test
  above only shows that Ann is served.
- **A rule in two actions needs two tests.** A page that says what an
  action will answer is a second place the rule is written: open the page
  and send the action in one test. Most mistakes that tests miss are in
  such a place.
- **A refusal that says what to do next needs a test that does it.** "That
  code is over. Ask for a new one." The test asks for a new one, at that
  moment, and expects `ok`.
- **A rule the schema holds needs its words tested.** A
  [`CHECK` or a `UNIQUE`](rules.md#in-the-schema) holds whatever a handler
  does. Test that the person is told in words, and not with the failure
  page.

Last, see each test fail once. Break the rule in your handler, run
`check`, and put it back. Leave the status where it is,
`if (false && already) return "already_voted";`, or the build stops first.

## What these tests cannot do

- See how a page looks: its sizes, its colours, what a style sheet hides.
- Judge a worker's own code. You say how it ended.
- Send two requests at the same moment, or stop the server half way.
- Read your real data. A test begins with what your migrations make
  or [kept rows](testing-kept-rows.md).
- Know a rule you did not write. A pass means that nothing went wrong in
  what was tried.

## Next

| When | Read |
|---|---|
| A worker, a cron or a deadline is in the rule | [Workers, crons and the clock in a test](testing-workers-and-time.md) |
| `check` sent requests of its own, kept a test, or wrote `audit.txt` | [What `check` finds on its own](testing-check.md) |
| A test fails and you cannot see why | [`repl`](testing-repl.md) |
| `check` refused a test with `error[...]` | [Every error](testing-errors.md), with an example |
| Exit codes, CI | `kissly check --help` |
