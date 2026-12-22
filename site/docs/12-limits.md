# Limits

Everything in Kissly has a limit, and every limit is known ahead of time. Going over one gives you a clear failure, never a slow or stuck server.

## Limits you set

Some limits are yours to choose, right where the code is.

```rust
// [worker] .send_welcome
// timeout 30s
```

- **Rows per list:** each list query sets its own `LIMIT`.
- **Worker time limits:** each worker says how long it may run, with `// timeout`.
- **How often a cron runs:** each cron says it with `// every`.
- **Request body size:** set `body_max` in `.kissly`.
- **Worker processes:** choose how many run, up to 16.

## Limits Kissly sets

### Requests

- **Request body:** 4 KB by default, and 1 KB to 64 KB when you set it.
- **Open connections:** 128 at once.

### Database

- **Queries per prefetch:** 16.
- **Lists:** a list query with no `LIMIT` won't build.
- **Saves per handle:** 21.
- **One SQL statement:** 4,096 bytes, with up to 255 values.
- **Columns per row:** 32, each name up to 128 characters.
- **All the data for one operation:** 256 KB, including the rows prefetch read.

### Time

- **Each phase:** has 5 seconds to answer, or the request fails.
- **Sessions:** last 30 days.
- **Workers:** a time limit from 1 second to 10 minutes, and up to 16 running at once.

### Scheduled and live work

- **Crons:** up to 16, each running between once a second and once a day.
- **Live pages:** up to 64 open at once, 4 per visitor, and each lasts up to 10 minutes before it reconnects.
