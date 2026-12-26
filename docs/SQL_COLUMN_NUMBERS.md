# Permanent column numbers

PostgreSQL numbers a column once (`pg_attribute.attnum`) and never reuses the
number: `DROP COLUMN` leaves a row named `........pg.dropped.N........`, and the
next added column takes the number after the highest one ever used. Clients,
`has_column_privilege(rel, attnum, ..)`, `conkey`, `indkey`, `prattrs` and
partition routing all see these numbers.

RamSQL removes the values of a dropped column from storage, so a table's columns
are always positions `0 .. column_count - 1`. That stays: rows, scan lanes, keys
and plans use positions and nothing about them changes. What is new is that the
table remembers which numbers are gone.

## Storage

Columns keep their order and new ones go to the end, so the numbers of the
columns a table has are ascending. They follow from the set of dropped numbers
alone: the column at position `p` has the `(p + 1)`-th number that is not
dropped. Only the dropped columns are written down.

The list is kept in the relation's definition text (`Table.query`). A view keeps
its query there; the text of a table, partitioned table or foreign table was
always empty. The text already is run-time sized storage in the definition
block, and it already is copied by ALTER, logged with the definition, written to
checkpoint images and replayed. So neither `Table`, `Column` nor `Database`
grows, and a table that never dropped a column stores nothing.

One item per dropped column, ascending by number, decimal fields only
(`sql/dropped_columns.sig`):

    number,attlen,attalign,attstorage,atttypmod,attcollation,attislocal,attinhcount;

These are what `RemoveAttributeById` leaves in the row. `atttypid` is 0, the
name is made from the number, and the ACL, options, default and NOT NULL are
gone. No type name appears in the text, so the searches of stored text for
type, schema and function names cannot match it.

`Database.alterTable` writes the list, in one place, for every form of ALTER
(also recursion, `CASCADE`, typed tables): each old column that is the source of
no new column is appended with its number. `ALTER TABLE` is a new version of the
table, so an older snapshot sees the older list, and ROLLBACK needs nothing.

## Use

    S.columnNumber(table, position) -> number
    S.columnPosition(table, number) -> ?position     (null: dropped or none)
    S.attributeCount(table)         -> pg_class.relnatts

They walk the list, which is empty for most tables. They are called where a
catalog row, a function argument or a privilege question names a column, and
where a statement is bound. No scan, filter, join, point read or write of a row
calls them.

Inside the engine, column comments, column ACLs, settings and statistics
objects stay keyed by position and are moved by ALTER as before. The catalogs
translate at the edge.

Partition routing with `RETURNING` of a system column: PostgreSQL raises
"cannot retrieve a system column in this context" when a row reaches a partition
without conversion to the partition's own row type, because the slot then is the
root's virtual one. Whether a conversion is needed is `check_attrmap_match`:
equal attribute counts and every attribute at the same number, or dropped on
both sides with equal length and alignment. `S.sameRowType` answers it once per
routed row of a statement that returns such a column, and of no other statement.

## Change log

Additive. The definition record (ops 1, 12, 105) has carried the text since
format 3. A table with dropped columns is written in format 3 or later with a
non-empty text; every other definition keeps its bytes. Replay checks the list
(ascending, no more than the columns allow) and refuses anything else, as it
refused any text for a table before. Logs and images from before this change
hold no lists: a column dropped then is not known any more, and that table's
columns are numbered `1 .. n` as they were. A binary from before this change
refuses a definition that holds a list.

## Limits

PostgreSQL allows 1600 columns, dropped ones included (54011). RamSQL counts the
same way, and the list also has to fit the definition text (`query_capacity`).
A DROP COLUMN that does not fit is refused with 54011 and changes nothing.
