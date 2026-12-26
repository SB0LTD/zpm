# Versions of composite types

ALTER TYPE ... ADD / DROP / ALTER ATTRIBUTE, and ALTER TABLE on a table whose
row type is stored somewhere, work while values of the type exist, as in
PostgreSQL 18.7 (`src/backend/catalog/README.attver.md`,
`heap_datum_check`, `datum_attribute_version_ok`).

## What PostgreSQL does

- Every attribute of a row type has a version (`pg_attver` in
  `pg_attribute.attoptions`). CREATE and ADD give the attribute a new one;
  ALTER ... TYPE gives one to the attribute and to every later one. DROP
  changes no version: the attribute stays as a dropped slot.
- A composite value carries the version of the last attribute it was formed
  with. It may be read when the type's version is the same, or when the value
  has fewer attributes and the type's last attribute *the value has* still has
  the value's version. Missing trailing attributes read as NULL.
- Otherwise: `row type of datum tuple was altered after the datum's creation`
  when the value is older, `using outdated tuple descriptor when deforming row
  type` when it is newer (a rolled-back ALTER). `composite_type_mismatch`
  (`error`, `warn`, `disabled`; superuser) sets the level.
- A value without a version (from before versions) counts as version 0.

RamSQL's record values describe their own fields (type and typmod per field),
so a stale value can never be misread in memory. The version decides whether
it is *right* to read it, and which attribute each field belongs to.

## The type: an attribute history

A type's history lists its attributes in creation order, dropped ones too, as
runs of equal entries (`src/core/sql/row_versions.sig`):

    count u8, flags u8 (1: dropped, 2: step), version u32, [dropped-at u32], [step u8]

With a step, each attribute of the run has the version of the one before plus
the step (columns added one ALTER at a time).

An ALTER's number (`Database.nextStamp`) is one more than the greatest of the
last one given, the newest OID and the type's own history. So it never goes
back while the server runs, also not on ROLLBACK (a variable may still hold a
value of the rolled-back type), and needs nothing new in the log. CREATE TYPE
uses the type's own OID and takes no number. One ALTER takes one stamp.

- Composite type: the history follows the attributes in the object's text;
  `enum_width` (unused by this kind) says where it starts.
- Table row type: a table that was never altered has no history at all: every
  attribute counts as version 0. The first ALTER TABLE that adds, drops or
  retypes a column writes a `row_history` catalogue object (kind 171, target:
  the table). Neither `S.Table` nor `V.Column` changes.

## The value: a stamp after the fields

A record value of a named type whose version is not 0 ends with

    version u32, [dropped-at u32]

and says so in bits 1 and 2 of its first field's flag byte (bit 0 stays
"present"). `dropped-at` is the newest drop the type had seen, present only
after a DROP. With it, the fields of a value map to attributes exactly: the
value holds the attributes of its version that were not dropped by then. The
stamp is read in constant time from the end; readers stop at the field count
and never see it. A record without fields has no stamp and is always readable.
Cost: 4 bytes per composite value. Table rows carry nothing.

## Reading

`Io.currentRecord(bytes, session)` compares the stamp with the history: equal
returns the bytes as they are; a readable older value is rebuilt with today's
attributes (dropped ones out, new ones NULL); anything else raises.

- A catalogue mask of altered types (`Objects.reshaped`) is 0 until a type is
  altered. The binder asks it once per statement. Expressions over a type that
  was never altered are bound exactly as before: no check per row.
- Of an altered type, a column reference is bound under an implicit cast to
  its own type, which makes the value current; so comparisons, sorting,
  grouping and hashing see values of one shape.
- `record_out`, JSON, PL/pgSQL assignment and the other places that take a
  record apart check the value they are given. They already look the type up
  per value.

Plain scans, filters and joins of ordinary columns do nothing new.

A cell a FETCH returns is checked before the statement ends, so that the error
is the statement's own (`checkVersions`; nothing while the mask is 0). Such a
FETCH leaves the cursor usable, as PostgreSQL's portal is once its rows are in
the tuplestore; an error while the query runs marks it failed. A statement
whose own functions altered a type is checked the same way at its end (one
comparison of `stamp_counter` per statement).

## Cursors

- The bare output columns of a cursor's query, and of a PL/pgSQL query whose
  rows go to variables, are handed over unread (`Context.raw_query`,
  `unreadRow`): the value keeps the stamp it was stored with, and the FETCH or
  the variable's reader judges it. Not with ORDER BY, DISTINCT, GROUP BY or a
  set operation, which compare values.
