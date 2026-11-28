-- pg_index's int2vector / oidvector columns, the indexes behind PRIMARY KEY
-- and UNIQUE constraints in pg_class and pg_index, pg_constraint.conindid,
-- index attributes and pg_indexes.

CREATE TABLE multi (a integer, b text, c varchar(4), d numeric, PRIMARY KEY (b, a), UNIQUE (c, d));
CREATE INDEX multi_expr ON multi (lower(b), (a * 2) DESC, c NULLS FIRST);
SELECT c.relname, c.relkind, c.relnatts, c.relhasindex, am.amname, c.relpersistence, c.reltablespace, c.relchecks, c.relispartition FROM pg_class c LEFT JOIN pg_am am ON am.oid = c.relam JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname IN ('public', 'app') ORDER BY c.relname;
SELECT ci.relname, ct.relname, i.indnatts, i.indnkeyatts, i.indisunique, i.indnullsnotdistinct, i.indisprimary, i.indisexclusion, i.indimmediate, i.indisclustered, i.indisvalid, i.indcheckxmin, i.indisready, i.indislive, i.indisreplident, i.indkey, i.indcollation, i.indclass, i.indoption, pg_get_expr(i.indexprs, i.indrelid), pg_get_expr(i.indpred, i.indrelid) FROM pg_index i JOIN pg_class ci ON ci.oid = i.indexrelid JOIN pg_class ct ON ct.oid = i.indrelid WHERE ct.relnamespace IN ('public'::regnamespace, 'app'::regnamespace) ORDER BY ci.relname;
SELECT pg_typeof(indkey), pg_typeof(indclass), pg_typeof(indcollation), pg_typeof(indoption), indkey[0], indkey[1], indoption[0], indclass[0] FROM pg_index WHERE indexrelid = 'multi_pkey'::regclass;
SELECT indexrelid::regclass, indkey::text, indkey::int2[], array_length(indkey::int2[], 1), array_to_string(indkey, ',') FROM pg_index WHERE indrelid = 'multi'::regclass ORDER BY indexrelid::regclass::text;
SELECT x.indexrelid::regclass, (information_schema._pg_expandarray(x.indkey)).n, (information_schema._pg_expandarray(x.indkey)).x FROM pg_index x WHERE x.indrelid = 'multi'::regclass ORDER BY x.indexrelid::regclass::text, 2;
SELECT conname, contype, conindid::regclass, conkey, confkey FROM pg_constraint WHERE connamespace IN ('public'::regnamespace, 'app'::regnamespace) AND contype IN ('p', 'u', 'f') ORDER BY conname;
SELECT c.relname, a.attnum, a.attname, a.atttypid::regtype, a.attlen, a.attnotnull, a.atthasdef, a.attcollation FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid WHERE c.relkind = 'i' AND c.relnamespace IN ('public'::regnamespace, 'app'::regnamespace) ORDER BY c.relname, a.attnum;
SELECT schemaname, tablename, indexname, tablespace, indexdef FROM pg_indexes WHERE schemaname IN ('public', 'app') ORDER BY indexname;
SELECT c.relname, pg_get_indexdef(c.oid) FROM pg_class c WHERE c.relkind = 'i' AND c.relnamespace = 'public'::regnamespace ORDER BY c.relname;
SELECT 'multi_pkey'::regclass, 'multi_c_d_key'::regclass::oid = (SELECT conindid FROM pg_constraint WHERE conname = 'multi_c_d_key');
SELECT count(*) FROM pg_class WHERE relkind = 'i' AND relname = 'parent_pkey';
SELECT c.relname FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid WHERE i.indisprimary AND i.indrelid = 'parent'::regclass;
ALTER TABLE multi RENAME CONSTRAINT multi_c_d_key TO multi_c_uq;
SELECT conname, conindid::regclass FROM pg_constraint WHERE conrelid = 'multi'::regclass AND contype = 'u';
SELECT indexname, indexdef FROM pg_indexes WHERE tablename = 'multi' ORDER BY indexname;
DROP INDEX multi_pkey;
DROP INDEX multi_c_uq;
DROP INDEX multi_expr;
SELECT count(*) FROM pg_class WHERE relname LIKE 'multi_expr%';
ALTER TABLE multi DROP CONSTRAINT multi_c_uq;
SELECT relname FROM pg_class WHERE relname LIKE 'multi%' ORDER BY relname;

-- COLLATE index elements: PostgreSQL strips a top-level COLLATE clause
-- into indcollation, so a collated column stays a simple attribute.
CREATE TABLE coll_idx (a text, b text, n integer);
CREATE INDEX coll_idx_a ON coll_idx (a COLLATE "C");
CREATE INDEX coll_idx_ab ON coll_idx ((a || b) COLLATE "POSIX", n);
CREATE INDEX coll_idx_b ON coll_idx (b COLLATE "C" DESC, (lower(a)));
SELECT indexrelid::regclass::text, indnatts, indkey, indcollation, indclass, indoption, pg_get_expr(indexprs, indrelid) FROM pg_index WHERE indrelid = 'coll_idx'::regclass ORDER BY indexrelid::regclass::text;
SELECT c.relname, a.attnum, a.attname, a.atttypid::regtype, a.attcollation FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid WHERE c.relname LIKE 'coll_idx_%' ORDER BY c.relname, a.attnum;
SELECT indexname, indexdef FROM pg_indexes WHERE tablename = 'coll_idx' ORDER BY indexname;
SELECT pg_get_indexdef('coll_idx_ab'::regclass, 1, true), pg_get_indexdef('coll_idx_b'::regclass, 1, true), pg_get_indexdef('coll_idx_b'::regclass, 2, true);

-- Row types of tables and views (records lane, wave 6) as clients read them.
SELECT c.relname, c.relkind, c.reltype::regtype, t.typtype, t.typrelid = c.oid, t.typarray::regtype, format_type(c.reltype, NULL) FROM pg_class c JOIN pg_type t ON t.oid = c.reltype WHERE c.relnamespace IN ('public'::regnamespace, 'app'::regnamespace) ORDER BY c.relname;
