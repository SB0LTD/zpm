# T-SQL

`Database.tsql` (`src/core/sql/tsql.sig`) runs SQL Server batches over the
SQL engine. A batch is read statement by statement and each statement is
written as the PostgreSQL statement with the same meaning; the engine, its
plans and its storage are the ones every other client uses. A database that
never runs a batch does nothing of this, and a PostgreSQL statement is
bound exactly as before.

| File | What it does |
| --- | --- |
| `tsql_lexer.sig`, `tsql_blocks.sig` | tokens; where a statement ends |
| `tsql_types.sig` | SQL Server's types and what they are here |
| `tsql_translate.sig` | SELECT, INSERT, UPDATE, DELETE, MERGE |
| `tsql_ddl.sig` | CREATE, ALTER, DROP, TRUNCATE |
| `tsql_functions.sig` | functions and value rules, called by the engine |
| `tsql_catalog.sig` | sys.*, INFORMATION_SCHEMA, sp_tables and its kin |
| `tsql_errors.sig` | error numbers, severities and texts |
| `tsql_runner.sig` | control flow, variables, procedures, transactions |

## Running a batch

```zig
const Runner = Store.Connection.TsqlRunner; // about 300 KiB a session
var runner: Runner = .{};                    // one per session, never moved
var scratch: Runner.Scratch = .{};           // one per thread is enough

runner.start(&conn, batch_text);             // the text stays until .finished
try runner.declare("@id", "int", "42");      // parameters: type, engine text
while (true) switch (try runner.next(&conn, &scratch, &result)) {
    .rows => {
        send(&result);                       // columns and first rows
        while (runner.moreRows(&conn, &scratch, &result)) send(&result);
    },
    .done => |done| {},                      // DONE, `count` null: no count
    .message => |info| {},                   // PRINT, RAISERROR below 11
    .failure => |failure| {},                // number, severity, state, line
    .return_status => |status| {},           // of a procedure the batch called
    .paused => {},                           // a long loop: let others run
    .finished => break,
};
const out = runner.value("@id");             // OUTPUT parameters
```

`error.WouldBlock` means the running statement waits for a lock. Nothing is
lost: call `next` again when the connection is ready. `reset` is
sp_reset_connection, `cancel` an attention. `Raw.tsql.Runner(Store, options)`
sets other capacities; an argument of an EXEC holds up to 36864 bytes.
`Connection.runs_tsql` tells the TDS codec (`src/db/tds.sig`) to run its
batches, sp_executesql and procedure calls this way.

## What it keeps where

Each database gets a schema `sys` when a batch first needs it: domains for
the types PostgreSQL has none for (`tinyint`, `money`, `smallmoney`,
`datetime`, `smalldatetime`, `rowversion`, and `varchar(n)`, `char(n)`,
`varbinary(n)`, `binary(n)` by size), `sys.tsql_defaults` (names and texts
of DEFAULT constraints), `sys.tsql_modules` (procedures and view sources).
Result columns carry the domain, so a wire layer sends the true type.

`dbo` is schema `public`. A string key is unique in any letter case: beside
its index lies one over `lower(rtrim(key))` named `<index>$ci`, which
lookups use too; the catalog views do not show it.

The catalog views are texts of derived tables over `pg_catalog`, made where
a statement names them. They, table variables and #temp tables (temporary
tables), APPLY (LATERAL) and OPENJSON (the engine's JSON table functions)
are the engine's own kinds of source; the dialect adds none.

## Errors and transactions

A failed statement undoes itself; the transaction stays usable unless
XACT_ABORT is ON or the error is one that ends it (1205, 3960, 245, 241).
Inside TRY such an error leaves XACT_STATE() -1 until ROLLBACK. The
engine's transaction is undone at once then, so reads in the CATCH see the
committed rows, not the transaction's. SNAPSHOT and REPEATABLE READ are
the engine's REPEATABLE READ.

A batch is read whole for its tokens and blocks before anything runs. Other
mistakes in a statement are found when it is its turn, after those before
it ran.

## Differences

- Up to six digits of a second are kept: DATETIME2(7), TIME(7) and
  DATETIMEOFFSET(7) lose the seventh. DATETIME keeps milliseconds and does
  not round to 0, 3 and 7. DATETIMEOFFSET keeps the moment, not the offset.
- GROUP BY, DISTINCT and UNION tell strings apart by letter case and
  trailing spaces; `=`, IN, LIKE, joins, ORDER BY and keys do not.
- BINARY(n) is not padded. Names longer than the engine's
  (`Config.name_bytes`) are refused or cut as PostgreSQL's are. Index names
  are unique in a schema, not in a table.
- A computed value of a cast to money, datetime or datetime2(n) is
  described as decimal or datetime2.
- A DECLARE in a branch that is not taken declares nothing. Table variables
  follow ROLLBACK, and #temp tables made in a procedure last until the
  session ends. SELECT INTO does not carry IDENTITY over.
- SELECT @v = an expression of @v over several rows is refused.
- A failed INSERT may move SCOPE_IDENTITY().

Refused with an error that names it: cursors, GOTO, T-SQL functions,
triggers and types, table-valued parameters, INSERT ... EXEC, MERGE TOP,
SET @v in an UPDATE, sql_variant, FOR XML other than PATH(''), FOR JSON AUTO
over joins, GROUP BY ... WITH ROLLUP or CUBE, linked servers, other
databases, WAITFOR TIME, DENY, SET ROWCOUNT, NOCHECK CONSTRAINT.
