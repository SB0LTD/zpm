-- PostgreSQL's deparsed SQL text (ruleutils.c): pg_get_viewdef, pg_views and
-- information_schema.views, pg_get_constraintdef and check_constraints,
-- pg_get_indexdef, pg_get_triggerdef, pg_get_functiondef and the argument
-- functions, pg_get_expr over defaults, index expressions and predicates,
-- pg_get_ruledef and pg_get_serial_sequence.

CREATE VIEW v_join AS SELECT p.id, c.qty, p.name || 'x' AS nm FROM parent p JOIN child c ON c.pid = p.id WHERE c.note = 'abc' ORDER BY p.id;
CREATE VIEW v_group AS SELECT count(*) AS n, pid FROM child GROUP BY pid HAVING count(*) > 1;
CREATE VIEW v_case AS SELECT id, CASE WHEN amount > 10 THEN 'big' ELSE 'small' END AS size, coalesce(code, 'none') AS code2, amount * 2 AS dbl FROM parent;
CREATE VIEW v_varchar AS SELECT code FROM parent WHERE code = 'abc';
CREATE VIEW v_left AS SELECT p.name, c.note FROM parent p LEFT JOIN child c ON p.id = c.pid;
CREATE VIEW v_union AS SELECT id FROM parent UNION SELECT pid FROM child;
CREATE VIEW v_limit AS SELECT id, name FROM parent ORDER BY name DESC LIMIT 5 OFFSET 2;
CREATE VIEW v_distinct AS SELECT DISTINCT name FROM parent;
CREATE VIEW v_cast AS SELECT id::text AS t, CAST(amount AS integer) AS i, created::date AS d FROM parent;
CREATE VIEW v_nested AS SELECT id FROM v1 WHERE name LIKE 'a%';
CREATE VIEW v_func AS SELECT upper(name) AS u, length(name) AS l, now() AS ts FROM parent;
CREATE VIEW v_null AS SELECT id FROM parent WHERE code IS NULL OR amount IS NOT NULL AND NOT id = 3;
CREATE VIEW v_in AS SELECT id FROM parent WHERE id IN (1, 2, 3) AND name NOT IN ('a', 'b');
CREATE VIEW v_between AS SELECT id FROM parent WHERE id BETWEEN 1 AND 5;
CREATE VIEW v_sub AS SELECT id FROM parent WHERE id IN (SELECT pid FROM child) AND EXISTS (SELECT 1 FROM child WHERE child.pid = parent.id);
CREATE VIEW v_cte AS WITH x AS (SELECT id FROM parent) SELECT id FROM x;
CREATE VIEW v_neg AS SELECT -id AS m, id % 3 AS r, amount / 2 AS h, (id + 1) * 2 AS q FROM parent;
CREATE VIEW v_bool AS SELECT id FROM parent WHERE (id > 1 OR id < 0) AND (name = 'a' OR name = 'b');
CREATE VIEW v_check AS SELECT id, name FROM parent WHERE id > 0 WITH CHECK OPTION;
SELECT pg_get_viewdef('v1'::regclass);
SELECT pg_get_viewdef('v1'::regclass, true);
SELECT pg_get_viewdef('v1');
SELECT c.relname, pg_get_viewdef(c.oid) FROM pg_class c WHERE c.relkind = 'v' AND c.relnamespace = 'public'::regnamespace ORDER BY c.relname;
SELECT c.relname, pg_get_viewdef(c.oid, true) FROM pg_class c WHERE c.relkind = 'v' AND c.relnamespace = 'public'::regnamespace ORDER BY c.relname;
SELECT viewname, definition FROM pg_views WHERE schemaname = 'public' ORDER BY viewname;
SELECT table_name, view_definition, check_option FROM information_schema.views WHERE table_schema = 'public' ORDER BY table_name;

