# The MySQL dialect layer

With `Config.mysql_dialect = true` and a bound workspace, statements of a
MySQL connection are read as MySQL 8 SQL, translated to PostgreSQL text and
run by the engine. Without either, a MySQL connection keeps the engine's own
small subset ([IFNULL and DATE_ADD](SQL_MYSQL_FUNCTIONS.md)). PostgreSQL and
TDS statements never enter the layer.

```zig
const DB = db_store.Store(sql.Database(.{ .mysql_dialect = true, ... }));
var workspace: DB.MysqlWorkspace = undefined; // planned at startup
var sessions: [connections]DB.MysqlSessionSlot = undefined;
workspace.init(&sessions);
store.bindMysqlWorkspace(&workspace);
```

A workspace is the memory of one statement. Stores that run under one writer
gate may share it. Nothing is allocated, and no translation, plan or result
is kept: every execution is translated again. `EXPLAIN` shows the plan of the
translated statement, which is the one that runs.

## Files

| File in `src/core/sql/` | Holds |
| --- | --- |
| `mysql_lexer.sig` | MySQL tokens: backquotes, `#` and `/*! */` comments, escapes, `ANSI_QUOTES` |
| `mysql_types.sig` | the types an expression has while it is translated |
| `mysql_translate.sig`, `mysql_calls.sig` | expressions, queries and functions |
| `mysql_dml.sig`, `mysql_ddl.sig` | writes and definitions |
| `mysql_show.sig`, `mysql_session.sig` | SHOW, SET, `information_schema`, session state |
| `mysql_functions.sig`, `mysql_datetime.sig` | functions PostgreSQL lacks, as host functions ([hook](SQL_HOST_FUNCTIONS.md)) |
| `mysql_dialect.sig` | runs the steps of a statement for a Store connection |

## How MySQL's rules are kept

- **Types.** A type PostgreSQL has no equal of is a domain of the schema
  `ramsql_mysql`, named as MySQL writes it: `tinyint(1)`, `int unsigned`,
  `enum('a','b')`, `year`. Its CHECK holds the range. TEXT, JSON (jsonb),
  DATETIME, TIMESTAMP (with time zone) and the plain integers are the
  engine's own types.
- **Collations.** `_ci` columns compare and group by `lower(...)`, and their
  keys are indexes over it, so an indexed search stays one. `_bin` columns
  compare bytes.
- **Conversions** between strings, numbers and dates are decided once, from
  the types of the columns and literals, while the statement is translated.
- **Zero dates** are stored as `-infinity` and shown as `0000-00-00`.
- **Index names** are `table.index` in the engine's catalog, since MySQL's
  names are unique in one table only. SHOW and `information_schema` show the
  MySQL name.
- **Databases** are schemas; the database `ramsql` is the schema `public`.
- **SQL_MODE** decides strictness, `ONLY_FULL_GROUP_BY`, zero dates,
  `ANSI_QUOTES`, `PIPES_AS_CONCAT` and `NO_BACKSLASH_ESCAPES`.
- **Errors** end the statement, not the transaction. A definition commits the
  open transaction first, as in MySQL.
- **Transactions** start at REPEATABLE READ. A write that meets a row changed
  since the snapshot gets 1213, where MySQL would write over the newer row.

## Refused with an error

FULLTEXT and SPATIAL keys, spatial types, partitions, triggers, routines and
events, `CREATE USER`, `JSON_TABLE`, `CREATE TABLE` with both columns and a
query, `INVISIBLE` columns and keys, `BIT(64)`, a TIME outside 00:00:00 to
23:59:59.999999, `DELETE IGNORE`, column aliases in a row alias
(`VALUES ... AS new(a, b)`), `MIN`/`MAX` of `_ci` strings as window functions,
`GET_LOCK` with a wait, changing a generated column in place, and a function
of `mysql_functions.sig` inside a view, default, CHECK, generated column or
index. The function names refused are listed in `mysql_calls.sig` (`refused`).

`SET GLOBAL` to a value other than the current one is refused, and so is a
session variable whose effect does not exist here (`sql_select_limit`,
`auto_increment_increment` ...). A `SET` that reads a user variable it also
assigns is refused.

## Answers that differ from MySQL's

- `_ci` collations ignore case, not accents: `'e' = 'é'` is false.
- FIRST and AFTER do not move a column; the statement gives a warning.
- A `BIGINT UNSIGNED` key holds values to 2^63-1. Without a key it holds 64
  bits; an expression over it is a DECIMAL.
- Outside strict mode a value an integer column cannot hold gives one warning
  for each column of the statement, not for each row. YEAR and DECIMAL refuse
  such a value in every mode.
- A string column's value that is no date is NULL in a date function without a
  warning (a literal gives one); a bound parameter that is none is an error.
- A view's text of a time drops the zeros at the end of its fraction.
- `ORDER BY` without `LIMIT` in UPDATE and DELETE has no effect.
- `UNION` of `_ci` columns tells values apart that differ in case only.
- `group_concat_max_len` counts characters.
- `max_execution_time` bounds every statement, not SELECT alone.
- `LOCK TABLES` commits and takes no lock; the statement gives a warning.
- `foreign_key_checks = 0` needs a superuser role.
- While the table a foreign key references does not exist, rows go into the
  table that has the key without a check, also with `foreign_key_checks = 1`
  (MySQL: error 1452).
- DROP TABLE refuses a table that a view reads (MySQL leaves a broken view).
  DROP DATABASE drops the views of other databases that read its tables.
- `SHOW CREATE TABLE` prints defaults and checks as the engine keeps them.
- `SHOW STATUS` has `Threads_connected` and `Threads_running` only.
- SHOW and DESCRIBE do not read temporary tables.

## Fixed sizes

The engine's catalog limits apply (`Config.table_indexes` keys on a table). A session
has 16 user variables of 128 bytes, 12 session variables away from their
defaults and 8 warnings. Labels of an ENUM or SET
have 920 bytes together, a definition 256 columns.

## Foreign keys that wait for their table

With `foreign_key_checks = 0` a foreign key may name a table that does not
exist, and a referenced table may be dropped. The key is then stored in the
catalog as a CHECK constraint that is NOT ENFORCED and says what it waits for
(`waiting_mark` in `mysql_functions.sig`). So it is logged, in every
checkpoint, renamed with its columns and dropped with its table like any
constraint. `SHOW CREATE TABLE` and `information_schema` show it as the foreign
key it is; a PostgreSQL client sees the CHECK. CREATE TABLE or RENAME TABLE of
the missing table turns it into the foreign key, in the same transaction.
Only the MySQL port does that: a table made through PostgreSQL does not.
Names in such a key may not contain quotes.

Everything else the layer keeps in memory belongs to one connection, as in
MySQL: user and session variables, warnings, LAST_INSERT_ID, FOUND_ROWS and
ROW_COUNT, the next transaction's settings and the database of USE.

## Tests

`sig build run-contract-mysql-dialect` runs `tests/test_mysql_dialect.sig`.
RamSQL's `tools/test_mysql_dialect.py` runs the larger set over the wire and
compares it with a real MySQL when it is given one.
