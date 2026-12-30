# Column compression

Contract `contract-sql-compression`. Code: `src/core/sql/compression.sig` (the
codecs), `compression_store.sig` (what is stored compressed),
`compression_bind.sig` (how a statement reads it).

## What it does

`COMPRESSION pglz | lz4` on a text, varchar, char, json, jsonb, xml or bytea
column stores its long values compressed in the value heap. It is off unless a
column asks for it, because every read of a compressed value unpacks it.

| Written | attcompression | New values |
|---|---|---|
| nothing, or `COMPRESSION DEFAULT` in CREATE TABLE | '' | never compressed |
| `COMPRESSION pglz` / `lz4` | p / l | that method |
| `SET COMPRESSION DEFAULT` on a column with a method | '' | `default_toast_compression` |

The first row differs from PostgreSQL, which compresses unmarked columns with
`default_toast_compression`. Nothing claims compression that does not happen:
`pg_column_compression()` reads the stored value, not the setting.

A value is compressed when its row is stored and the row is wider than its
table's `toast_tuple_target` (default about 2 kB), widest value first, when
its storage is EXTENDED or MAIN, and only when it gets a quarter smaller. ALTER does not
rewrite stored values. Numeric, array and other variable-length types accept
the setting, as in PostgreSQL, and are not compressed. On a materialized view
the setting is checked and not kept.

## Keys hold plain values

An index entry, a key check and a partition bound compare stored cells. A
column read by a primary key, a unique, foreign key or exclusion constraint,
an index with entries, or a partition key (its own or an ancestor's) keeps
plain values whatever its setting says. Adding such a key first restores the
column's values (53200 when the heap has no room for them); dropping it lets
new values be compressed again.

## Stored form

A four-byte little-endian word, the raw length in 30 bits and the method in
two, then an LZ4 block or pglz data. The value heap's block header says that
the block is a compressed value and how much padding ends it (a value stays
longer than `text_bytes`, so that it stays out of line). Change records and
base images carry the compressed bytes with a mark in the cell; replay stores
them as they are. A store that has no compressed column writes the same bytes
as before.

## Reading

`Column.packs` (NotNullState) says that a column may hold compressed values.
The binder marks references to such columns, and once the statement is bound
`compression_bind.seal` turns each into the internal call `compressed_value`
over the column, which unpacks into the statement's value memory. References
to all other columns are what they were: there is no test per value or per row
for them, and predicates on them do not unpack anything.

- `IS [NOT] NULL`, `count(column)`, `pg_column_size`,
  `pg_column_compression` and `pg_column_toast_chunk_id` read the stored form.
- A by-value result (a comparison, `length()`) gives its values' memory back at
  once, so a filter over many rows needs room for one row. Sorting, grouping
  and joining by a compressed column keep the values until the statement ends;
  54000 when `value_scratch` is too small.
- The compact scan projection keeps no dictionary of such a column, so the
  scan, aggregation and join kernels that read it never meet one.

## Damaged data

Both decoders take the exact size of the result, check every length and offset
before a copy, and return an error unless the data fills the result exactly.
A damaged value is XX001; it is never read or written past its end. The codecs
are written from the public LZ4 block format description and the format
PostgreSQL documents for pglz.