CREATE TABLE chk (a integer, b numeric, c text, d varchar(5), e date, f boolean,
  CONSTRAINT c1 CHECK (a > 0 AND a < 100),
  CONSTRAINT c2 CHECK (b BETWEEN 0 AND 10),
  CONSTRAINT c3 CHECK (c IN ('x', 'y')),
  CONSTRAINT c4 CHECK (d <> ''),
  CONSTRAINT c5 CHECK (e > '2020-01-01'),
  CONSTRAINT c6 CHECK (f OR a IS NULL),
  CONSTRAINT c7 CHECK (length(c) < 10),
  CONSTRAINT c8 CHECK (c LIKE 'a%'),
  CONSTRAINT c9 CHECK (a + 1 > b),
  CONSTRAINT c10 CHECK (NOT f),
  CONSTRAINT c11 CHECK (a <> ALL (ARRAY[1, 2])),
  CONSTRAINT c12 CHECK (b >= 1.5));
CREATE TABLE fk2 (x integer, y varchar(10), z integer DEFAULT 0,
  CONSTRAINT fk2_xy UNIQUE (x, y),
  CONSTRAINT fk2_ref FOREIGN KEY (x) REFERENCES parent (id) ON UPDATE RESTRICT ON DELETE SET NULL,
  CONSTRAINT fk2_def FOREIGN KEY (z) REFERENCES parent ON DELETE SET DEFAULT DEFERRABLE,
  CONSTRAINT fk2_nnd UNIQUE NULLS NOT DISTINCT (z));
SELECT conname, contype, pg_get_constraintdef(oid), pg_get_constraintdef(oid, true) FROM pg_constraint WHERE conrelid IN ('parent'::regclass, 'child'::regclass, 'chk'::regclass, 'fk2'::regclass, 'app.item'::regclass) ORDER BY conname;
SELECT constraint_name, check_clause FROM information_schema.check_constraints WHERE constraint_schema IN ('public', 'app') ORDER BY constraint_name;
SELECT conname, pg_get_expr(conbin, conrelid), pg_get_expr(conbin, conrelid, true) FROM pg_constraint WHERE contype = 'c' AND conrelid IN ('parent'::regclass, 'child'::regclass, 'chk'::regclass) ORDER BY conname;

-- MATCH FULL: an all-NULL key skips the check, a mix is 23503 (at COMMIT
-- when deferred), and ALTER TABLE ADD checks the existing rows.
CREATE TABLE fk3 (x integer, y varchar(10), CONSTRAINT fk3_full FOREIGN KEY (x, y) REFERENCES fk2 (x, y) MATCH FULL ON DELETE CASCADE);
SELECT conname, confmatchtype, pg_get_constraintdef(oid) FROM pg_constraint WHERE contype = 'f' ORDER BY conname;
SELECT constraint_name, match_option, update_rule, delete_rule FROM information_schema.referential_constraints ORDER BY constraint_name;
INSERT INTO fk3 VALUES (NULL, NULL);
INSERT INTO fk3 VALUES (1, NULL);
INSERT INTO fk3 VALUES (NULL, 'a');
UPDATE fk3 SET x = 2;
CREATE TABLE fk4 (x integer, y varchar(10));
INSERT INTO fk4 VALUES (1, NULL);
ALTER TABLE fk4 ADD CONSTRAINT fk4_full FOREIGN KEY (x, y) REFERENCES fk2 (x, y) MATCH FULL;
ALTER TABLE fk4 ADD CONSTRAINT fk4_simple FOREIGN KEY (x, y) REFERENCES fk2 (x, y) MATCH SIMPLE;
CREATE TABLE fk5 (x integer, y varchar(10), CONSTRAINT fk5_full FOREIGN KEY (x, y) REFERENCES fk2 (x, y) MATCH FULL DEFERRABLE INITIALLY DEFERRED);
BEGIN;
INSERT INTO fk5 VALUES (1, NULL);
COMMIT;
SELECT count(*) FROM fk5;
CREATE TABLE fk6 (x integer REFERENCES parent (id) MATCH PARTIAL);

