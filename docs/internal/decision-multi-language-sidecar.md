# Decision: Multi-Language Sidecar — Uniform API, Native Syntax

**Status:** accepted, 2026-05-04.
**Scope:** the wire protocol, adapter boundary, and handler API for the tiger-web sidecar pipeline. Targets Zig (reference), TypeScript (current), Rust, Go, Ruby, PHP (future).
**Driver:** an audit of the sidecar pipeline (commit 52acc13 and surrounding investigation) surfaced four convention leaks from Zig into TS handlers — raw `Uint8Array` UUIDs, mixed-endian framing, hand-rolled SQL placeholder counting, and source-text regex for prefetch capture. Each leak survived because the framework had no spec; the path of least resistance was "do whatever the Zig side already does." This document is the spec.

---

## Principle

> **The wire is one protocol. The API is one shape. The syntax is the host's.**

Three rules that follow:

1. The wire format is the contract. One canonical spec; every adapter conforms.
2. The API is uniform: the same four entry points (`route`, `prefetch`, `handle`, `render`), the same conceptual signatures, the same primitives (`db.query_all`, `db.execute`, `?` placeholder, status returns).
3. The syntax is the host's: function-definition keywords, type annotations, native UUID types, native iteration, native error idioms only where the language requires them.

Tiger-web is one framework that ships in multiple languages — like Stripe's SDK or gRPC — not a framework that competes with each language's ecosystem. Handlers in Rust use the tiger-web API in Rust syntax, not Rocket. Handlers in Ruby use the tiger-web API in Ruby syntax, not Rails. The framework defines its shape; languages are syntax wrappers over the same primitives.

---

## Layer 1: Wire format (uniform across all languages)

