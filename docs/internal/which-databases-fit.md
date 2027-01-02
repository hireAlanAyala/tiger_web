# Which databases fit, and why

For whoever wants the reasons. Nothing here is needed to build an application. Today Kissly runs on
SQLite alone. Written 2027-01-02. What is said of other products is from
their documents, and was not tried.

## What Kissly needs

An action reads its rows, decides, and saves. Between the reading and the save nothing else may
change those rows. So Kissly has to hold the whole save, from outside the database:

1. **It speaks SQL**, and takes values apart from the text.
2. **Several writes are saved together or not at all**, with Kissly's own rows among them.
3. **It says "saved" only when it is**, and can be asked afterwards.
4. **Kissly is its only writer.** Others may read.
5. **It can say which tables a query reads**, or live pages cannot know when to change.
6. **A real one runs on the developer's computer**, so that `check` tests against it.

A database that does more than this does what Kissly does as well, and the two conflict: two
places for the rules, two that decide the order of saves, two that say when a page is old.

## How they compare

| | SQL | Who holds a save | Fits |
|---|---|---|---|
| SQLite | Yes | Kissly | Yes, used today |
| PostgreSQL | Yes | Kissly | Probably. Not built or tried |
| MySQL | Yes | Kissly | Partly: it saves at each change of a table, so a migration can stop halfway |
| SpacetimeDB | Some | Its own functions, the reducers | No |
| Convex | No | Its own functions, the mutations | No |

**SpacetimeDB**: an application is functions that run in the database, and one call of one function
is one save. It has timers and live queries of its own. SQL can read and change rows from outside,
but its documents describe no save of several statements sent that way.

**Convex**: a mutation reads and writes in one function, and Convex runs it again when another save
came between. It may do so because the function gives the same answer each time, which is the rule
Kissly holds its own actions to. The two are alike in design, and for that reason neither goes
under the other.

Sources: [SpacetimeDB on saves](https://spacetimedb.com/docs/databases/transactions-atomicity/),
[its SQL](https://spacetimedb.com/docs/reference/sql/),
[Convex on saves](https://docs.convex.dev/database/advanced/occ).

The whole list an adapter is held to: [decision-database-adapter.md](decision-database-adapter.md).