CREATE TABLE defs (a integer DEFAULT 1, b integer DEFAULT -1, c numeric DEFAULT 1.5, d text DEFAULT 'q', e varchar(5) DEFAULT 'v',
  f timestamp DEFAULT CURRENT_TIMESTAMP, g date DEFAULT CURRENT_DATE, h boolean DEFAULT false, i bigint DEFAULT 2 + 3,
  j text DEFAULT upper('x'), k integer GENERATED ALWAYS AS (a * 2) STORED, l double precision DEFAULT 1e3,
  m numeric(5,2) DEFAULT 0.5, n text DEFAULT 'it''s', o integer DEFAULT nextval('seq1'), p smallint DEFAULT 7, q bigint DEFAULT 10000000000);
SELECT a.attname, pg_get_expr(d.adbin, d.adrelid), pg_get_expr(d.adbin, d.adrelid, true) FROM pg_attrdef d JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum WHERE d.adrelid IN ('defs'::regclass, 'parent'::regclass, 'child'::regclass, 'app.item'::regclass) ORDER BY d.adrelid::regclass::text, d.adnum;
SELECT table_name, column_name, column_default, generation_expression FROM information_schema.columns WHERE table_schema IN ('public', 'app') AND (column_default IS NOT NULL OR generation_expression IS NOT NULL) ORDER BY table_name, ordinal_position;

CREATE INDEX chk_expr ON chk ((a + 1));
CREATE INDEX chk_multi ON chk (upper(c), a) WHERE d IS NOT NULL;
CREATE INDEX chk_hash ON chk USING hash (c);
CREATE UNIQUE INDEX chk_nnd ON chk (a) NULLS NOT DISTINCT;
CREATE INDEX chk_where ON chk (e) WHERE f AND a > 5;
SELECT indexrelid::regclass, pg_get_indexdef(indexrelid), pg_get_indexdef(indexrelid, 0, true) FROM pg_index WHERE indrelid IN ('parent'::regclass, 'child'::regclass, 'chk'::regclass, 'fk2'::regclass, 'app.item'::regclass) ORDER BY indexrelid::regclass::text;
SELECT indexrelid::regclass, k, pg_get_indexdef(indexrelid, k, true), pg_get_indexdef(indexrelid, k, false) FROM pg_index, generate_series(1, 3) k WHERE indrelid IN ('child'::regclass, 'chk'::regclass) ORDER BY indexrelid::regclass::text, k;
SELECT indexrelid::regclass, pg_get_expr(indexprs, indrelid), pg_get_expr(indpred, indrelid), pg_get_expr(indpred, indrelid, true) FROM pg_index WHERE indrelid IN ('child'::regclass, 'chk'::regclass) ORDER BY indexrelid::regclass::text;
SELECT indexname, indexdef FROM pg_indexes WHERE schemaname IN ('public', 'app') ORDER BY indexname;

CREATE TRIGGER parent_stmt AFTER INSERT OR DELETE ON parent FOR EACH STATEMENT EXECUTE FUNCTION trg();
CREATE TRIGGER parent_cols BEFORE UPDATE OF name, code ON parent FOR EACH ROW WHEN (OLD.name IS DISTINCT FROM NEW.name) EXECUTE FUNCTION trg('a', 'b');
CREATE TRIGGER chk_when BEFORE INSERT ON chk FOR EACH ROW WHEN (NEW.a > 1 AND NEW.c <> 'z') EXECUTE FUNCTION trg();
SELECT tgname, pg_get_triggerdef(oid), pg_get_triggerdef(oid, true) FROM pg_trigger WHERE NOT tgisinternal ORDER BY tgname;
SELECT trigger_name, event_manipulation, action_condition, action_statement FROM information_schema.triggers ORDER BY trigger_name, event_manipulation;

