# SQL host functions

An embedding program can give the SQL engine functions of its own: scalar
functions and aggregates that the engine calls back into the program to
evaluate. The interface is general (no dialect is assumed); Galaxy's
`libsqlite3` uses it for `sqlite3_create_function`.

```zig
const hook: sql.HostFunctionHook = .{
    .ptr = &my_state,
    .resolve = &resolve, // (ptr, name, argument count) -> ?sql.HostFunction
    .call = &call,       // scalars
    .step = &step,       // aggregates: once per input row
    .final = &final,     // aggregates: once per group
};
db.setHostFunctions(&hook); // null removes them
```

The hook must outlive its installation. `Database.setHostFunctions` stores
it; every statement's `Session.host_functions` carries it (a detached
context's caller sets that field of its own session).

## Resolution

The binder offers a call to `resolve` only when nothing else takes it: an
unqualified name that no built-in function and no visible user routine (of
those argument types) takes. `resolve` receives the name as the statement
folds it (unquoted names in lower case, quoted ones as written) and the
argument count, and answers `null` (the call stays 42883) or a
`HostFunction`:

- `id`: the host's own number (16 bits: plans keep it with each
  aggregate), passed back on every call;
- `aggregate`: an aggregate (step / final) rather than a scalar;
- `result`: the call's type. A scalar's `.unknown` takes its type from
  context exactly as an untyped literal or parameter does: the other side
  of a comparison or arithmetic, `LIMIT` / `OFFSET` (bigint), an INSERT or
  UPDATE target column, a cast; where nothing decides (a select-list item,
  a sub-select's output) it is text, and `sum` / `avg` over it read
  numeric. An aggregate's `.unknown` is text.

A name a parser knows as an aggregate (count, sum, ...) is never offered.
A host aggregate is checked before the scalar built-ins of its name.
Aggregates have no window form (0A000); scalars take no `OVER`, `FILTER`,
`DISTINCT`, `ORDER BY` or named arguments. A call takes at most
`sql.host_function_args` (32) arguments (54000 beyond).

Untyped arguments (string literals, NULL) are text.

## Calls

A scalar runs `call` each time the expression is evaluated: it is never
folded as a constant, and a single-table SELECT that names a host function
runs on the query engine so each row evaluates it once. Calls happen wherever
expressions run: plain statements (select lists, WHERE, LIMIT, INSERT
values, UPDATE SET), SQL and PL/pgSQL routine bodies (`PERFORM f(...)`,
assignments, IF conditions) and trigger functions (NEW / OLD values).

Arguments arrive as `sql.HostValue`:

| engine type                         | HostValue  |
|-------------------------------------|------------|
| NULL                                | null_value |
| smallint, integer, bigint, oid      | integer    |
| boolean                             | integer (0 / 1) |
| real, double precision              | float      |
| text, varchar, char(n)              | text       |
| bytea                               | bytes      |
| numeric                             | numeric (its decimal text) |
| anything else                       | text (its output text) |

Argument slices are valid during the call only. The host writes the result
into `out.value`; its slices must stay valid until the engine's next call
into the hook (the engine copies the value when the call returns). The
value is converted to the call's type: integers and floats directly (a
float rounds to an integer type), bytes to bytea directly, anything else
through the type's input function (22P02 when it does not read).

An error the hook returns fails the statement (and its transaction's
statement-level atomicity applies). When `out.message` is set, the engine
reports it as the error's message (`Database.errorReport`).

## Aggregates

A host aggregate is a collecting aggregate: each group's input rows are
gathered (after FILTER), sorted by the call's `ORDER BY`, reduced by
`DISTINCT`, then handed to `step` one row at a time, NULL arguments
included, and `final` runs once. `final` also runs for an empty group (no
step at all) and after a failing step (its result is then ignored), so the
host can always release a group's state.

`state` points at one word per fold, 0 before the first step. The host keeps
whatever it needs there (an index into its own table, an address): the
engine never reads it.

## Tests

`tests/test_sql_host_functions.sig` (`sig build run-contract-sql-host-functions`,
part of `test-sql`).
