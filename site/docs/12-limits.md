# Limits

Everything in Kissly has a limit, and every limit is known ahead of time. Going over one gives you a clear failure, never a slow or stuck server. Every limit, with why it is what it is, is in the Reference: Every limit.

## Limits you set

Some limits are yours to choose, right where the code is.

```ts
// [worker] .send_share_email
// timeout 30s
```

- **Rows per list:** each list query sets its own `LIMIT`.
- **Worker time limits:** each worker says how long it may run, with `// timeout`.
- **How often a cron runs:** each cron says it with `// every`.
- **Request body size:** set `body_max` in `.tigerweb`.
- **Worker processes:** choose how many run with `--workers`, up to 16.
- **Failures kept:** choose how many with `--failures`, up to 16,384.

## Limits Kissly sets

### Requests

- **Request body:** 4 KB by default, and from 1 KB to 65,535 bytes when you set it.
- **A request's line and headers:** 8 KB.
- **Open connections:** 128 at once.

### Database

- **Queries per prefetch:** 16.
- **Saves per handle:** 21.
- **One SQL statement:** 4,096 bytes, with up to 255 values.
- **Columns per row:** 32, each name up to 128 bytes.
- **One text or blob value:** 65,535 bytes.
- **One call to your handlers:** 256 KB, including the rows prefetch read, and the same for their answer.

### Time

- **Each call to your handlers:** has 5 seconds to answer, or the request fails.
- **Sessions:** a sign-in lasts 30 days.
- **Workers:** a time limit from 1 second to 10 minutes, and up to 16 waiting or running at once.

### Scheduled and live work

- **Crons:** up to 16, each running between once a second and once a day.
- **Live pages:** up to 64 open at once, 4 per visitor, and each lasts up to 10 minutes before it reconnects.
