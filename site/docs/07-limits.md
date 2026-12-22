# Limits

Everything in Kissly has a limit, and every limit is known ahead of time. Going over one gives you a clear failure, never a slow or stuck server.

## Requests

- **Request body:** 4 KB by default. You can set it anywhere from 1 KB to 64 KB in `.kissly`.
- **Open connections:** 128 at once.

## Database

- **Queries per prefetch:** 16.
- **Rows per list:** every list query says its own `LIMIT`. One without it won't build.
- **Saves per handle:** 21.
- **One SQL statement:** 4,096 bytes, with up to 255 values.
- **Columns per row:** 32, each name up to 128 characters.
- **All the data for one operation:** 256 KB, including the rows prefetch read.

## Time

- **Each phase:** has 5 seconds to answer, or the request fails.
- **Sessions:** last 30 days.
- **Workers:** each one sets its own time limit, from 1 second to 10 minutes. Up to 16 run at once.

## Scheduled and live work

- **Crons:** up to 16, each running every 1 second to 24 hours.
- **Live pages:** up to 64 open at once, 4 per visitor, and each lasts up to 10 minutes before it reconnects.
