# What the build says when it refuses a project

<!-- Written by `./zig/zig build build-errors` from
src/build_diagnostic.zig and src/build_diagnostic_examples.zig. Do
not edit: change the words there, and build this page again. -->

`tiger-web build` reads every handler before it compiles anything. When
a handler breaks one of the framework's rules, the build stops and says
so, once for each mistake, sorted by file and place:

- `error[kind]: title`: what is wrong. The kind is the rule's name,
  the heading of its section below.
- `--> path:line:column`: where, as an editor opens it. The column
  counts characters.
- The line, the line above it, and a caret under the exact text, with
  what is wrong with it. A second `-->` block, when there is one, is
  the other place the rule involves (where a phase was first written,
  the return of a status a render does not show).
- `= in:` the annotation the mistake is under.
- `= why:` why the rule exists.
- `= help:` what to write instead.

The last line says how many errors there are, in how many files. The
build shows the first 64 and counts the rest. Every kind is an error:
the build has no warnings.

Each section below is one kind, with an example as the build prints it.

## `annotation_without_function`

an annotation has no function under it.

```
error[annotation_without_function]: an annotation has no function under it
 --> src/orders.ts:1:4
  |
1 | // [render] .get_order
  |    ^^^^^^^^^^^^^^^^^^^ nothing under it to bind
  |
  = in: [render] .get_order
  = why: the build checks and imports the function an annotation is written above; only a request's [handle] may be left out, when it has nothing to write
  = help: write an exported function on the first line under the annotation and its directives: `export function name(` or `export const name = (` in TypeScript, `pub fn name(` in Zig
```

## `annotation_inside_function`

an annotation is inside another annotation's function.

```
error[annotation_inside_function]: an annotation is inside another annotation's function
 --> src/orders.ts:3:6
  |
2 | export function handle(ctx: HandleContext) {
3 |   // [render] .place_order
  |      ^^^^^^^^^^^^^^^^^^^^^ inside the function `handle`
 --> src/orders.ts:1:4
  |
1 | // [handle] .place_order
  |    ^^^^^^^^^^^^^^^^^^^^^ that function begins here
  |
  = in: [render] .place_order
  = why: an annotation binds the function at the top level of its file under it, so one inside a function binds nothing
  = help: move the annotation and its function out, above a function of their own at the top level of the file
```

## `comment_under_annotation`

a comment stands between an annotation and its function.

```
error[comment_under_annotation]: a comment stands between an annotation and its function
 --> src/orders.ts:2:1
  |
1 | // [worker] .charge_payment
2 | // tiemout 30s
  | ^^^^^^^^^^^^^^ not a directive of this annotation
  |
  = in: [worker] .charge_payment
  = why: under an annotation come only its directives and then its function, so that a mistyped directive is refused and not taken as a comment
  = help: write the comment above the annotation; if it is a directive, check its spelling: `// match`, `// query`, `// live` (a [route]), `// timeout`, `// failed` (a [worker]), `// every` (a [cron]), `// @param` (a [prefetch])
```

## `declaration_not_a_function`

the code under an annotation is not a function the build can name.

```
error[declaration_not_a_function]: the code under an annotation is not a function the build can name
 --> src/orders.ts:2:1
  |
1 | // [handle] .place_order
2 | export default function (ctx) {
  | ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ not a named function
  |
  = in: [handle] .place_order
  = why: the build imports the function by the name on its first line
  = help: write an exported function on the first line under the annotation and its directives: `export function name(` or `export const name = (` in TypeScript, `pub fn name(` in Zig
```

## `function_not_exported`

the function under an annotation is not exported.

```
error[function_not_exported]: the function under an annotation is not exported
 --> src/orders.ts:2:10
  |
1 | // [handle] .place_order
2 | function handle(ctx: HandleContext) {
  |          ^^^^^^ `handle` is not exported
  |
  = in: [handle] .place_order
  = why: the framework imports the function by its name from its file
  = help: export it: `export function handle(` in TypeScript, `pub fn handle(` in Zig
```

## `function_type_parameters`

the function under an annotation takes type parameters.

```
error[function_type_parameters]: the function under an annotation takes type parameters
 --> src/orders.ts:2:17
  |
1 | // [handle] .place_order
2 | export function handle<T>(ctx: T) {
  |                 ^^^^^^ `handle` takes type parameters
  |
  = in: [handle] .place_order
  = why: the framework calls a phase's function with one type of argument, which it chooses
  = help: remove the type parameters: `export function handle(ctx: HandleContext)`
```

## `function_without_body`

the declaration under an annotation has no body.

```
error[function_without_body]: the declaration under an annotation has no body
 --> src/orders.ts:2:17
  |
1 | // [handle] .place_order
2 | export function handle(ctx: Ctx): string;
  |                 ^^^^^^ `handle` has no body here
  |
  = in: [handle] .place_order
  = why: the build checks a phase's body, so it binds the declaration that has one, not an overload signature
  = help: write the annotation above the declaration of `handle` that has the body
```

## `constant_not_a_function`

the constant under an annotation is not a function written there.

```
error[constant_not_a_function]: the constant under an annotation is not a function written there
 --> src/orders.ts:2:14
  |
1 | // [handle] .place_order
2 | export const handle = wrap(save);
  |              ^^^^^^ `handle` is not a function written here
  |
  = in: [handle] .place_order
  = why: the build checks the function's body, so the body must be in the declaration
  = help: write it as a function: `export function handle(...) { ... }` or `export const handle = (...) => { ... };`
```

## `arrow_without_semicolon`

an arrow function under an annotation does not end with `;`.

```
error[arrow_without_semicolon]: an arrow function under an annotation does not end with `;`
 --> src/orders.ts:2:14
  |
1 | // [render] .get_order
2 | export const render = (ctx) => page(ctx)
  |              ^^^^^^ `render` has no `;` at its end
  |
  = in: [render] .get_order
  = why: an arrow's expression body ends at its `;`, and without one the build cannot tell where the function stops
  = help: end the arrow function with `;`: `export const render = (ctx) => render(ctx);`
```

## `arrow_returns_function`

an arrow function under an annotation returns a function.

```
error[arrow_returns_function]: an arrow function under an annotation returns a function
 --> src/orders.ts:2:14
  |
1 | // [render] .get_order
2 | export const render = (a) => (b) => a;
  |              ^^^^^^ `render` returns an arrow function
  |
  = in: [render] .get_order
  = why: the build reads the body of the function it binds, and an arrow that returns an arrow has two
  = help: write it as a function declaration: `export function render(ctx) { ... }`
```

## `return_type_in_braces`

the function under an annotation writes its return type in braces.

```
error[return_type_in_braces]: the function under an annotation writes its return type in braces
 --> handlers/orders.zig:2:8
  |
1 | // [route] .get_order
2 | pub fn route(ctx: Context) error{Bad}!void {
  |        ^^^^^ `route` returns a type written in braces
  |
  = in: [route] .get_order
  = why: the build finds the body as the first brace after the parameters, so a type in braces there reads as the body
  = help: name the type in a constant and return that: `const Result = error{Bad};` then `pub fn route(...) Result!void {`
```

## `phase_repeated`

a phase of an operation is written twice.

```
error[phase_repeated]: a phase of an operation is written twice
 --> src/orders.ts:4:4
  |
3 |
4 | // [handle] .place_order
  |    ^^^^^^^^^^^^^^^^^^^^^ a second [handle]
 --> src/orders.ts:1:4
  |
1 | // [handle] .place_order
  |    ^^^^^^^^^^^^^^^^^^^^^ first written here
  |
  = in: [handle] .place_order
  = why: each phase of an operation runs one function, and of two the build could not say which runs
  = help: remove one of the two, or give one of them the name of another operation
```

## `operation_in_two_languages`

an operation's phases are written in two languages.

```
error[operation_in_two_languages]: an operation's phases are written in two languages
 --> handlers/orders.zig:1:4
  |
1 | // [render] .get_order
  |    ^^^^^^^^^^^^^^^^^^^ written in Zig
 --> src/orders.ts:1:4
  |
1 | // [route] .get_order
  |    ^^^^^^^^^^^^^^^^^^ another phase is written here, in the other language
  |
  = in: [render] .get_order
  = why: an operation runs in one place, the server for Zig or the sidecar for TypeScript, from its route to its render
  = help: write every phase of the operation in one language
```

## `operation_name_uppercase`

an operation's name has an uppercase letter.

```
error[operation_name_uppercase]: an operation's name has an uppercase letter
 --> src/orders.ts:1:4
  |
1 | // [route] .PlaceOrder
  |    ^^^^^^^^^^^^^^^^^^^ `PlaceOrder` has an uppercase letter
  |
  = in: [route] .PlaceOrder
  = why: an operation's name is the same in every language and file the build writes, which take lowercase letters, digits and `_`
  = help: rename the operation in every annotation that names it, in snake_case: `.place_order`
```

## `operation_name_starts_with_digit`

an operation's name begins with a digit.

```
error[operation_name_starts_with_digit]: an operation's name begins with a digit
 --> src/orders.ts:1:4
  |
1 | // [route] .1st_order
  |    ^^^^^^^^^^^^^^^^^^ `1st_order` begins with a digit
  |
  = in: [route] .1st_order
  = why: an operation's name is an identifier in every language the build writes, and an identifier does not begin with a digit
  = help: rename the operation in every annotation that names it, beginning with a letter: `.first_order`
```

## `operation_name_too_long`

an operation's name is longer than 255 characters.

```
error[operation_name_too_long]: an operation's name is longer than 255 characters
 --> src/orders.ts:1:4
  |
1 | // [route] .place_order_place_order_place_order_place_order_place_order_place_order_place_order_place_order_place_order_place_order_place_order_place_order_plac...
  |    ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ `place_order_place_order_place_order_place_order_place_order_plac...` is longer than 255 characters
  |
  = in: [route] .place_order_place_order_place_order_place_order_place_order_place_order_place_order_place_order_place_order_place_order_place_order_place_order_place_o...
  = why: a server checks that its sidecar was built with the same operations by a checksum of their names, which holds each name's length in one byte
  = help: give the operation a shorter name, in every annotation that names it
```

## `operation_name_reserved`

an operation is named `__proto__`.

```
error[operation_name_reserved]: an operation is named `__proto__`
 --> src/orders.ts:1:4
  |
1 | // [route] .__proto__
  |    ^^^^^^^^^^^^^^^^^^ `__proto__` is JavaScript's name for an object's prototype
  |
  = in: [route] .__proto__
  = why: a TypeScript project keeps its operations in objects by name, and in an object `__proto__` is no name but the object's prototype; an operation's name is kept for good in `operations.json`, so a project in Zig, which may take TypeScript handlers later, is held to it too
  = help: give the operation another name in every annotation that names it
```

## `match_without_route`

a `// match` is not under a [route].

```
error[match_without_route]: a `// match` is not under a [route]
 --> src/orders.ts:3:1
  |
2 |
3 | // match GET /orders/:id
  | ^^^^^^^^^^^^^^^^^^^^^^^^ no [route] above it
  |
  = why: a match says which requests a route takes, so it is written in the route's block
  = help: write it under its route's annotation: `// [route] .get_order` then `// match GET /orders/:id`
```

## `match_malformed`

a `// match` is not written as the build reads it.

```
error[match_malformed]: a `// match` is not written as the build reads it
 --> src/orders.ts:2:1
  |
1 | // [route] .get_order
2 | // match /orders/:id
  | ^^^^^^^^^^^^^^^^^^^^ not a method and a path
  |
  = in: [route] .get_order
  = why: the server matches a request by its method and its path, both written out
  = help: write a method and a path that begins with `/`: `// match GET /orders/:id`
```

## `match_repeated`

a [route] has a second `// match`.

```
error[match_repeated]: a [route] has a second `// match`
 --> src/orders.ts:3:1
  |
2 | // match GET /orders/:id
3 | // match GET /order/:id
  | ^^^^^^^^^^^^^^^^^^^^^^^ a second match
  |
  = in: [route] .get_order
  = why: a route has one method and one path; two routes that share a path are two operations
  = help: keep one `// match`, and write the other as a route of its own operation
```

## `route_pattern_trailing_slash`

a route's path ends with `/`.

```
error[route_pattern_trailing_slash]: a route's path ends with `/`
 --> src/orders.ts:2:14
  |
1 | // [route] .get_order
2 | // match GET /orders/
  |              ^^^^^^^^ ends with `/`
  |
  = in: [route] .get_order
  = why: the server ignores a trailing `/` in a route's path, so this route would match `/orders` and never `/orders/` as written
  = help: remove the trailing slash: `// match GET /orders`
```

## `route_pattern_empty_segment`

a route's path has an empty segment, `//`.

```
error[route_pattern_empty_segment]: a route's path has an empty segment, `//`
 --> src/orders.ts:2:14
  |
1 | // [route] .get_order
2 | // match GET /orders//items
  |              ^^^^^^^^^^^^^^ an empty segment
  |
  = in: [route] .get_order
  = why: a path is matched segment by segment, and an empty one matches only a request whose path has `//`, which links and forms do not make
  = help: write one `/` between segments: `// match GET /orders/:id`
```

## `route_parameter_name_empty`

a route's path has a `:` with no name after it.

```
error[route_parameter_name_empty]: a route's path has a `:` with no name after it
 --> src/orders.ts:2:14
  |
1 | // [route] .get_order
2 | // match GET /orders/:
  |              ^^^^^^^^^ a parameter with no name
  |
  = in: [route] .get_order
  = why: a parameter is read by its name (`req.params.id`)
  = help: name the parameter after its `:`: `// match GET /orders/:id`
```

## `route_parameter_name_invalid`

a route parameter's name has a character that is not a letter, a digit or `_`.

```
error[route_parameter_name_invalid]: a route parameter's name has a character that is not a letter, a digit or `_`
 --> src/orders.ts:2:14
  |
1 | // [route] .get_order
2 | // match GET /orders/:order-id
  |              ^^^^^^^^^^^^^^^^^ not a parameter name
  |
  = in: [route] .get_order
  = why: a parameter is read by its name (`req.params.order_id`), which is an identifier
  = help: use letters, digits and `_`: `// match GET /orders/:order_id`
```

## `route_shared`

two operations match the same method and path.

```
error[route_shared]: two operations match the same method and path
 --> src/search.ts:2:1
  |
1 | // [route] .search_orders
2 | // match GET /orders
  | ^^^^^^^^^^^^^^^^^^^^ matched by `.list_orders` too
 --> src/list.ts:2:1
  |
1 | // [route] .list_orders
2 | // match GET /orders
  | ^^^^^^^^^^^^^^^^^^^^ the other route
  |
  = in: [route] .search_orders
  = why: a method and a path are one operation: which of two a request is for would be decided by the order their routes are tried in
  = help: make them one operation whose [route] reads the difference (a query parameter or the body), or give one of them another path
```

## `query_before_match`

a `// query` comes before its route's `// match`.

```
error[query_before_match]: a `// query` comes before its route's `// match`
 --> src/orders.ts:2:1
  |
1 | // [route] .search_orders
2 | // query q
  | ^^^^^^^^^^ no `// match` above it
  |
  = in: [route] .search_orders
  = why: a query parameter belongs to the path a match names, so it follows the match
  = help: move the line under the route's `// match`: `// match GET /products` then `// query q`
```

## `query_malformed`

a `// query` is not written as the build reads it.

```
error[query_malformed]: a `// query` is not written as the build reads it
 --> src/orders.ts:3:1
  |
2 | // match GET /orders
3 | // query q, sort
  | ^^^^^^^^^^^^^^^^ not one parameter name
  |
  = in: [route] .search_orders
  = why: the server reads a query parameter by its one name
  = help: write one name of letters, digits and `_`: `// query q`
```

## `query_too_many`

a route has more query parameters than a route may.

```
error[query_too_many]: a route has more query parameters than a route may
 --> src/orders.ts:5:1
  |
4 | // query d
5 | // query e
  | ^^^^^^^^^^ more than 4
  |
  = why: a request's path and query parameters are held in a fixed table of 4
  = help: read the rest from the request body, or split the route
```

## `param_malformed`

a `// @param` is not written as the build reads it.

```
error[param_malformed]: a `// @param` is not written as the build reads it
 --> src/orders.ts:2:1
  |
1 | // [prefetch] .place_order
2 | // @param items.product_id
  | ^^^^^^^^^^^^^^^^^^^^^^^^^^ not `json_array field.subfield`
  |
  = in: [prefetch] .place_order
  = why: it tells the server which field of the request body a prefetch's query reads
  = help: write the array and the field of its items: `// @param json_array items.product_id`
```

## `live_repeated`

a [route] has a second `// live`.

```
error[live_repeated]: a [route] has a second `// live`
 --> src/orders.ts:4:1
  |
3 | // live
4 | // live
  | ^^^^^^^ a second `// live`
  |
  = in: [route] .order_page
  = why: a route is live or it is not
  = help: keep one `// live`
```

## `live_takes_nothing`

a `// live` has words after it.

```
error[live_takes_nothing]: a `// live` has words after it
 --> src/orders.ts:3:9
  |
2 | // match GET /orders/:id
3 | // live 5s
  |         ^^ nothing goes here
  |
  = in: [route] .order_page
  = why: `// live` is the word alone: the page is sent again whenever a table it read is written, with no interval to give
  = help: write `// live` alone on its line
```

## `live_route_is_cron`

a cron's [route] is live.

```
error[live_route_is_cron]: a cron's [route] is live
 --> src/orders.ts:1:4
  |
1 | // [route] .order_page
  |    ^^^^^^^^^^^^^^^^^^^ a cron has no page
  |
  = in: [route] .order_page
  = why: a cron runs on its schedule, with no request and no page to send again
  = help: remove `// live`, or make the page a read of its own: a [route] with `// match GET /path` and a [render]
```

## `live_route_is_worker`

a worker's [route] is live.

```
error[live_route_is_worker]: a worker's [route] is live
 --> src/orders.ts:1:4
  |
1 | // [route] .order_page
  |    ^^^^^^^^^^^^^^^^^^^ a worker has no page
  |
  = in: [route] .order_page
  = why: a worker runs for a dispatch, and has no page a browser holds open
  = help: remove `// live`, or make the page a read of its own: a [route] with `// match GET /path` and a [render]
```

## `live_route_without_match`

a live [route] has no `// match`.

```
error[live_route_without_match]: a live [route] has no `// match`
 --> src/orders.ts:1:4
  |
1 | // [route] .order_page
  |    ^^^^^^^^^^^^^^^^^^^ no `// match` in this route
  |
  = in: [route] .order_page
  = why: the server must know from its route table that the request is a GET
  = help: write the route's match: `// match GET /orders/:id`
```

## `live_route_not_get`

a live [route] does not match a GET.

```
error[live_route_not_get]: a live [route] does not match a GET
 --> src/orders.ts:1:4
  |
1 | // [route] .order_page
  |    ^^^^^^^^^^^^^^^^^^^ not a GET
  |
  = in: [route] .order_page
  = why: a stream is opened by a GET, and sent again as one
  = help: make the live page a read with `// match GET /path`, and keep the write a route of its own
```

## `live_route_without_render`

a live [route]'s operation has no [render].

```
error[live_route_without_render]: a live [route]'s operation has no [render]
 --> src/orders.ts:1:4
  |
1 | // [route] .order_page
  |    ^^^^^^^^^^^^^^^^^^^ nothing to send again
  |
  = in: [route] .order_page
  = why: what is sent again when a table changes is the page the [render] returns
  = help: write the operation's `// [render]`
```

## `live_route_writes`

a live [route]'s operation writes.

```
error[live_route_writes]: a live [route]'s operation writes
 --> src/orders.ts:1:4
  |
1 | // [route] .order_page
  |    ^^^^^^^^^^^^^^^^^^^ its [handle] writes or dispatches
  |
  = in: [route] .order_page
  = why: a live page is rendered again on every change, and each time its [handle] runs again, so it may only read
  = help: move the write to an operation of its own, and keep the live page a read
```

## `request_phase_missing`

a request is missing a phase.

```
error[request_phase_missing]: a request is missing a phase
 --> src/orders.ts:1:4
  |
1 | // [route] .get_order
  |    ^^^^^^^^^^^^^^^^^^ this request has no [render]
  |
  = in: [route] .get_order
  = why: a request is routed, read, written and rendered: it has a [route], a [prefetch], a [handle] and a [render]
  = help: write the operation's `// [render]` above an exported function that does it
```

## `worker_in_zig`

a [worker] is written in Zig.

```
error[worker_in_zig]: a [worker] is written in Zig
 --> handlers/orders.zig:1:4
  |
1 | // [worker] .charge_payment
  |    ^^^^^^^^^^^^^^^^^^^^^^^^ a worker in a Zig file
  |
  = in: [worker] .charge_payment
  = why: workers run in the TypeScript sidecar's worker processes; Zig workers are not built yet
  = help: write the worker in a `.ts` file
```

## `worker_has_phase`

a worker has a phase a worker cannot have.

```
error[worker_has_phase]: a worker has a phase a worker cannot have
 --> src/orders.ts:3:4
  |
2 |
3 | // [render] .charge_payment
  |    ^^^^^^^^^^^^^^^^^^^^^^^^ a worker has no [render]
  |
  = in: [render] .charge_payment
  = why: a worker is one function, run for a dispatch: the operation it names has the [prefetch] and [handle] that record its run
  = help: remove the [render], or give it to an operation of its own that the worker names with `operation.<name>(id, data)`
```

## `cron_in_zig`

a [cron] is written in Zig.

```
error[cron_in_zig]: a [cron] is written in Zig
 --> handlers/orders.zig:1:4
  |
1 | // [cron] .purge_carts
  |    ^^^^^^^^^^^^^^^^^^^ a cron in a Zig file
  |
  = in: [cron] .purge_carts
  = why: a cron's [handle] runs in the TypeScript sidecar; Zig crons are not built yet
  = help: write the cron and its [prefetch] and [handle] in a `.ts` file
```

## `cron_has_phase`

a cron has a phase a cron cannot have.

```
error[cron_has_phase]: a cron has a phase a cron cannot have
 --> src/orders.ts:3:4
  |
2 |
3 | // [route] .purge_carts
  |    ^^^^^^^^^^^^^^^^^^^^ a cron has no [route]
  |
  = in: [route] .purge_carts
  = why: a cron runs on its schedule, with no request and no page: it has a [prefetch] and a [handle]
  = help: remove the [route]
```

## `cron_phase_missing`

a cron is missing a phase.

```
error[cron_phase_missing]: a cron is missing a phase
 --> src/orders.ts:1:4
  |
1 | // [cron] .purge_carts
  |    ^^^^^^^^^^^^^^^^^^^ this cron has no [handle]
  |
  = in: [cron] .purge_carts
  = why: a cron reads what is due in its [prefetch] and does it in its [handle]
  = help: write the cron's `// [handle]` in its file, under the `// [cron]` and its `// every`
```

## `cron_phase_in_other_file`

a cron's phase is not in the file of its [cron].

```
error[cron_phase_in_other_file]: a cron's phase is not in the file of its [cron]
 --> src/purge_handle.ts:1:4
  |
1 | // [handle] .purge_carts
  |    ^^^^^^^^^^^^^^^^^^^^^ not in the [cron]'s file
 --> src/purge.ts:1:4
  |
1 | // [cron] .purge_carts
  |    ^^^^^^^^^^^^^^^^^^^ the cron is declared here
  |
  = in: [handle] .purge_carts
  = why: a cron and its phases are written in one file, read as one
  = help: move this phase into the file of its `// [cron]`
```

## `cron_handle_without_function`

a cron's [handle] has no function under it.

```
error[cron_handle_without_function]: a cron's [handle] has no function under it
 --> src/orders.ts:3:4
  |
2 |
3 | // [handle] .purge_carts
  |    ^^^^^^^^^^^^^^^^^^^^^ no function under it
  |
  = in: [handle] .purge_carts
  = why: a cron's [handle] is what the cron does, so it cannot be left out
  = help: write an exported function on the first line under the annotation and its directives: `export function name(` or `export const name = (` in TypeScript, `pub fn name(` in Zig
```

## `crons_too_many`

a project has more than 16 crons.

```
error[crons_too_many]: a project has more than 16 crons
 --> src/crons.ts:1:4
  |
1 | // [cron] .crons_seventeenth
  |    ^^^^^^^^^^^^^^^^^^^^^^^^^ cron 17 and on
  |
  = in: [cron] .crons_seventeenth
  = why: the server runs one cron at a time, and the last of 16 due together waits for the other 15
  = help: let one cron serve several kinds of work, each its own query for what is due
```

## `cron_prefetch_needs_request`

a cron's [prefetch] reads something only a request has.

```
error[cron_prefetch_needs_request]: a cron's [prefetch] reads something only a request has
 --> src/orders.ts:1:4
  |
1 | // [prefetch] .purge_carts
  |    ^^^^^^^^^^^^^^^^^^^^^^^ the server cannot run this with no request
  |
  = in: [prefetch] .purge_carts
  = why: the server runs a cron's prefetch with no request, so each query's parameters are the operation's time or a number
  = help: pass `ctx.now` or a number, and do any arithmetic in SQL: `WHERE created_at < ?1 - 86400000`, given `ctx.now`
```

## `submitted_has_render`

an operation a worker submits has a [render].

```
error[submitted_has_render]: an operation a worker submits has a [render]
 --> src/orders.ts:3:4
  |
2 |
3 | // [render] .payment_done
  |    ^^^^^^^^^^^^^^^^^^^^^^ nothing renders it
  |
  = in: [render] .payment_done
  = why: an operation a worker submits has no address and no request, so it has no page
  = help: remove the [render]: it has a [prefetch] and a [handle]
```

## `submitted_phase_missing`

an operation a worker submits is missing a phase.

```
error[submitted_phase_missing]: an operation a worker submits is missing a phase
 --> src/orders.ts:1:4
  |
1 | // [handle] .payment_done
  |    ^^^^^^^^^^^^^^^^^^^^^^ no [prefetch], and a worker submits it
  |
  = in: [handle] .payment_done
  = why: the framework records a worker's run by running the operation it names, which reads in its [prefetch] and writes in its [handle]
  = help: write the operation's `// [prefetch]` above an exported function that does it
```

## `submitted_handle_without_function`

the [handle] of an operation a worker submits has no function under it.

```
error[submitted_handle_without_function]: the [handle] of an operation a worker submits has no function under it
 --> src/orders.ts:3:4
  |
2 |
3 | // [handle] .purge_carts
  |    ^^^^^^^^^^^^^^^^^^^^^ no function under it
  |
  = in: [handle] .purge_carts
  = why: the framework records a worker's run with what that [handle] writes
  = help: write an exported function on the first line under the annotation and its directives: `export function name(` or `export const name = (` in TypeScript, `pub fn name(` in Zig
```

## `worker_timeout_missing`

a [worker] has no `// timeout`.

```
error[worker_timeout_missing]: a [worker] has no `// timeout`
 --> src/orders.ts:1:4
  |
1 | // [worker] .charge_payment
  |    ^^^^^^^^^^^^^^^^^^^^^^^^ no timeout
  |
  = in: [worker] .charge_payment
  = why: a running worker holds one of the server's places for workers until it ends, so how long it may run is said, with no default
  = help: write its timeout on the line after the annotation, from 1s to 10m: `// timeout 30s`
```

## `worker_timeout_repeated`

a [worker] has a second `// timeout`.

```
error[worker_timeout_repeated]: a [worker] has a second `// timeout`
 --> src/orders.ts:3:1
  |
2 | // timeout 30s
3 | // timeout 1m
  | ^^^^^^^^^^^^^ a second timeout
  |
  = in: [worker] .charge_payment
  = why: a worker has one timeout, and of two the build could not say which holds
  = help: keep one `// timeout`
```

## `worker_timeout_not_a_duration`

a worker's timeout is not a duration.

```
error[worker_timeout_not_a_duration]: a worker's timeout is not a duration
 --> src/orders.ts:2:12
  |
1 | // [worker] .charge_payment
2 | // timeout 30
  |            ^^ not a number and a unit
  |
  = in: [worker] .charge_payment
  = why: a timeout is a whole number and its unit with no space, so that it reads one way
  = help: write a whole number and `s` or `m`, from 1s to 10m: `// timeout 30s`, `// timeout 2m`
```

## `worker_timeout_unit`

a worker's timeout has a unit that is not `s` or `m`.

```
error[worker_timeout_unit]: a worker's timeout has a unit that is not `s` or `m`
 --> src/orders.ts:2:12
  |
1 | // [worker] .charge_payment
2 | // timeout 1h
  |            ^^ not s (seconds) or m (minutes)
  |
  = in: [worker] .charge_payment
  = why: a timeout is from 1s to 10m, in seconds or minutes
  = help: write it in seconds or minutes: `// timeout 30s`, `// timeout 2m`
```

## `worker_timeout_zero`

a worker's timeout is zero.

```
error[worker_timeout_zero]: a worker's timeout is zero
 --> src/orders.ts:2:12
  |
1 | // [worker] .charge_payment
2 | // timeout 0s
  |            ^^ zero
  |
  = in: [worker] .charge_payment
  = why: a run with no time is ended before it starts
  = help: give it time, from 1s to 10m: `// timeout 30s`
```

## `worker_timeout_too_long`

a worker's timeout is over 10 minutes.

```
error[worker_timeout_too_long]: a worker's timeout is over 10 minutes
 --> src/orders.ts:2:12
  |
1 | // [worker] .charge_payment
2 | // timeout 20m
  |            ^^^ too long
  |
  = in: [worker] .charge_payment
  = why: a running worker holds one of the server's 16 places for workers while it runs, and while every place is held no other worker runs
  = help: split the job into workers that each name an operation that dispatches the next, each from 1s to 10m
```

## `worker_failed_missing`

a [worker] does not say what runs when it fails.

```
error[worker_failed_missing]: a [worker] does not say what runs when it fails
 --> src/orders.ts:1:4
  |
1 | // [worker] .charge_payment
  |    ^^^^^^^^^^^^^^^^^^^^^^^^ no `// failed`
  |
  = in: [worker] .charge_payment
  = why: a run that throws or passes its timeout is recorded by an operation, and the worker names which, with no default
  = help: name the operation that records a failed run: `// failed .payment_failed`
```

## `worker_failed_repeated`

a [worker] has a second `// failed`.

```
error[worker_failed_repeated]: a [worker] has a second `// failed`
 --> src/orders.ts:3:1
  |
2 | // failed .payment_failed
3 | // failed .refund
  | ^^^^^^^^^^^^^^^^^ a second `// failed`
  |
  = in: [worker] .charge_payment
  = why: a worker has one operation that runs when it fails
  = help: keep one `// failed .operation`
```

## `worker_failed_names_nothing`

a worker's `// failed` names no operation.

```
error[worker_failed_names_nothing]: a worker's `// failed` names no operation
 --> src/orders.ts:2:11
  |
1 | // [worker] .charge_payment
2 | // failed payment_failed
  |           ^^^^^^^^^^^^^^ no operation named
  |
  = in: [worker] .charge_payment
  = why: the framework submits the named operation when a run of the worker fails
  = help: write the operation's name with its dot: `// failed .payment_failed`
```

## `worker_failed_not_one_name`

a worker's `// failed` is not one operation's name.

```
error[worker_failed_not_one_name]: a worker's `// failed` is not one operation's name
 --> src/orders.ts:2:11
  |
1 | // [worker] .charge_payment
2 | // failed .payment_failed .refund
  |           ^^^^^^^^^^^^^^^^^^^^^^^ not one name
  |
  = in: [worker] .charge_payment
  = why: a worker has one operation that runs when it fails
  = help: write one name with its dot and nothing after it: `// failed .payment_failed`
```

## `body_max_too_small`

the project's body limit is smaller than a worker's failure operation is given.

```
error[body_max_too_small]: the project's body limit is smaller than a worker's failure operation is given
 --> src/orders.ts:1:4
  |
1 | // [worker] .charge_payment
  |    ^^^^^^^^^^^^^^^^^^^^^^^^ a worker, and a body limit of 4096 (the default)
  |
  = in: [worker] .charge_payment
  = why: a worker's failure operation is given the data the worker was dispatched with, its name and how it ended, as its `data`
  = help: set `body_max = 4208` or more in `.tigerweb`
```

## `cron_every_missing`

a [cron] has no `// every`.

```
error[cron_every_missing]: a [cron] has no `// every`
 --> src/orders.ts:1:4
  |
1 | // [cron] .purge_carts
  |    ^^^^^^^^^^^^^^^^^^^ no interval
  |
  = in: [cron] .purge_carts
  = why: a cron runs on its interval, which has no default
  = help: write its interval on the line after the annotation, from 1s to 24h: `// every 1m`
```

## `cron_every_repeated`

a [cron] has a second `// every`.

```
error[cron_every_repeated]: a [cron] has a second `// every`
 --> src/orders.ts:3:1
  |
2 | // every 1h
3 | // every 2h
  | ^^^^^^^^^^^ a second `// every`
  |
  = in: [cron] .purge_carts
  = why: a cron has one interval, and of two the build could not say which holds
  = help: keep one `// every`
```

## `cron_every_not_a_duration`

a cron's interval is not a duration.

```
error[cron_every_not_a_duration]: a cron's interval is not a duration
 --> src/orders.ts:2:10
  |
1 | // [cron] .purge_carts
2 | // every 1 h
  |          ^^^ not a number and a unit
  |
  = in: [cron] .purge_carts
  = why: an interval is a whole number and its unit with no space, so that it reads one way
  = help: write a whole number and `s`, `m` or `h`, from 1s to 24h: `// every 30s`, `// every 5m`, `// every 1h`
```

## `cron_every_unit`

a cron's interval has a unit that is not `s`, `m` or `h`.

```
error[cron_every_unit]: a cron's interval has a unit that is not `s`, `m` or `h`
 --> src/orders.ts:2:10
  |
1 | // [cron] .purge_carts
2 | // every 2d
  |          ^^ not s (seconds), m (minutes) or h (hours)
  |
  = in: [cron] .purge_carts
  = why: an interval is from 1s to 24h, in seconds, minutes or hours
  = help: write it in seconds, minutes or hours: `// every 30s`, `// every 5m`, `// every 1h`
```

## `cron_every_zero`

a cron's interval is zero.

```
error[cron_every_zero]: a cron's interval is zero
 --> src/orders.ts:2:10
  |
1 | // [cron] .purge_carts
2 | // every 0m
  |          ^^ zero
  |
  = in: [cron] .purge_carts
  = why: a cron with no interval would run without pause
  = help: give it an interval, from 1s to 24h: `// every 1m`
```

## `cron_every_too_long`

a cron's interval is over 24 hours.

```
error[cron_every_too_long]: a cron's interval is over 24 hours
 --> src/orders.ts:2:10
  |
1 | // [cron] .purge_carts
2 | // every 48h
  |          ^^^ too long
  |
  = in: [cron] .purge_carts
  = why: the schedule is not kept across a restart, so a longer interval would promise a period the server does not keep
  = help: keep what is due at a time of day in a table with a time column, read by a cron that runs more often: `// every 1h`
```

## `render_status_missing`

a [render] does not show a status its [handle] returns.

```
error[render_status_missing]: a [render] does not show a status its [handle] returns
 --> src/orders.ts:6:4
  |
5 |
6 | // [render] .place_order
  |    ^^^^^^^^^^^^^^^^^^^^^ no branch for `sold_out`
 --> src/orders.ts:2:38
  |
1 | export function handle(ctx, db) {
2 |   if (!ctx.prefetched.stock) return "sold_out";
  |                                      ^^^^^^^^ returned here
  |
  = in: [render] .place_order
  = why: the build checks that every outcome of a handle has a page, branch by branch
  = help: add a branch for it: `case "sold_out":` or `if (ctx.status === "sold_out")`
```

## `status_not_literal`

a [handle] returns a status the build cannot read.

```
error[status_not_literal]: a [handle] returns a status the build cannot read
 --> src/orders.ts:4:10
  |
3 |   const status = pick(ctx.prefetched.stock);
4 |   return status;
  |          ^^^^^^ not a status written out
  |
  = in: [handle] .place_order
  = why: an operation's statuses are collected from its handle's own returns, and its render is checked against each, so every return writes its status out
  = help: return the status itself: `return "sold_out";`, `return full ? "sold_out" : "ok";` or `return { status: "ok", session: "signOut" };`
```

## `status_spelling`

a [handle] returns a status that is not lowercase letters, digits and `_`.

```
error[status_spelling]: a [handle] returns a status that is not lowercase letters, digits and `_`
 --> src/orders.ts:3:37
  |
2 | export function handle(ctx, db) {
3 |   if (!ctx.prefetched.stock) return "sold-out";
  |                                     ^^^^^^^^^^ not lowercase letters, digits and `_`
  |
  = in: [handle] .place_order
  = why: a status crosses to every language by its name, which each writes as an identifier, and an empty status names none
  = help: write the status in lowercase letters, digits and `_`: `return "sold_out";`
```

## `write_before_refusal`

a [handle] refuses after it has written.

```
error[write_before_refusal]: a [handle] refuses after it has written
 --> src/orders.ts:4:30
  |
3 |   db.execute("UPDATE stock SET held = 1 WHERE id = ?1", ctx.id).expectRows(1);
4 |   if (!ctx.data.paid) return "unpaid";
  |                              ^^^^^^^^ a refusal after a write
 --> src/orders.ts:3:3
  |
2 | export function handle(ctx, db) {
3 |   db.execute("UPDATE stock SET held = 1 WHERE id = ?1", ctx.id).expectRows(1);
  |   ^^^^^^^^^^ the write it follows
  |
  = in: [handle] .place_order
  = why: a status that is not `ok` is a refusal, and a refusal changes nothing: the server commits none of the writes and dispatches of an answer that refuses
  = help: decide before writing: move the check above the write; if the writes are meant to stay, say so: `return { status: "invalid_password", keep: true };`
```

## `keep_without_write`

a [handle] returns `keep: true` that keeps nothing.

```
error[keep_without_write]: a [handle] returns `keep: true` that keeps nothing
 --> src/orders.ts:3:50
  |
2 | export function handle(ctx, db) {
3 |   if (!ctx.data.paid) return { status: "unpaid", keep: true };
  |                                                  ^^^^ nothing to keep
  |
  = in: [handle] .place_order
  = why: `keep: true` says that a refusal's writes stay, so it is written only on a status that is not `ok` and that a write comes before
  = help: remove it: `return { status: "invalid_password" };`, or `return "ok";`
```

## `write_rows_unstated`

a write that can miss does not say how many rows it changes.

```
error[write_rows_unstated]: a write that can miss does not say how many rows it changes
 --> src/orders.ts:3:3
  |
2 | export function handle(ctx, db) {
3 |   db.execute("UPDATE orders SET paid = 1 WHERE id = ?1", ctx.id);
  |   ^^^^^^^^^^ an UPDATE: how many rows?
  |
  = in: [handle] .pay_order
  = why: only an INSERT of one row with no conflict clause makes exactly one row or fails; any other write can change no row, or more than one; the server compares the rows the write says with the rows SQLite changed (not those a trigger or a foreign key's action changed), and fails the operation, nothing saved, when they differ; the count is a whole number written out, or "any"
  = help: an UPDATE says its rows after the call: `db.execute("UPDATE orders SET paid = 1 WHERE id = ?1", ctx.id).expectRows(1);`, or `.expectRows("any")` for a write that may rightly change any number
```

## `status_name_invalid`

a [handle] returns a status whose name is not snake_case.

```
error[status_name_invalid]: a [handle] returns a status whose name is not snake_case
 --> src/orders.ts:3:11
  |
2 | export function handle(ctx, db) {
3 |   return "1st_try";
  |           ^^^^^^^ `1st_try` is not snake_case (at most 255 characters)
  |
  = in: [handle] .place_order
  = why: a status crosses to every language by its name, which each writes as an identifier
  = help: rename the status in snake_case, lowercase letters, digits and `_`, beginning with a letter: `return "sold_out";`
```

## `statuses_too_many`

a project's handlers return more statuses than a project may have.

```
error[statuses_too_many]: a project's handlers return more statuses than a project may have
 --> src/orders.ts:3:11
  |
2 | export function handle(ctx, db) {
3 |   return "gift_wrap_unavailable";
  |           ^^^^^^^^^^^^^^^^^^^^^ `gift_wrap_unavailable` is one past the limit
  |
  = in: [handle] .place_order
  = why: the server holds an operation's status in one byte, and keeps two of its values for the framework's own statuses
  = help: let operations share statuses (`not_found`, `invalid`) rather than each its own
```

## `worker_not_declared`

a [handle] dispatches a worker that does not exist.

```
error[worker_not_declared]: a [handle] dispatches a worker that does not exist
 --> src/orders.ts:3:10
  |
2 | export function handle(ctx, db) {
3 |   worker.charge_payment(ctx.id, { cents: 500 });
  |          ^^^^^^^^^^^^^^ no `[worker] .charge_payment`
  |
  = in: [handle] .place_order
  = why: a dispatch is committed with the handle's writes, so its worker must be one the build knows
  = help: declare the worker: `// [worker] .charge_payment` above its function, with its `// timeout` and `// failed`
```

## `worker_names_missing_operation`

a worker names an operation that does not exist.

```
error[worker_names_missing_operation]: a worker names an operation that does not exist
 --> src/orders.ts:3:13
  |
2 | export async function charge(ctx, db) {
3 |   operation.payment_done(ctx.id, {});
  |             ^^^^^^^^^^^^ no operation `.payment_done`
  |
  = in: [worker] .charge_payment
  = why: the framework records a worker's run by submitting the operation it names
  = help: write the operation `.payment_done` with a `// [prefetch]` and a `// [handle]`, or fix the name
```

## `worker_names_worker`

a worker names another worker as the operation that records its run.

```
error[worker_names_worker]: a worker names another worker as the operation that records its run
 --> src/orders.ts:3:13
  |
2 | export async function charge(ctx, db) {
3 |   operation.send_receipt(ctx.id, {});
  |             ^^^^^^^^^^^^ `.send_receipt` is a worker
  |
  = in: [worker] .charge_payment
  = why: the operation that records a run has a [prefetch] and a [handle], and a worker has neither
  = help: name an operation with a [prefetch] and a [handle]; to start `.send_receipt`, dispatch it from a [handle] with `worker.send_receipt(id, data)`
```

## `worker_names_cron`

a worker names a cron as the operation that records its run.

```
error[worker_names_cron]: a worker names a cron as the operation that records its run
 --> src/orders.ts:3:11
  |
2 | // timeout 30s
3 | // failed .purge_carts
  |           ^^^^^^^^^^^^ `.purge_carts` is a cron
  |
  = in: [worker] .charge_payment
  = why: a cron runs on its own schedule, and is not submitted for a run
  = help: name an operation of its own, with a [prefetch] and a [handle]
```

## `worker_names_live_route`

a worker names a live page's operation.

```
error[worker_names_live_route]: a worker names a live page's operation
 --> src/orders.ts:3:13
  |
2 | export async function charge(ctx, db) {
3 |   operation.order_page(ctx.id, {});
  |             ^^^^^^^^^^ `.order_page` is live
  |
  = in: [worker] .charge_payment
  = why: an operation a worker names writes, and a live page is a read that is rendered again on every change
  = help: name an operation of its own that writes, and keep `.order_page` a read
```

## `worker_names_handle_without_function`

a worker names an operation whose [handle] has no function.

```
error[worker_names_handle_without_function]: a worker names an operation whose [handle] has no function
 --> src/orders.ts:3:13
  |
2 | export async function charge(ctx, db) {
3 |   operation.list_orders(ctx.id, {});
  |             ^^^^^^^^^^^ `.list_orders` has no [handle] function
  |
  = in: [worker] .charge_payment
  = why: the framework records a worker's run with what the operation's [handle] writes
  = help: write the [handle] of `.list_orders` as a function
```

## `worker_names_zig_operation`

a worker names an operation written in Zig.

```
error[worker_names_zig_operation]: a worker names an operation written in Zig
 --> src/orders.ts:3:11
  |
2 | // timeout 30s
3 | // failed .payment_failed
  |           ^^^^^^^^^^^^^^^ `.payment_failed` is written in Zig
  |
  = in: [worker] .charge_payment
  = why: a worker's operations run in the TypeScript sidecar, as workers do; Zig ones are not built yet
  = help: write `.payment_failed` in a `.ts` file
```

## `worker_calls_failure_operation`

a worker calls an operation that runs when a worker fails.

```
error[worker_calls_failure_operation]: a worker calls an operation that runs when a worker fails
 --> src/orders.ts:5:13
  |
4 | export async function charge(ctx, db) {
5 |   operation.refund_failed(ctx.id, {});
  |             ^^^^^^^^^^^^^ `.refund_failed` runs when a worker fails
 --> src/refunds.ts:3:11
  |
2 | // timeout 30s
3 | // failed .refund_failed
  |           ^^^^^^^^^^^^^^ named here, by a worker's `// failed`
  |
  = in: [worker] .charge_payment
  = why: the framework submits a worker's failure operation itself, when a run of that worker fails
  = help: to fail, throw: the framework then submits the operation this worker's `// failed` names
```

## `sdk_imported_as_namespace`

the SDK is imported as a namespace.

```
error[sdk_imported_as_namespace]: the SDK is imported as a namespace
 --> src/orders.ts:1:22
  |
1 | import * as sdk from "tigerweb-node";
  |                      ^^^^^^^^^^^^^^^ `import * as`
  |
  = why: the build reads every use of `worker` and `operation` only when the SDK is imported by name
  = help: import the SDK by name, in one statement: `import { worker } from "tigerweb-node";`
```

## `sdk_imported_by_default`

the SDK is imported by default.

```
error[sdk_imported_by_default]: the SDK is imported by default
 --> src/orders.ts:1:17
  |
1 | import sdk from "tigerweb-node";
  |                 ^^^^^^^^^^^^^^^ a default import
  |
  = why: the build reads every use of `worker` and `operation` only when the SDK is imported by name
  = help: import the SDK by name, in one statement: `import { worker } from "tigerweb-node";`
```

## `sdk_required`

the SDK is loaded with `require`.

```
error[sdk_required]: the SDK is loaded with `require`
 --> src/orders.ts:1:21
  |
1 | const sdk = require("tigerweb-node");
  |                     ^^^^^^^^^^^^^^^ required
  |
  = why: the build reads every use of `worker` and `operation` only when the SDK is imported by name
  = help: import the SDK by name, in one statement: `import { worker } from "tigerweb-node";`
```

## `sdk_imported_at_run_time`

the SDK is imported at run time.

```
error[sdk_imported_at_run_time]: the SDK is imported at run time
 --> src/orders.ts:1:26
  |
1 | const sdk = await import("tigerweb-node");
  |                          ^^^^^^^^^^^^^^^ `import(...)`
  |
  = why: the build reads every use of `worker` and `operation` only when the SDK is imported by name
  = help: import the SDK by name, in one statement: `import { worker } from "tigerweb-node";`
```

## `sdk_exported_again`

the SDK is exported again from a handler file.

```
error[sdk_exported_again]: the SDK is exported again from a handler file
 --> src/orders.ts:1:24
  |
1 | export { worker } from "tigerweb-node";
  |                        ^^^^^^^^^^^^^^^ `export ... from`
  |
  = why: the build reads every use of `worker` and `operation` only when the SDK is imported by name, in each file that uses it
  = help: import from the SDK in each file itself: `import { worker } from "tigerweb-node";`
```

## `sdk_path_imported`

a path into the SDK is imported.

```
error[sdk_path_imported]: a path into the SDK is imported
 --> src/orders.ts:1:24
  |
1 | import { worker } from "tigerweb-node/src/worker";
  |                        ^^^^^^^^^^^^^^^^^^^^^^^^^^ a path into the SDK
  |
  = why: the SDK exports only its root, which is what the build reads
  = help: import the SDK by name, in one statement: `import { worker } from "tigerweb-node";`
```

## `sdk_named_outside_import`

the SDK's name is written other than as the source of an import.

```
error[sdk_named_outside_import]: the SDK's name is written other than as the source of an import
 --> src/orders.ts:1:14
  |
1 | const name = "tigerweb-node";
  |              ^^^^^^^^^^^^^^^ not an import
  |
  = why: the build reads every use of `worker` and `operation` only when the SDK is imported by name
  = help: import the SDK by name, in one statement: `import { worker } from "tigerweb-node";`
```

## `name_imported_from_other_module`

`worker` or `operation` is imported from a module that is not the SDK.

```
error[name_imported_from_other_module]: `worker` or `operation` is imported from a module that is not the SDK
 --> src/orders.ts:1:10
  |
1 | import { worker } from "./jobs";
  |          ^^^^^^ `worker` from another module
  |
  = why: in handler files `worker` and `operation` are the SDK's names, so the build can read every dispatch and every operation a worker names
  = help: import it from the SDK, or give the other module's export another name: `import { jobs } from "./jobs";`
```

## `worker_used_outside_handle`

`worker` is used outside the body of a [handle].

```
error[worker_used_outside_handle]: `worker` is used outside the body of a [handle]
 --> src/orders.ts:2:3
  |
1 | function charge(id: string) {
2 |   worker.charge_payment(id, {});
  |   ^^^^^^ outside a [handle]
  |
  = why: a dispatch is committed with its handle's writes, so only a [handle] dispatches, itself
  = help: dispatch from the [handle]'s own body: `worker.charge_payment(ctx.id, data);`
```

## `worker_not_called`

`worker` is used other than as a call.

```
error[worker_not_called]: `worker` is used other than as a call
 --> src/orders.ts:3:20
  |
2 | export function handle(ctx, db) {
3 |   const dispatch = worker;
  |                    ^^^^^^ not a call
  |
  = in: [handle] .place_order
  = why: the build reads every dispatch as `worker.<name>(...)` with the name written out
  = help: call it where you dispatch: `worker.charge_payment(ctx.id, data);`; it cannot be renamed, passed on, stored or indexed
```

## `worker_call_in_template`

`worker` is called inside a template literal.

```
error[worker_call_in_template]: `worker` is called inside a template literal
 --> src/orders.ts:3:16
  |
2 | export function handle(ctx, db) {
3 |   const note = `${worker.charge_payment(ctx.id, {})}`;
  |                ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ inside a template
  |
  = in: [handle] .place_order
  = why: the build does not read calls inside a template literal
  = help: make the call a statement of its own: `worker.charge_payment(ctx.id, data);`
```

## `operation_used_outside_worker`

`operation` is used outside the body of a [worker].

```
error[operation_used_outside_worker]: `operation` is used outside the body of a [worker]
 --> src/orders.ts:2:3
  |
1 | function done(id: string) {
2 |   operation.payment_done(id, {});
  |   ^^^^^^^^^ outside a [worker]
  |
  = why: only a worker names the operation that records its run, and it does so itself
  = help: name it in the [worker]'s own body: `operation.payment_done(ctx.id, data);`
```

## `operation_not_called`

`operation` is used other than as a call.

```
error[operation_not_called]: `operation` is used other than as a call
 --> src/orders.ts:3:18
  |
2 | export async function charge(ctx, db) {
3 |   const record = operation;
  |                  ^^^^^^^^^ not a call
  |
  = in: [worker] .charge_payment
  = why: the build reads every operation a worker names as `operation.<name>(...)`
  = help: call it: `operation.payment_done(ctx.id, data);`; it cannot be renamed, passed on or stored
```

## `operation_indexed`

`operation` is indexed rather than called by name.

```
error[operation_indexed]: `operation` is indexed rather than called by name
 --> src/orders.ts:3:3
  |
2 | export async function charge(ctx, db) {
3 |   operation[ctx.data.next](ctx.id, {});
  |   ^^^^^^^^^ a computed name
  |
  = in: [worker] .charge_payment
  = why: the build reads every operation a worker names, so each is written out
  = help: write the name out: `operation.payment_done(ctx.id, data);`
```

## `operation_call_in_template`

`operation` is called inside a template literal.

```
error[operation_call_in_template]: `operation` is called inside a template literal
 --> src/orders.ts:3:7
  |
2 | export async function charge(ctx, db) {
3 |   log(`${operation.payment_done(ctx.id, {})}`);
  |       ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ inside a template
  |
  = in: [worker] .charge_payment
  = why: the build does not read calls inside a template literal
  = help: make the call a statement of its own: `operation.payment_done(ctx.id, data);`
```

## `worker_db_not_named`

a worker's second parameter is not named `db`.

```
error[worker_db_not_named]: a worker's second parameter is not named `db`
 --> src/orders.ts:2:1
  |
1 | // [worker] .charge_payment
2 | export async function charge(ctx, reads) {
  | ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ the second parameter
  |
  = in: [worker] .charge_payment
  = why: a worker reads through `db`, so that the build reads every query it makes
  = help: name it `db`: `export async function charge(ctx, db) {`
```

## `worker_db_not_called`

a worker uses `db` other than as `db.query(...)` or `db.queryAll(...)`.

```
error[worker_db_not_called]: a worker uses `db` other than as `db.query(...)` or `db.queryAll(...)`
 --> src/orders.ts:3:21
  |
2 | export async function charge(ctx, db) {
3 |   const rows = load(db, ctx.id);
  |                     ^^ not a query
  |
  = in: [worker] .charge_payment
  = why: the build reads every query a worker makes, so `db` is only called
  = help: read with `db.query("SELECT ...", ctx.id)`; `db` cannot be renamed, passed on or stored
```

## `worker_sql_not_literal`

a worker reads with SQL that is not written out.

```
error[worker_sql_not_literal]: a worker reads with SQL that is not written out
 --> src/orders.ts:3:32
  |
2 | export async function charge(ctx, db) {
3 |   const order = await db.query(`SELECT * FROM orders WHERE id = ${ctx.id}`);
  |                                ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ not one string literal
  |
  = in: [worker] .charge_payment
  = why: the build reads every statement a worker can run, so its SQL is one string literal
  = help: write the SQL out and pass values as parameters: `db.query("SELECT ... WHERE id = ?1", ctx.id)`
```

## `worker_sql_not_select`

a worker's SQL is not a SELECT.

```
error[worker_sql_not_select]: a worker's SQL is not a SELECT
 --> src/orders.ts:3:18
  |
2 | export async function charge(ctx, db) {
3 |   await db.query("UPDATE orders SET paid = 1 WHERE id = ?1", ctx.id);
  |                  ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ not a SELECT
  |
  = in: [worker] .charge_payment
  = why: a worker reads, and what it does is recorded by the operation it names
  = help: read with SELECT, and write in the [handle] of the operation the worker names
```

## `route_async`

a [route] is async.

```
error[route_async]: a [route] is async
 --> src/orders.ts:2:8
  |
1 | // [route] .get_order
2 | export async function route(req) {
  |        ^^^^^ async
  |
  = in: [route] .get_order
  = why: a route reads the request and returns the id and data at once
  = help: remove `async`; work that waits belongs in a [worker]
```

## `route_returns_body`

a [route] returns `body`.

```
error[route_returns_body]: a [route] returns `body`
 --> src/orders.ts:3:31
  |
2 | export function route(req) {
3 |   return { id: req.params.id, body: { tab: req.params.tab } };
  |                               ^^^^ `data`, not `body`
  |
  = in: [route] .get_order
  = why: the later phases are given what a route returns as `data`, and a key named otherwise is read by nothing
  = help: return `{ id, data: { ... } }`: `req.body` is the request's own
```

## `route_params_returned`

a [route] returns `params`.

```
error[route_params_returned]: a [route] returns `params`
 --> src/orders.ts:3:31
  |
2 | export function route(req) {
3 |   return { id: req.params.id, params: { tab: req.params.tab } };
  |                               ^^^^^^ `params` is read by nothing
  |
  = in: [route] .get_order
  = why: a route passes on an id and `data`, and nothing else: path and query parameters reach only `route`, as `req.params`, so a later phase is given what it needs in `data`
  = help: pass what a later phase needs in `data`: `return { id: req.params.id, data: { tab: req.params.tab } };`
```

## `handle_async`

a [handle] is async.

```
error[handle_async]: a [handle] is async
 --> src/orders.ts:2:8
  |
1 | // [handle] .place_order
2 | export async function handle(ctx, db) {
  |        ^^^^^ async
  |
  = in: [handle] .place_order
  = why: a handle's writes and status are taken when it returns, and what it does after an `await` is lost
  = help: remove `async`; work that waits belongs in a [worker], dispatched with `worker.<name>(id, data)`
```

## `render_async`

a [render] is async.

```
error[render_async]: a [render] is async
 --> src/orders.ts:2:8
  |
1 | // [render] .get_order
2 | export async function render(ctx) {
  |        ^^^^^ async
  |
  = in: [render] .get_order
  = why: the page is what a render returns, when it returns
  = help: remove `async`; read what the page needs in the [prefetch]
```

## `clock_read`

a handler reads the machine's clock.

```
error[clock_read]: a handler reads the machine's clock
 --> src/orders.ts:3:17
  |
2 | export function render(ctx) {
3 |   const today = Date.now();
  |                 ^^^^^^^^^^ `Date.now()` reads the clock
  |
  = in: [render] .get_order
  = why: a handler run again on the same operation (a live page, a replay, a test) must give the same answer
  = help: use the operation's time: `req.now` in a [route], `ctx.now` in a [prefetch], [handle] or [render]
```

## `randomness_unseeded`

a handler draws randomness that is not the operation's.

```
error[randomness_unseeded]: a handler draws randomness that is not the operation's
 --> src/orders.ts:3:16
  |
2 | export function handle(ctx, db) {
3 |   const code = Math.random();
  |                ^^^^^^^^^^^^^ `Math.random()` is not the operation's randomness
  |
  = in: [handle] .place_order
  = why: a handler run again on the same operation (a live page, a replay, a test) must give the same answer
  = help: use the operation's randomness: `req.random` in a [route], `ctx.random` in a [prefetch], [handle] or [render]
```

## `outside_reached`

a handler reaches outside the server.

```
error[outside_reached]: a handler reaches outside the server
 --> src/orders.ts:3:3
  |
2 | export function handle(ctx, db) {
3 |   fetch("https://example.com/charge");
  |   ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ `fetch()` reaches outside
  |
  = in: [handle] .place_order
  = why: a handler run again on the same operation must give the same answer, and the outside may answer differently
  = help: do it in a [worker], dispatched from the [handle] with `worker.<name>(id, data)`
```

## `handler_waits`

a handler waits.

```
error[handler_waits]: a handler waits
 --> src/orders.ts:3:3
  |
2 | export function handle(ctx, db) {
3 |   setTimeout(() => notify(ctx.id), 1000);
  |   ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ `setTimeout()` waits
  |
  = in: [handle] .place_order
  = why: a handler's answer is taken when it returns, and what runs after is lost
  = help: do the work that waits in a [worker], dispatched from the [handle]
```

## `templates_too_deep`

template literals are nested deeper than the build reads.

```
error[templates_too_deep]: template literals are nested deeper than the build reads
 --> src/orders.ts:3:31
  |
2 | export function render(ctx) {
3 |   return `${a ? `${b ? `${c ? `${d}` : ""}` : ""}` : ""}`;
  |                               ^^^^^^ nested too deep
  |
  = in: [render] .get_order
  = why: the build reads the code inside template literals, to a fixed depth
  = help: nest them less: build the inner part in a variable first
```

## `prefetch_parameters`

a [prefetch]'s parameters are not named `ctx` and `db`.

```
error[prefetch_parameters]: a [prefetch]'s parameters are not named `ctx` and `db`
 --> src/orders.ts:2:26
  |
1 | // [prefetch] .get_order
2 | export function prefetch(msg, db) {
  |                          ^^^ the build reads `ctx`, then `db`
  |
  = in: [prefetch] .get_order
  = why: the build reads a prefetch's queries by these names (`db.query`, `ctx.id`), and under other names reads none of them
  = help: name them `ctx` and `db`: `export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {`
```

## `prefetch_async`

a [prefetch] is async.

```
error[prefetch_async]: a [prefetch] is async
 --> src/orders.ts:2:8
  |
1 | // [prefetch] .get_order
2 | export async function prefetch(ctx, db) {
  |        ^^^^^ async
  |
  = in: [prefetch] .get_order
  = why: a prefetch declares what to read and the server reads it: it runs no query itself
  = help: remove `async` and return the queries: `return { order: db.query(...) };`
```

## `prefetch_waits`

a [prefetch] waits.

```
error[prefetch_waits]: a [prefetch] waits
 --> src/orders.ts:1:4
  |
1 | // [prefetch] .get_order
  |    ^^^^^^^^^^^^^^^^^^^^^ waits
  |
  = in: [prefetch] .get_order
  = why: `db.query` returns no rows in a prefetch: it declares a query, and the rows are in `ctx.prefetched` when the [handle] runs
  = help: remove `await`, `.then` and promises: `return { order: db.query(...) };`
```

## `prefetch_returns_no_object`

a [prefetch] does not return its queries in an object literal.

```
error[prefetch_returns_no_object]: a [prefetch] does not return its queries in an object literal
 --> src/orders.ts:1:4
  |
1 | // [prefetch] .get_order
  |    ^^^^^^^^^^^^^^^^^^^^^ not an object literal
  |
  = in: [prefetch] .get_order
  = why: the name each query is returned under is the name its rows have in `ctx.prefetched`
  = help: return an object literal: `return { order: db.query(...) };`
```

## `prefetch_returns_twice`

a [prefetch] has more than one `return`.

```
error[prefetch_returns_twice]: a [prefetch] has more than one `return`
 --> src/orders.ts:1:4
  |
1 | // [prefetch] .get_order
  |    ^^^^^^^^^^^^^^^^^^^^^ more than one return
  |
  = in: [prefetch] .get_order
  = why: a prefetch's queries are read from its one return
  = help: build the queries first and return them once: `return { order, lines };`
```

## `prefetch_value_not_query`

a [prefetch] returns something that is not one of its queries.

```
error[prefetch_value_not_query]: a [prefetch] returns something that is not one of its queries
 --> src/orders.ts:1:4
  |
1 | // [prefetch] .get_order
  |    ^^^^^^^^^^^^^^^^^^^^^ not a query
  |
  = in: [prefetch] .get_order
  = why: each name a prefetch returns is a query whose rows the [handle] reads
  = help: return only queries: `db.query(...)`, `db.queryAll(...)` or a name assigned one
```

## `prefetch_query_not_returned`

a [prefetch] makes a query it does not return.

```
error[prefetch_query_not_returned]: a [prefetch] makes a query it does not return
 --> src/orders.ts:1:4
  |
1 | // [prefetch] .get_order
  |    ^^^^^^^^^^^^^^^^^^^^^ a query not returned
  |
  = in: [prefetch] .get_order
  = why: the rows of a query are given to the [handle] under the name it is returned by
  = help: return every query under a name, or remove the one not needed
```

## `prefetch_order_differs`

a [prefetch] returns its queries in another order than it makes them.

```
error[prefetch_order_differs]: a [prefetch] returns its queries in another order than it makes them
 --> src/orders.ts:1:4
  |
1 | // [prefetch] .get_order
  |    ^^^^^^^^^^^^^^^^^^^^^ out of order
  |
  = in: [prefetch] .get_order
  = why: the server matches a query to its name by position, so the order is the same for the build, the server and the sidecar
  = help: return the queries in the order they are made, each once
```

## `prefetch_too_many_queries`

a [prefetch] declares more than 16 queries.

```
error[prefetch_too_many_queries]: a [prefetch] declares more than 16 queries
 --> src/orders.ts:1:4
  |
1 | // [prefetch] .get_order
  |    ^^^^^^^^^^^^^^^^^^^^^ too many queries
  |
  = in: [prefetch] .get_order
  = why: a page reads a few things, so a prefetch is held to 16 queries: one that needs more is better joined in SQL
  = help: join the reads in SQL, or read the rest in a worker
```

## `prefetch_sql_not_select`

a [prefetch]'s SQL is not a SELECT.

```
error[prefetch_sql_not_select]: a [prefetch]'s SQL is not a SELECT
 --> src/orders.ts:3:29
  |
2 | export function prefetch(ctx, db) {
3 |   return { order: db.query("DELETE FROM carts") };
  |                             ^^^^^^^^^^^^^^^^^ not a SELECT
  |
  = in: [prefetch] .get_order
  = why: the build holds each phase to its side of the database: a prefetch reads, a handle writes
  = help: read with SELECT here, and write in the [handle]
```

## `render_sql_not_select`

a [render]'s SQL is not a SELECT.

```
error[render_sql_not_select]: a [render]'s SQL is not a SELECT
 --> src/orders.ts:3:16
  |
2 | export function render(ctx) {
3 |   const sql = "UPDATE orders SET seen = 1";
  |                ^^^^^^^^^^^^^^^^^^^^^^^^^^ not a SELECT
  |
  = in: [render] .get_order
  = why: a render only shows the page: what it needs is read in the [prefetch], and writes are the [handle]'s
  = help: read what the page needs in the [prefetch], and write in the [handle]
```

## `handle_sql_not_write`

a [handle]'s SQL is not an INSERT, UPDATE or DELETE.

```
error[handle_sql_not_write]: a [handle]'s SQL is not an INSERT, UPDATE or DELETE
 --> src/orders.ts:3:15
  |
2 | export function handle(ctx, db) {
3 |   db.execute("SELECT * FROM orders WHERE id = ?1", ctx.id);
  |               ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ not a write
  |
  = in: [handle] .place_order
  = why: the build holds each phase to its side of the database: a prefetch reads, a handle writes
  = help: read in the [prefetch]: the rows are in `ctx.prefetched` when the [handle] runs
```

## `sql_names_reserved_table`

SQL names a table whose name begins with `tiger_web_`.

```
error[sql_names_reserved_table]: SQL names a table whose name begins with `tiger_web_`
 --> src/orders.ts:3:27
  |
2 | export function prefetch(ctx, db) {
3 |   return { log: db.query("SELECT * FROM tiger_web_log") };
  |                           ^^^^^^^^^^^^^^^^^^^^^^^^^^^ a name of the framework's own
  |
  = in: [prefetch] .get_order
  = why: tables named `tiger_web_...` are the framework's, and the server refuses a handler's SQL that names one
  = help: give the table another name
```

## `sql_not_literal`

SQL is not written out where it is run.

```
error[sql_not_literal]: SQL is not written out where it is run
 --> src/orders.ts:3:14
  |
2 | export function handle(ctx, db) {
3 |   db.execute(statements.paid, ctx.id);
  |              ^^^^^^^^^^^^^^^ not written out here
  |
  = in: [handle] .place_order
  = why: the build checks a phase's SQL, and the server runs a prefetch's queries itself, only by reading the SQL at the call; a constant, strings joined with `+` or a template with `${}` hide it from both
  = help: write the SQL at the call, as one string in any quotes, in backticks when it spans lines; a value is a parameter: `db.execute("UPDATE orders SET paid = 1 WHERE id = ?1", ctx.id)`
```

## `sql_too_long`

SQL is longer than the server runs.

```
error[sql_too_long]: SQL is longer than the server runs
 --> src/orders.ts:3:28
  |
2 | export function prefetch(ctx, db) {
3 |   return { order: db.query(`SELECT * FROM orders WHERE id IN (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14 ...`) };
  |                            ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ over 4096 bytes
  |
  = in: [prefetch] .get_order
  = why: the server runs a statement of at most 4096 bytes, and refuses a longer one when it is run
  = help: write a shorter statement: a list of values is one parameter, `WHERE id IN (SELECT value FROM json_each(?1))`
```

## `write_replace`

a write replaces rows (REPLACE).

```
error[write_replace]: a write replaces rows (REPLACE)
 --> src/orders.ts:3:15
  |
2 | export function handle(ctx, db) {
3 |   db.execute("REPLACE INTO stock (id, n) VALUES (?1, ?2)", ctx.id, 5);
  |               ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ deletes the rows it collides with
  |
  = in: [handle] .place_order
  = why: REPLACE, INSERT OR REPLACE and UPDATE OR REPLACE delete every row the new one collides with, and SQLite counts none of the rows they delete, so neither `.expectRows` nor the server can see them
  = help: write an upsert, which changes the one row it names, and say its row: `db.execute("INSERT INTO stock (id, n) VALUES (?1, ?2) ON CONFLICT (id) DO UPDATE SET n = excluded.n", ctx.id, n).expectRows(1);`
```