- PostgreSQL forms a query's constants when it plans it, at DECLARE or OPEN,
  and computes rows at FETCH. Here rows may be computed earlier. So a cursor
  that keeps its rows notes `stamp_counter` and its snapshot; a FETCH in the
  same transaction after an ALTER looks up the types its text casts to
  (`cursorTypes`) and raises 22P07 when one's attributes were altered. ADD and
  DROP ATTRIBUTE raise nothing.

## Types altered by the running statement

PostgreSQL looks some row descriptors up once: `json_populate_record`'s and a
SQL function's result type per statement, `record_in`'s before the fields. A
value formed with one after the statement altered the type carries the stamp
from before (`Io.statementStamp`: the history at the statement's snapshot, asked
only for a type that was altered), so its reader refuses it. `record_in` checks
a domain attribute's constraints as it reads the field.

## PL/pgSQL variables

- `a := b` between composite variables, a SELECT INTO and a FOR row keep the
  value's stamp. A variable already used with another definition of its type
  refuses the row: 55000 `assigned value is incompatible with the variable's
  type`. A variable assigned to itself is left alone.
- An assignment coerces like PostgreSQL's `COERCION_PLPGSQL`: a string or an
  array of another type goes through its text form. A DECLARE default does not.
- `INSERT ... VALUES (v)` stores a bare variable of the column's type unread.
- RETURN of the result's own type hands the value over unread; the caller
  finds out. Another type is converted `while casting return value to
  function's return type`; a trigger's row expression is read `during function
  exit`.

An index key is compared as stored bytes, without the catalogue. Changing a
type that an index, a key or a partitioned table's column stores is therefore
0A000 (`cannot alter type "x" because an index on column "t.c" uses it`), where
PostgreSQL allows ADD and DROP.

`pg_attribute.attoptions` shows `{pg_attver=N}` for a composite type's
attributes. Dropped attributes are not listed there.

## Change log and images (additive)

- Object kind 12 (composite type): layout version 2 adds the byte length of
  the attribute list (u16) after the attribute count; the text then carries
  the history. Version 1 is still read: a type without history (version 0).
- Object kind 171 (`row_history`).
- Value tag 58: `flags u8, version u32, [dropped-at u32]`, then a tag 57 or 49
  record. Records without a stamp keep their bytes.

Old logs and images load unchanged: their types are version 0 and so are
their values, which is PostgreSQL's own upgrade rule. The first ALTER after
that gives the history a first run of version 0.

## Left out

- `LOG` lines with the two versions (PostgreSQL's hint points at them).
- A field changed by ALTER ... TYPE is not converted in stored values;
  PostgreSQL refuses that ALTER while a column stores the type, and so do we.
- An error PostgreSQL raises only because a cached plan kept a constant from
  before the ALTER: we keep no plans, the statement is bound again.

## Ranges, comparisons and keys over composite types (round 23)

- `CREATE TYPE ... AS RANGE` takes a composite type, a table's row type or an
  array of either. Bounds are record values with their stamps, so a range
  formed before an ALTER ... TYPE is 22P07 like the record itself.
- Two named composite types with unlike columns are compared when the
  comparison runs (42804 at the first unlike column reached). An index on such
  a column is used when the unlike column is the key's first field; its bounds
  are checked for an ALTER once all of them are evaluated.
- A partition key the routing program cannot evaluate (a row value) is bound
  again for each row written through it. Reads never do that.
- A column DEFAULT that casts to its own table's row type is checked after the
  table exists.

# Command ids and subtransactions

`cmin`, `cmax`, `xmin` as `combocid` and `transactions` show them. All of it
is transaction state: no row, block or log record changes.

- A plain query that wrote nothing uses no command id, as in PostgreSQL
  (`Tx.quiet`, decided at the end of a statement in an explicit transaction).
- `cmin` and `cmax` show one number, PostgreSQL's `t_cid`: the deleting command
  when there is one, else the creating one. A rolled-back delete keeps it.
- A row a transaction both created and deleted shows a combo command id. The
  pairs are numbered from the write set only when a query shows such a row or a
  savepoint that made one rolls back (`Mvcc.Combos`; 64 pairs, 4096 writes;
  beyond that the deleting command is shown).
- Each savepoint has a serial number. A commit of a transaction that had
  savepoints stamps each one's rows with its own number after the
  transaction's, so `xmin` tells them apart. A commit without savepoints runs
  the code it ran before. A replica replays the record under one number.
