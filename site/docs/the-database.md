# The database

Kissly works with traditional databases: the ones whose job is to save data, like SQLite and Postgres. Each one has an adapter.

SQLite is the default. It is one file beside your app, with nothing to install.

**The database saves your data. Kissly does the rest.** Your rules, live pages, workers and crons are all in your project, not in the database.

## The rules

- **One database per project.** Every action reads and saves in the same place, so a save is whole or it didn't happen.
- **Only Kissly writes to it.** No other app, service or script. What an action read is then still true when it saves.
- **Anyone may read it.** Reports, dashboards and backups are fine.

Does another service need to change something? Let it call an action. Your rules then hold for it too.

## What an adapter promises

Each database is different, so its adapter says what it keeps and what it can't. Some promises are not optional:

- A save is whole, or nothing is saved.
- "Saved" is only said when it is.
- Your tests run on the same kind of database as your live site.

The SQL is yours. Kissly never rewrites it, so moving to another database can mean changing some of it.

## Convex and SpacetimeDB

These do more than save data. Your rules run inside them, and they have their own saves, live updates and timers. Kissly has those too. You would have two of everything, and they would conflict.

Use one or the other. To reach data you already have there, call it from a worker, like any outside service.

[Which databases fit, and why](https://github.com/hireAlanAyala/kissly/blob/main/docs/internal/which-databases-fit.md)