> **Superseded (2026-12-25).** The wire as built is not big-endian
> everywhere, and this layer was never applied: lengths, counts, request
> ids, operation numbers, times and READY's fields are big-endian; ids
> of 16 bytes (a CALL's id, the visitor, the user, a dispatch's page and
> id, a worker's named id) and the integers and floats of a value are
> little-endian; the shared memory's header words and lengths are
> little-endian, and a frame's CRC is taken over its length as u32 LE
> and then its bytes. The byte order of every field is in
> `packages/vectors/frames.json` (`byte_order`), generated from the
> server's builders and readers (`src/framework/wire_vectors.zig`), and
> the shared memory's in `shm_layout.json`. What follows is kept as the
> record of what was proposed.

### Endianness — big-endian everywhere

All multi-byte integers in framing and metadata are big-endian. This includes frame length prefix, CRC32 fields, type tag widths, row count, column count, version numbers, and any future protocol additions.

**Rationale:** BE is the standard wire convention since IEN 137 (1980). Every language has obvious helpers. The historical mixed-endian convention (BE length, LE CRC pre-image) was a Zig-comfort optimization that cost 14 days of broken sidecar pipeline before a TS↔Zig CRC mismatch was bisected to commit c06ccf1.

**Exception:** payload bytes (HTTP body, row data) pass through as-is. Endianness inside payloads is the application's concern.

### Frame layout

```
[len: u32 BE] [crc32: u32 BE] [payload bytes]
```

CRC pre-image: `[len BE bytes][payload bytes]` — same bytes that appear on the wire. No more LE/BE mixed convention.

### UUID encoding

- **On the wire:** 16 bytes in canonical big-endian order (RFC 4122 byte order, MSB first).
- **In SQLite BLOB(16) cells:** the framework storage layer translates between Zig's native `u128` LE representation and the canonical wire form. Adapters never see SQLite's storage form.
- **Type tag:** `TypeTag.uuid = 0x07`, distinct from `TypeTag.blob`. Adapters decode UUID-tagged cells to language-native UUID types before handing rows to handlers.

### SQL parameter array binding

Wire format for a query record:

```
[mode: u8] [sql_len: u16 BE] [sql bytes] [param_count: u8] [params...]
```

A `?` placeholder followed by a single param of type `array` (new wire type) tells the SQL emitter to expand it to `?,?,?,...` of the right cardinality before binding. **No handler in any language counts placeholders.**

Wire layout for an array param:

```
[type_tag: u8 = TypeTag.array] [count: u16 BE] [elements...]
```

Each element is a normal typed value. Bounded length to prevent denial-of-service.

### Prefetch declaration

Sync only. Prefetch functions run synchronously and return an object/struct/dict whose keys identify the row sets the handler will read.

Capture mechanism: the adapter passes a synchronous `db` proxy whose `query*` methods record SQL+params and return a placeholder value. The adapter inspects the returned object's keys (using whichever idiom is native — `Object.keys`, struct field iteration, `Hash#keys`, `get_object_vars`) and pairs them with the captured queries in order. **No source-text regex anywhere.**

Wire format unchanged:

```
[query_count: u8] [queries...] [key_count: u8] [keys...]
```

**Implemented 2026-12-05** (owner confirmed: "Prefetch declares work;
it does not execute it. Async/await communicates sequential execution
semantics that we do not intend to support."). Until then every
TypeScript prefetch was `async`, and on two round trips an `async`
prefetch lost every query after its first `await`: the function
returns there, and the adapter read what had been recorded so far.

How the contract is held:

- **The build** (`annotation_body_checks.zig`, "What a sidecar handler's
  `prefetch` may be") refuses a prefetch that is `async`, declares a
  promise as its return type, or names `await`, `async`, `Promise` or
  `then` in its body. It also requires one `return` of an object
  literal whose values are the function's queries, each once, **in the
  order they are made**. That order is what makes "the i-th name is
  the i-th query" true for the build, the server and the adapter
  without anything having to carry the pairing.
- **The manifest** carries those names (`keys`, per prefetch). The
  TypeScript codegen takes them from there; its own regex over the
  handler source is gone, and so is the adapter's.
- **The adapter** (`packages/ts/src/prefetch_capture.ts`) runs a
  prefetch only on two round trips. `db.query` returns a mark with an
  identity; what comes back is matched to its query by that identity,
  not by position. It refuses a returned promise (so a plain function
  that returns a helper's promise is caught, which the build cannot
  see), a value that is not a query, a query not returned, a query
  returned twice, and names or kinds that differ from the manifest's.
  At startup it refuses any prefetch written `async`, including those
  it would never run.
- **Tests**: scanner unit tests per refusal; `prefetch_capture_test.ts`;
  and through the real sidecar (`project_tests.zig`, "a prefetch's
  queries are read by name"): three queries on two trips, two on one,
  two operations on one URL, six clients at once. Reversing the order
  the adapter declares its queries in fails that test.

One trip or two is unchanged by this: a prefetch the server can read
is not run by the adapter at all. Checked on the example shop: the
server's generated table of queries per operation is byte for byte
what it was before, and through the real sidecar (64 connections,
100,000 requests, medians of five alternating rounds, before → after):

| Request | Trips | req/s | p99 ms |
|---|---|---|---|
| `GET /products` (list) | 1 | 41,400 → 41,300 | 1.7 → 1.8 |
| `GET /products/:id` | 1 | 84,200 → 83,900 | 1.0 → 1.0 |
| `GET /products?q=` (search) | 2 | 21,100 → 21,000 | 3.3 → 3.4 |
| `GET /` (dashboard, three queries) | 1 | 28,700 → 28,800 | 2.5 → 2.5 |

Every difference is inside the spread of the five rounds; every answer
was the right one.

---

## Layer 2: Lifecycle (uniform concept, native expression)

Every handler in every language has the same four entry points:

| Stage | Signature shape | Returns |
|---|---|---|
| `route` | `(request) → message?` | optional message (null/None/nil if no match) |
| `prefetch` | `(ctx, db) → prefetch` | labeled struct/dict of declared queries |
| `handle` | `(ctx, db) → status` | status enum (and optional writes captured into db) |
| `render` | `(ctx) → string` | response body |

These names, this order, this conceptual shape — every language. Internal implementation may differ (Zig uses comptime; Rust uses generics; Go uses interfaces; dynamic langs use duck typing). The four entry points are the API.

---

## Layer 3: Handler API (uniform shape, host syntax)

The same `create_order` handler in six languages.

### Zig

```zig
pub const Status = enum { ok, not_found, insufficient_inventory };

pub const Prefetch = struct {
    products: []t.ProductRow,
};

pub fn route(_: t.RouteParams, body: []const u8) ?t.Message {
    const order = parse_order_json(body) orelse return null;
    return t.Message.init(.create_order, order.id, order);
}

pub fn prefetch(db: anytype, msg: *const t.Message) Prefetch {
    const order = msg.body_as(OrderRequest);
    return .{
        .products = db.query_all(t.ProductRow,
            "SELECT * FROM products WHERE id IN (?)", .{order.product_ids()}),
    };
}

pub fn handle(ctx: Context, db: anytype) Status {
    var by_id = std.AutoHashMap(t.Uuid, *t.ProductRow).init(...);
    for (ctx.prefetched.products) |*p| try by_id.put(p.id, p);

    for (ctx.body.items()) |item| {
        const product = by_id.get(item.product_id) orelse return .not_found;
        if (product.inventory < item.quantity) return .insufficient_inventory;
    }
    return .ok;
}

pub fn render(ctx: Context) []const u8 {
    return switch (ctx.status) {
        .ok => "<div>Order created</div>",
        .not_found => "<div class=\"error\">Product not found</div>",
        .insufficient_inventory => "<div class=\"error\">Insufficient inventory</div>",
    };
}
```

### Rust

```rust
pub enum Status { Ok, NotFound, InsufficientInventory }

pub struct Prefetch {
    pub products: Vec<Product>,
}

pub fn route(req: &Request) -> Option<Message> {
    let order: OrderRequest = serde_json::from_slice(&req.body).ok()?;
    Some(Message::new(Operation::CreateOrder, order.id, order))
}

pub fn prefetch(ctx: &PrefetchCtx<OrderRequest>, db: &mut Db) -> Prefetch {
    Prefetch {
        products: db.query_all(
            "SELECT * FROM products WHERE id IN (?)",
            ctx.body.product_ids(),
        ),
    }
}

pub fn handle(ctx: &HandleCtx<OrderRequest, Prefetch>, db: &mut Db) -> Status {
    let by_id: HashMap<Uuid, &Product> =
        ctx.prefetched.products.iter().map(|p| (p.id, p)).collect();

    for item in &ctx.body.items {
        let product = match by_id.get(&item.product_id) {
            Some(p) => p,
            None => return Status::NotFound,
        };
        if product.inventory < item.quantity {
            return Status::InsufficientInventory;
        }
    }
    Status::Ok
}

pub fn render(ctx: &RenderCtx<Status>) -> &'static str {
    match ctx.status {
        Status::Ok => "<div>Order created</div>",
        Status::NotFound => "<div class=\"error\">Product not found</div>",
        Status::InsufficientInventory => "<div class=\"error\">Insufficient inventory</div>",
    }
}
```

### Go

```go
type Status int
const (
    StatusOK Status = iota
    StatusNotFound
    StatusInsufficientInventory
)

type Prefetch struct {
    Products []Product
}

func Route(req Request) *Message {
    var order OrderRequest
    if err := json.Unmarshal(req.Body, &order); err != nil { return nil }
    return &Message{Op: OpCreateOrder, ID: order.ID, Body: order}
}

func Prefetch(ctx *PrefetchCtx[OrderRequest], db *Db) Prefetch {
    return Prefetch{
        Products: db.QueryAll[Product](
            "SELECT * FROM products WHERE id IN (?)",
            ctx.Body.ProductIDs(),
        ),
    }
}

func Handle(ctx *HandleCtx[OrderRequest, Prefetch], db *Db) Status {
    byID := make(map[uuid.UUID]*Product, len(ctx.Prefetched.Products))
    for i := range ctx.Prefetched.Products {
        byID[ctx.Prefetched.Products[i].ID] = &ctx.Prefetched.Products[i]
    }

    for _, item := range ctx.Body.Items {
        p, ok := byID[item.ProductID]
        if !ok { return StatusNotFound }
        if p.Inventory < item.Quantity { return StatusInsufficientInventory }
    }
    return StatusOK
}

func Render(ctx *RenderCtx[Status]) string {
    switch ctx.Status {
    case StatusOK: return "<div>Order created</div>"
    case StatusNotFound: return `<div class="error">Product not found</div>`
    case StatusInsufficientInventory: return `<div class="error">Insufficient inventory</div>`
    }
    return ""
}
```

### TypeScript

```ts
type Status = "ok" | "not_found" | "insufficient_inventory";

interface Prefetch {
  products: Product[];
}

export function route(req: Request): Message | null {
  const order: OrderRequest = JSON.parse(req.body);
  if (!order.items?.length) return null;
  return { op: "create_order", id: order.id, body: order };
}

export function prefetch(ctx: PrefetchCtx<OrderRequest>, db: Db): Prefetch {
  return {
    products: db.query_all<Product>(
      "SELECT * FROM products WHERE id IN (?)",
      ctx.body.items.map(i => i.product_id),
    ),
  };
}

export function handle(ctx: HandleCtx<OrderRequest, Prefetch>, db: Db): Status {
  const by_id = new Map(ctx.prefetched.products.map(p => [p.id, p]));

  for (const item of ctx.body.items) {
    const product = by_id.get(item.product_id);
    if (!product) return "not_found";
    if (product.inventory < item.quantity) return "insufficient_inventory";
  }
  return "ok";
}

export function render(ctx: RenderCtx<Status>): string {
  switch (ctx.status) {
    case "ok": return "<div>Order created</div>";
    case "not_found": return '<div class="error">Product not found</div>';
    case "insufficient_inventory": return '<div class="error">Insufficient inventory</div>';
  }
}
```

### Ruby

```ruby
module CreateOrder
  Prefetch = Struct.new(:products)

  def self.route(req)
    order = JSON.parse(req.body, symbolize_names: true) rescue nil
    return nil unless order && order[:items]&.any?
    Tiger::Message.new(op: :create_order, id: order[:id], body: order)
  end

  def self.prefetch(ctx, db)
    Prefetch.new(
      products: db.query_all(
        "SELECT * FROM products WHERE id IN (?)",
        ctx.body[:items].map { |i| i[:product_id] },
      ),
    )
  end

  def self.handle(ctx, db)
    by_id = ctx.prefetched.products.index_by(&:id)

    ctx.body[:items].each do |item|
      product = by_id[item[:product_id]]
      return :not_found unless product
      return :insufficient_inventory if product.inventory < item[:quantity]
    end
    :ok
  end

  def self.render(ctx)
    case ctx.status
    when :ok then "<div>Order created</div>"
    when :not_found then '<div class="error">Product not found</div>'
    when :insufficient_inventory then '<div class="error">Insufficient inventory</div>'
    end
  end
end
```

### PHP

```php
<?php
namespace App\Handlers;

use Tiger\{Request, Message, PrefetchCtx, HandleCtx, RenderCtx, Db};

class CreateOrder {
    public static function route(Request $req): ?Message {
        $order = json_decode($req->body, true);
        if (!is_array($order) || empty($order['items'])) return null;
        return new Message(op: 'create_order', id: $order['id'], body: $order);
    }

    public static function prefetch(PrefetchCtx $ctx, Db $db): array {
        return [
            'products' => $db->query_all(
                "SELECT * FROM products WHERE id IN (?)",
                array_map(fn($i) => $i['product_id'], $ctx->body['items']),
            ),
        ];
    }

    public static function handle(HandleCtx $ctx, Db $db): string {
        $by_id = [];
        foreach ($ctx->prefetched['products'] as $p) $by_id[$p->id] = $p;

        foreach ($ctx->body['items'] as $item) {
            $p = $by_id[$item['product_id']] ?? null;
            if (!$p) return 'not_found';
            if ($p->inventory < $item['quantity']) return 'insufficient_inventory';
        }
        return 'ok';
    }

    public static function render(RenderCtx $ctx): string {
        return match($ctx->status) {
            'ok' => '<div>Order created</div>',
            'not_found' => '<div class="error">Product not found</div>',
            'insufficient_inventory' => '<div class="error">Insufficient inventory</div>',
        };
    }
}
```

---

## What stays uniform

| Element | Form |
|---|---|
| Entry-point names | `route`, `prefetch`, `handle`, `render` |
| Entry-point order | Same in every example |
| `prefetch` shape | Returns a labeled struct/dict/object with named query results |
| Query primitive | `db.query_all(sql, params)` (or `QueryAll` in Go for export) |
| SQL placeholder | `?` (single, framework expands arrays) |
| Status names on the wire | `ok`, `not_found`, `insufficient_inventory` (snake_case) |
| Body access | `ctx.body.field` / `ctx.body['field']` |
| Prefetched access | `ctx.prefetched.products` / `['products']` |
| Render dispatch | switch/match on `ctx.status` |

A developer reading docs in PHP and Rust recognizes them as the same framework. Only the syntax changes.

## What's host-language flavor

| Language | Idiom touches |
|---|---|
| Zig | `anytype` for db, `?Message` for nullable, comments-as-annotations for routes |
| Rust | `&mut Db` borrow signatures, `Option<Message>` for nullable, `&'static str` returns, `snake_case` |
| Go | Capitalized exports (Go requires), generics on `HandleCtx[Body, Prefetch]`, `*Message` pointer for nullable |
| TS | Object literals over structs, string-union for status, `Map<K, V>` for lookups |
| Ruby | Symbol status (`:ok`), `Struct.new` for prefetch, `index_by`, `snake_case` |
| PHP | Class with `static` methods, type-hinted parameters, `match` expression |

Function-definition keyword (`fn` vs `func` vs `function` vs `def` vs `pub fn`) and type-annotation syntax are language-level differences, not framework-level.

## Tensions accepted, with rationale

These are real tradeoffs of the uniform-API approach. The team has reviewed and accepts them.

1. **`db.query_all` looks like it executes synchronously but actually captures and returns a placeholder.** This is the framework's contract; developers learn it once. Like Promise unwrapping or Rails query builders or React's `useState` — a known framework-pattern that the host language's type system accommodates. Documentation makes this explicit per language.

2. **Rust users won't get `derive(Handler)` macros, custom traits, or `Result`-typed handlers out of the box.** The base API is plain functions returning a status enum. If Rust adoption grows enough to warrant a derive-macro layer, it can be added later as syntactic sugar over the same primitives. **Don't over-engineer for the second adapter.**

3. **Go users write `func Handle(...) Status` not `func Handle(...) (Status, error)`.** Status enum carries the failure modes the framework cares about; unexpected runtime errors propagate via the framework's error handling, not the handler's signature. This is non-idiomatic Go for the convention's sake of API uniformity. Documented up-front.

4. **Ruby users get `db.query_all(sql, params)` not `Product.where(...)`.** ActiveRecord-style ORM is not built in. Rubyists who want it can wrap; the framework stays one layer below. The Ruby surface is "PDO-style, but Ruby."

5. **`?` is the only placeholder, regardless of language's native DB convention.** SQLite supports `?N` and `:name`; tiger-web's API uses `?` uniformly. Framework SQL emitter handles the rest.

6. **`prefetch` is sync. No `await`, no async data fetching.** Sync-only is uniform across languages. Async I/O (remote API calls, webhooks) belongs in worker dispatches, not prefetches. TS handlers using `async`/`await` will fail at build-time, not silently at runtime.

7. **Naming is mostly snake_case in docs.** Go's required capitalization is the exception (the language requires it for exports). Rust's `PascalCase` for type names is also language-driven. The function-name uniformity holds: `route`, `prefetch`, `handle`, `render` everywhere.

These tensions are accepted because tiger-web is one framework that ships in multiple languages, not a framework that competes with each language's existing ecosystem. Just as you wouldn't write the same Express route in Fastify, you wouldn't expect tiger-web in Rust to feel like Axum. It feels like tiger-web, in Rust syntax.

---

## Adapter contract

Every adapter must:

- Decode wire frames → host-language typed values (UUID, integer, float, text, blob, array, null)
- Encode host-language values → wire frames
- Provide a synchronous `query` / `query_all` proxy for prefetch (captures SQL+params, returns typed placeholder)
- Provide a synchronous `execute` for handle (captures SQL+params for write batch)
- Dispatch handlers by operation name (one entry point per `route` / `prefetch` / `handle` / `render`)
- Translate native UUID type ↔ 16 bytes BE
- Map native error/status idiom → wire `Status` enum

Every adapter must NOT:

- Allow `await` inside prefetch (or any phase that captures)
- Define its own byte order convention for any framing field
- Require handlers to know SQL placeholder counts
- Expose raw bytes for typed columns
- Re-shape the four-function lifecycle (`route` / `prefetch` / `handle` / `render`)

---

## Decisions still open

These remain as inputs to per-adapter design when each is built:

1. **`derive(Handler)` macro for Rust** — optional convenience layer, deferred until Rust adoption demands it.
2. **PHP attribute style for routing** — basic class-method-name convention works; attributes can be added later as a routing convenience.
3. **Ruby ActiveRecord-style ORM wrapper** — out of scope for the base SDK; users may layer if they want.
4. **Go struct tags for prefetch declaration** — out of scope; plain function returns are fine.

---

## See also

- `docs/plans/multi-language-adapters.md` — implementation plan with phases.
- `feedback_audit_convention_adoption_across_sites.md` (memory) — the c06ccf1 regression that motivated this spec.
- `MEMORY.md` → "feedback_thin_sidecar" — complementary principle: behavior lives in the framework, not the sidecar.
- `tigerbeetle/docs/TIGER_STYLE.md` — design priorities (Safety > Performance > DX) that inform the spec choices.