CREATE FUNCTION f_out(IN x integer, OUT y integer, OUT z text) LANGUAGE sql AS 'SELECT x, ''a''';
CREATE FUNCTION f_set(n integer) RETURNS SETOF integer LANGUAGE sql STABLE AS 'SELECT generate_series(1, n)';
CREATE FUNCTION f_table(n integer) RETURNS TABLE(a integer, b text) LANGUAGE sql AS $$SELECT n, 'x'$$;
CREATE FUNCTION f_var(VARIADIC xs integer[]) RETURNS integer LANGUAGE sql AS 'SELECT 1';
CREATE PROCEDURE p1(a integer, INOUT b text) LANGUAGE sql AS 'SELECT 1';
CREATE FUNCTION f_strict(a text) RETURNS text LANGUAGE plpgsql STRICT SECURITY DEFINER AS $$BEGIN RETURN a; END$$;
CREATE FUNCTION f_def(a integer, b text DEFAULT 'x', c numeric DEFAULT 1.5) RETURNS text LANGUAGE sql AS 'SELECT b';
SELECT proname, pg_get_function_arguments(oid), pg_get_function_identity_arguments(oid), pg_get_function_result(oid) FROM pg_proc WHERE pronamespace = 'public'::regnamespace ORDER BY proname;
SELECT proname, pg_get_functiondef(oid) FROM pg_proc WHERE pronamespace = 'public'::regnamespace ORDER BY proname;

CREATE TABLE logt (id integer, msg text);
CREATE RULE r_nothing AS ON INSERT TO logt WHERE NEW.id < 0 DO INSTEAD NOTHING;
CREATE RULE r_also AS ON DELETE TO parent DO ALSO INSERT INTO logt VALUES (OLD.id, 'deleted');
SELECT rulename, pg_get_ruledef(oid), pg_get_ruledef(oid, true) FROM pg_rewrite WHERE rulename <> '_RETURN' AND ev_class >= 16384 ORDER BY rulename;
SELECT rulename, definition FROM pg_rules WHERE schemaname = 'public' ORDER BY rulename;
SELECT r.ev_class::regclass, pg_get_ruledef(r.oid, true) FROM pg_rewrite r WHERE r.rulename = '_RETURN' AND r.ev_class = 'v1'::regclass;

SELECT pg_get_serial_sequence('child', 'cid'), pg_get_serial_sequence('app.item', 'k'), pg_get_serial_sequence('parent', 'id'), pg_get_serial_sequence('public.child', 'cid');
SELECT pg_get_serial_sequence('"child"', 'cid');
SELECT pg_get_serial_sequence('nosuch', 'cid');
SELECT pg_get_serial_sequence('child', 'nosuch');

-- Definitions wider than a text cell (Config.text_bytes): the statement's
-- value region, then the session's bounded wide-value memory.
CREATE TABLE wide_names (first_rather_long_column_name_here integer, second_rather_long_column_name_here integer, third_rather_long_column_name_here text, fourth_rather_long_column_name_here text, fifth_rather_long_column_name_here text, sixth_rather_long_column_name_here text);
CREATE INDEX wide_names_all ON wide_names (first_rather_long_column_name_here, second_rather_long_column_name_here, third_rather_long_column_name_here, fourth_rather_long_column_name_here, fifth_rather_long_column_name_here, sixth_rather_long_column_name_here);
CREATE VIEW wide_view AS SELECT * FROM wide_names WHERE first_rather_long_column_name_here > 0 AND second_rather_long_column_name_here < 10;
SELECT pg_get_indexdef('wide_names_all'::regclass), length(pg_get_indexdef('wide_names_all'::regclass));
SELECT indexname, indexdef FROM pg_indexes WHERE tablename = 'wide_names';
SELECT pg_get_viewdef('wide_view'::regclass), pg_get_viewdef('wide_view'::regclass, true);
SELECT table_name, view_definition FROM information_schema.views WHERE table_name = 'wide_view';
