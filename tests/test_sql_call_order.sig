//! When and how often user functions and triggers run (round 22, order
//! lane). A function that raises a notice shows it: the order of a WHERE's
//! conditions (cost, then security level), how far a condition moves below
//! a view, a join or a grouping, that every UPDATE ... FROM, DELETE ...
//! USING and MERGE filter runs once per row it reads, the order rows are
//! visited in, the trigger queue of cascades and unread WITH entries, and
//! user aggregates sharing one transition state. The statements, notices
//! and rows are PostgreSQL 18.7's (select_views, rowsecurity,
//! updatable_views, triggers, subselect, aggregates). The assertion counter
//! proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 32, .columns = 12, .rows_per_table = 64, .result_rows = 128, .work_rows = 256, .name_bytes = 63, .text_bytes = 512, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .schemas = 6, .sequences = 6, .expr_nodes = 4096, .relations = 12, .subqueries = 48, .ctes = 8, .routines = 32, .triggers = 40, .rules = 8, .catalog_objects = 96 });

/// `notes`: the notices, one per line. `rows`: `a|b;c|d`, NULL as nothing.
const Case = struct { sql: []const u8, notes: []const u8 = "", rows: ?[]const u8 = null, fails: ?[]const u8 = null };

const select_views = [_]Case{
    .{ .sql = "CREATE ROLE regress_alice" },
    .{ .sql = "CREATE FUNCTION f_leak (text)\n       RETURNS bool LANGUAGE 'plpgsql' COST 0.0000001\n       AS 'BEGIN RAISE NOTICE ''f_leak => %'', $1; RETURN true; END'" },
    .{ .sql = "CREATE TABLE customer (\n       cid      int primary key,\n       name     text not null,\n       tel      text,\n       passwd\ttext\n)" },
    .{ .sql = "CREATE TABLE credit_card (\n       cid      int references customer(cid),\n       cnum     text,\n       climit   int\n)" },
    .{ .sql = "CREATE TABLE credit_usage (\n       cid      int references customer(cid),\n       ymd      date,\n       usage    int\n)" },
    .{ .sql = "INSERT INTO customer\n       VALUES (101, 'regress_alice', '+81-12-3456-7890', 'passwd123'),\n              (102, 'regress_bob',   '+01-234-567-8901', 'beafsteak'),\n              (103, 'regress_eve',   '+49-8765-43210',   'hamburger')" },
    .{ .sql = "INSERT INTO credit_card\n       VALUES (101, '1111-2222-3333-4444', 4000),\n              (102, '5555-6666-7777-8888', 3000),\n              (103, '9801-2345-6789-0123', 2000)" },
    .{ .sql = "INSERT INTO credit_usage\n       VALUES (101, '2011-09-15', 120),\n\t      (101, '2011-10-05',  90),\n\t      (101, '2011-10-18', 110),\n\t      (101, '2011-10-21', 200),\n\t      (101, '2011-11-10',  80),\n\t      (102, '2011-09-22', 300),\n\t      (102, '2011-10-12', 120),\n\t      (102, '2011-10-28', 200),\n\t      (103, '2011-10-15', 480)" },
    .{ .sql = "CREATE VIEW my_property_normal AS\n       SELECT * FROM customer WHERE name = current_user" },
    .{ .sql = "CREATE VIEW my_property_secure WITH (security_barrier) AS\n       SELECT * FROM customer WHERE name = current_user" },
    .{ .sql = "CREATE VIEW my_credit_card_normal AS\n       SELECT * FROM customer l NATURAL JOIN credit_card r\n       WHERE l.name = current_user" },
    .{ .sql = "CREATE VIEW my_credit_card_secure WITH (security_barrier) AS\n       SELECT * FROM customer l NATURAL JOIN credit_card r\n       WHERE l.name = current_user" },
    .{ .sql = "CREATE VIEW my_credit_card_usage_normal AS\n       SELECT * FROM my_credit_card_secure l NATURAL JOIN credit_usage r" },
    .{ .sql = "CREATE VIEW my_credit_card_usage_secure WITH (security_barrier) AS\n       SELECT * FROM my_credit_card_secure l NATURAL JOIN credit_usage r" },
    .{ .sql = "GRANT SELECT ON my_property_normal TO public" },
    .{ .sql = "GRANT SELECT ON my_property_secure TO public" },
    .{ .sql = "GRANT SELECT ON my_credit_card_normal TO public" },
    .{ .sql = "GRANT SELECT ON my_credit_card_secure TO public" },
    .{ .sql = "GRANT SELECT ON my_credit_card_usage_normal TO public" },
    .{ .sql = "GRANT SELECT ON my_credit_card_usage_secure TO public" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_alice" },
    .{ .sql = "SELECT * FROM my_property_normal WHERE f_leak(passwd)", .notes = "f_leak => passwd123\nf_leak => beafsteak\nf_leak => hamburger", .rows = "101|regress_alice|+81-12-3456-7890|passwd123" },
    .{ .sql = "SELECT * FROM my_property_secure WHERE f_leak(passwd)", .notes = "f_leak => passwd123", .rows = "101|regress_alice|+81-12-3456-7890|passwd123" },
    .{ .sql = "SELECT * FROM my_property_normal v\n\t\tWHERE f_leak('passwd') AND f_leak(passwd)", .notes = "f_leak => passwd\nf_leak => passwd123\nf_leak => passwd\nf_leak => beafsteak\nf_leak => passwd\nf_leak => hamburger", .rows = "101|regress_alice|+81-12-3456-7890|passwd123" },
    .{ .sql = "SELECT * FROM my_property_secure v\n\t\tWHERE f_leak('passwd') AND f_leak(passwd)", .notes = "f_leak => passwd\nf_leak => passwd123\nf_leak => passwd\nf_leak => passwd", .rows = "101|regress_alice|+81-12-3456-7890|passwd123" },
    .{ .sql = "SELECT * FROM my_credit_card_normal WHERE f_leak(cnum)", .notes = "f_leak => 1111-2222-3333-4444\nf_leak => 5555-6666-7777-8888\nf_leak => 9801-2345-6789-0123", .rows = "101|regress_alice|+81-12-3456-7890|passwd123|1111-2222-3333-4444|4000" },
    .{ .sql = "SELECT * FROM my_credit_card_secure WHERE f_leak(cnum)", .notes = "f_leak => 1111-2222-3333-4444", .rows = "101|regress_alice|+81-12-3456-7890|passwd123|1111-2222-3333-4444|4000" },
    .{ .sql = "SELECT * FROM my_credit_card_usage_normal\n       WHERE f_leak(cnum) AND ymd >= '2011-10-01' AND ymd < '2011-11-01'", .notes = "f_leak => 1111-2222-3333-4444", .rows = "101|regress_alice|+81-12-3456-7890|passwd123|1111-2222-3333-4444|4000|2011-10-05|90;101|regress_alice|+81-12-3456-7890|passwd123|1111-2222-3333-4444|4000|2011-10-18|110;101|regress_alice|+81-12-3456-7890|passwd123|1111-2222-3333-4444|4000|2011-10-21|200" },
    .{ .sql = "SELECT * FROM my_credit_card_usage_secure\n       WHERE f_leak(cnum) AND ymd >= '2011-10-01' AND ymd < '2011-11-01'", .notes = "f_leak => 1111-2222-3333-4444\nf_leak => 1111-2222-3333-4444\nf_leak => 1111-2222-3333-4444", .rows = "101|regress_alice|+81-12-3456-7890|passwd123|1111-2222-3333-4444|4000|2011-10-05|90;101|regress_alice|+81-12-3456-7890|passwd123|1111-2222-3333-4444|4000|2011-10-18|110;101|regress_alice|+81-12-3456-7890|passwd123|1111-2222-3333-4444|4000|2011-10-21|200" },
    .{ .sql = "PREPARE p1 AS SELECT * FROM my_property_normal WHERE f_leak(passwd)" },
    .{ .sql = "PREPARE p2 AS SELECT * FROM my_property_secure WHERE f_leak(passwd)" },
    .{ .sql = "EXECUTE p1", .notes = "f_leak => passwd123\nf_leak => beafsteak\nf_leak => hamburger", .rows = "101|regress_alice|+81-12-3456-7890|passwd123" },
    .{ .sql = "EXECUTE p2", .notes = "f_leak => passwd123", .rows = "101|regress_alice|+81-12-3456-7890|passwd123" },
    .{ .sql = "RESET SESSION AUTHORIZATION" },
    .{ .sql = "ALTER VIEW my_property_normal SET (security_barrier=true)" },
    .{ .sql = "ALTER VIEW my_property_secure SET (security_barrier=false)" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_alice" },
    .{ .sql = "EXECUTE p1", .notes = "f_leak => passwd123", .rows = "101|regress_alice|+81-12-3456-7890|passwd123" },
    .{ .sql = "EXECUTE p2", .notes = "f_leak => passwd123\nf_leak => beafsteak\nf_leak => hamburger", .rows = "101|regress_alice|+81-12-3456-7890|passwd123" },
};

const row_security_update = [_]Case{
    .{ .sql = "CREATE USER regress_rls_alice NOLOGIN" },
    .{ .sql = "CREATE USER regress_rls_bob NOLOGIN" },
    .{ .sql = "CREATE SCHEMA regress_rls_schema" },
    .{ .sql = "GRANT ALL ON SCHEMA regress_rls_schema TO public" },
    .{ .sql = "SET search_path = regress_rls_schema" },
    .{ .sql = "CREATE OR REPLACE FUNCTION f_leak(text) RETURNS bool\n    COST 0.0000001 LANGUAGE plpgsql\n    AS 'BEGIN RAISE NOTICE ''f_leak => %'', $1; RETURN true; END'" },
    .{ .sql = "GRANT EXECUTE ON FUNCTION f_leak(text) TO public" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_alice" },
    .{ .sql = "SET row_security TO ON" },
    .{ .sql = "CREATE TABLE t1 (id int not null primary key, a int, junk1 text, b text)" },
    .{ .sql = "ALTER TABLE t1 DROP COLUMN junk1" },
    .{ .sql = "GRANT ALL ON t1 TO public" },
    .{ .sql = "INSERT INTO t1  VALUES ('101', '1', 'aba'), ('102', '2', 'bbb'), ('103', '3', 'ccc'), ('104', '4', 'dad')" },
    .{ .sql = "CREATE TABLE t2 (c float) INHERITS (t1)" },
    .{ .sql = "GRANT ALL ON t2 TO public" },
    .{ .sql = "INSERT INTO t2  VALUES ('201', '1', 'abc', '1.1'), ('202', '2', 'bcd', '2.2'), ('203', '3', 'cde', '3.3'), ('204', '4', 'def', '4.4')" },
    .{ .sql = "CREATE TABLE t3 (id int not null primary key, c text, b text, a int)" },
    .{ .sql = "ALTER TABLE t3 INHERIT t1" },
    .{ .sql = "GRANT ALL ON t3 TO public" },
    .{ .sql = "INSERT INTO t3 (id, a,b,c) VALUES ('301', '1', 'xxx', 'X'), ('302', '2', 'yyy', 'Y'), ('303', '3', 'zzz', 'Z')" },
    .{ .sql = "CREATE POLICY p1 ON t1 FOR ALL TO PUBLIC USING (a % 2 = 0)" },
    .{ .sql = "CREATE POLICY p2 ON t2 FOR ALL TO PUBLIC USING (a % 2 = 1)" },
    .{ .sql = "ALTER TABLE t1 ENABLE ROW LEVEL SECURITY" },
    .{ .sql = "ALTER TABLE t2 ENABLE ROW LEVEL SECURITY" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_bob" },
    .{ .sql = "SELECT * FROM t1", .rows = "102|2|bbb;104|4|dad;202|2|bcd;204|4|def;302|2|yyy" },
    .{ .sql = "SELECT * FROM t1 WHERE f_leak(b)", .notes = "f_leak => bbb\nf_leak => dad\nf_leak => bcd\nf_leak => def\nf_leak => yyy", .rows = "102|2|bbb;104|4|dad;202|2|bcd;204|4|def;302|2|yyy" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_bob" },
    .{ .sql = "UPDATE t1 SET b = b || b WHERE f_leak(b)", .notes = "f_leak => bbb\nf_leak => dad\nf_leak => bcd\nf_leak => def\nf_leak => yyy" },
    .{ .sql = "UPDATE only t1 SET b = b || '_updt' WHERE f_leak(b)", .notes = "f_leak => bbbbbb\nf_leak => daddad" },
    .{ .sql = "UPDATE only t1 SET b = b WHERE f_leak(b) RETURNING tableoid::regclass::text, *, t1", .notes = "f_leak => bbbbbb_updt\nf_leak => daddad_updt", .rows = "t1|102|2|bbbbbb_updt|(102,2,bbbbbb_updt);t1|104|4|daddad_updt|(104,4,daddad_updt)" },
    .{ .sql = "UPDATE t1 SET b = b WHERE f_leak(b) RETURNING *", .notes = "f_leak => bbbbbb_updt\nf_leak => daddad_updt\nf_leak => bcdbcd\nf_leak => defdef\nf_leak => yyyyyy", .rows = "102|2|bbbbbb_updt;104|4|daddad_updt;202|2|bcdbcd;204|4|defdef;302|2|yyyyyy" },
    .{ .sql = "UPDATE t1 SET b = b WHERE f_leak(b) RETURNING tableoid::regclass::text, *, t1", .notes = "f_leak => bbbbbb_updt\nf_leak => daddad_updt\nf_leak => bcdbcd\nf_leak => defdef\nf_leak => yyyyyy", .rows = "t1|102|2|bbbbbb_updt|(102,2,bbbbbb_updt);t1|104|4|daddad_updt|(104,4,daddad_updt);t2|202|2|bcdbcd|(202,2,bcdbcd);t2|204|4|defdef|(204,4,defdef);t3|302|2|yyyyyy|(302,2,yyyyyy)" },
    .{ .sql = "UPDATE t2 SET b=t2.b FROM t3\nWHERE t2.a = 3 and t3.a = 2 AND f_leak(t2.b) AND f_leak(t3.b)", .notes = "f_leak => cde\nf_leak => yyyyyy" },
    .{ .sql = "UPDATE t1 SET b=t1.b FROM t2\nWHERE t1.a = 3 and t2.a = 3 AND f_leak(t1.b) AND f_leak(t2.b)", .notes = "f_leak => cde" },
    .{ .sql = "UPDATE t2 SET b=t2.b FROM t1\nWHERE t1.a = 3 and t2.a = 3 AND f_leak(t1.b) AND f_leak(t2.b)", .notes = "f_leak => cde" },
    .{ .sql = "UPDATE t2 t2_1 SET b = t2_2.b FROM t2 t2_2\nWHERE t2_1.a = 3 AND t2_2.a = t2_1.a AND t2_2.b = t2_1.b\nAND f_leak(t2_1.b) AND f_leak(t2_2.b) RETURNING *, t2_1, t2_2", .notes = "f_leak => cde\nf_leak => cde", .rows = "203|3|cde|3.3|203|3|cde|3.3|(203,3,cde,3.3)|(203,3,cde,3.3)" },
    .{ .sql = "UPDATE t1 t1_1 SET b = t1_2.b FROM t1 t1_2\nWHERE t1_1.a = 4 AND t1_2.a = t1_1.a AND t1_2.b = t1_1.b\nAND f_leak(t1_1.b) AND f_leak(t1_2.b) RETURNING *, t1_1, t1_2", .notes = "f_leak => daddad_updt\nf_leak => daddad_updt\nf_leak => defdef\nf_leak => defdef", .rows = "104|4|daddad_updt|104|4|daddad_updt|(104,4,daddad_updt)|(104,4,daddad_updt);204|4|defdef|204|4|defdef|(204,4,defdef)|(204,4,defdef)" },
    .{ .sql = "RESET SESSION AUTHORIZATION" },
    .{ .sql = "SET row_security TO OFF" },
    .{ .sql = "SELECT * FROM t1 ORDER BY a,b", .rows = "101|1|aba;201|1|abc;301|1|xxx;102|2|bbbbbb_updt;202|2|bcdbcd;302|2|yyyyyy;103|3|ccc;203|3|cde;303|3|zzz;104|4|daddad_updt;204|4|defdef" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_bob" },
    .{ .sql = "SET row_security TO ON" },
    .{ .sql = "DELETE FROM only t1 WHERE f_leak(b) RETURNING tableoid::regclass::text, *, t1", .notes = "f_leak => bbbbbb_updt\nf_leak => daddad_updt", .rows = "t1|102|2|bbbbbb_updt|(102,2,bbbbbb_updt);t1|104|4|daddad_updt|(104,4,daddad_updt)" },
    .{ .sql = "DELETE FROM t1 WHERE f_leak(b) RETURNING tableoid::regclass::text, *, t1", .notes = "f_leak => bcdbcd\nf_leak => defdef\nf_leak => yyyyyy", .rows = "t2|202|2|bcdbcd|(202,2,bcdbcd);t2|204|4|defdef|(204,4,defdef);t3|302|2|yyyyyy|(302,2,yyyyyy)" },
};

const row_security_view = [_]Case{
    .{ .sql = "CREATE USER regress_rls_alice NOLOGIN" },
    .{ .sql = "CREATE USER regress_rls_bob NOLOGIN" },
    .{ .sql = "CREATE USER regress_rls_carol NOLOGIN" },
    .{ .sql = "CREATE FUNCTION public.fipshash(text) RETURNS text STRICT IMMUTABLE LANGUAGE sql RETURN substr(encode(sha256($1::bytea), 'hex'), 1, 32)" },
    .{ .sql = "CREATE SCHEMA regress_rls_schema" },
    .{ .sql = "GRANT ALL ON SCHEMA regress_rls_schema TO public" },
    .{ .sql = "SET search_path = regress_rls_schema" },
    .{ .sql = "CREATE OR REPLACE FUNCTION f_leak(text) RETURNS bool\n    COST 0.0000001 LANGUAGE plpgsql\n    AS 'BEGIN RAISE NOTICE ''f_leak => %'', $1; RETURN true; END'" },
    .{ .sql = "GRANT EXECUTE ON FUNCTION f_leak(text) TO public" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_alice" },
    .{ .sql = "CREATE TABLE b1 (a int, b text)" },
    .{ .sql = "INSERT INTO b1 (SELECT x, public.fipshash(x::text) FROM generate_series(-10,10) x)" },
    .{ .sql = "CREATE POLICY p1 ON b1 USING (a % 2 = 0)" },
    .{ .sql = "ALTER TABLE b1 ENABLE ROW LEVEL SECURITY" },
    .{ .sql = "GRANT ALL ON b1 TO regress_rls_bob" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_bob" },
    .{ .sql = "CREATE VIEW bv1 WITH (security_barrier) AS SELECT * FROM b1 WHERE a > 0 WITH CHECK OPTION" },
    .{ .sql = "GRANT ALL ON bv1 TO regress_rls_carol" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_carol" },
    .{ .sql = "SELECT * FROM bv1 WHERE f_leak(b)", .notes = "f_leak => d4735e3a265e16eee03f59718b9b5d03\nf_leak => 4b227777d4dd1fc61c6f884f48641d02\nf_leak => e7f6c011776e8db7cd330b54174fd76f\nf_leak => 2c624232cdd221771294dfbb310aca00\nf_leak => 4a44dc15364204a80fe80e9039455cc1", .rows = "2|d4735e3a265e16eee03f59718b9b5d03;4|4b227777d4dd1fc61c6f884f48641d02;6|e7f6c011776e8db7cd330b54174fd76f;8|2c624232cdd221771294dfbb310aca00;10|4a44dc15364204a80fe80e9039455cc1" },
    .{ .sql = "INSERT INTO bv1 VALUES (-1, 'xxx')", .fails = "new row violates row-level security policy for table \"b1\"" },
    .{ .sql = "INSERT INTO bv1 VALUES (11, 'xxx')", .fails = "new row violates row-level security policy for table \"b1\"" },
    .{ .sql = "INSERT INTO bv1 VALUES (12, 'xxx')" },
    .{ .sql = "UPDATE bv1 SET b = 'yyy' WHERE a = 4 AND f_leak(b)", .notes = "f_leak => 4b227777d4dd1fc61c6f884f48641d02" },
    .{ .sql = "DELETE FROM bv1 WHERE a = 6 AND f_leak(b)", .notes = "f_leak => e7f6c011776e8db7cd330b54174fd76f" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_alice" },
    .{ .sql = "SELECT * FROM b1", .rows = "-10|c171d4ec282b23db89a99880cd624e9b;-9|d5c534fde62beb89c745a59952c8efed;-8|e91592205d3881e3ea35d66973bb4898;-7|a770d3270c9dcdedf12ed9fd70444f7c;-6|03b26944890929ff751653acb2f2af79;-5|37aa1ccf80e481832b2db282d4d4f895;-4|e5e0093f285a4fb94c3fcc2ad7fd04ed;-3|615bdd17c2556f82f384392ea8557f8c;-2|cf3bae39dd692048a8bf961182e6a34d;-1|1bad6b8cf97131fceab8543e81f77571;0|5feceb66ffc86f38d952786c6d696c79;1|6b86b273ff34fce19d6b804eff5a3f57;2|d4735e3a265e16eee03f59718b9b5d03;3|4e07408562bedb8b60ce05c1decfe3ad;5|ef2d127de37b942baad06145e54b0c61;7|7902699be42c8a8e46fbbb4501726517;8|2c624232cdd221771294dfbb310aca00;9|19581e27de7ced00ff1ce50b2047e7a5;10|4a44dc15364204a80fe80e9039455cc1;12|xxx;4|yyy" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_alice" },
    .{ .sql = "CREATE TABLE x1 (a int, b text, c text)" },
    .{ .sql = "GRANT ALL ON x1 TO PUBLIC" },
    .{ .sql = "INSERT INTO x1 VALUES\n    (1, 'abc', 'regress_rls_bob'),\n    (2, 'bcd', 'regress_rls_bob'),\n    (3, 'cde', 'regress_rls_carol'),\n    (4, 'def', 'regress_rls_carol'),\n    (5, 'efg', 'regress_rls_bob'),\n    (6, 'fgh', 'regress_rls_bob'),\n    (7, 'fgh', 'regress_rls_carol'),\n    (8, 'fgh', 'regress_rls_carol')" },
    .{ .sql = "CREATE POLICY p0 ON x1 FOR ALL USING (c = current_user)" },
    .{ .sql = "CREATE POLICY p1 ON x1 FOR SELECT USING (a % 2 = 0)" },
    .{ .sql = "CREATE POLICY p2 ON x1 FOR INSERT WITH CHECK (a % 2 = 1)" },
    .{ .sql = "CREATE POLICY p3 ON x1 FOR UPDATE USING (a % 2 = 0)" },
    .{ .sql = "CREATE POLICY p4 ON x1 FOR DELETE USING (a < 8)" },
    .{ .sql = "ALTER TABLE x1 ENABLE ROW LEVEL SECURITY" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_bob" },
    .{ .sql = "SELECT * FROM x1 WHERE f_leak(b) ORDER BY a ASC", .notes = "f_leak => abc\nf_leak => bcd\nf_leak => def\nf_leak => efg\nf_leak => fgh\nf_leak => fgh", .rows = "1|abc|regress_rls_bob;2|bcd|regress_rls_bob;4|def|regress_rls_carol;5|efg|regress_rls_bob;6|fgh|regress_rls_bob;8|fgh|regress_rls_carol" },
    .{ .sql = "UPDATE x1 SET b = b || '_updt' WHERE f_leak(b) RETURNING *", .notes = "f_leak => abc\nf_leak => bcd\nf_leak => def\nf_leak => efg\nf_leak => fgh\nf_leak => fgh", .rows = "1|abc_updt|regress_rls_bob;2|bcd_updt|regress_rls_bob;4|def_updt|regress_rls_carol;5|efg_updt|regress_rls_bob;6|fgh_updt|regress_rls_bob;8|fgh_updt|regress_rls_carol" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_carol" },
    .{ .sql = "SELECT * FROM x1 WHERE f_leak(b) ORDER BY a ASC", .notes = "f_leak => cde\nf_leak => fgh\nf_leak => bcd_updt\nf_leak => def_updt\nf_leak => fgh_updt\nf_leak => fgh_updt", .rows = "2|bcd_updt|regress_rls_bob;3|cde|regress_rls_carol;4|def_updt|regress_rls_carol;6|fgh_updt|regress_rls_bob;7|fgh|regress_rls_carol;8|fgh_updt|regress_rls_carol" },
    .{ .sql = "UPDATE x1 SET b = b || '_updt' WHERE f_leak(b) RETURNING *", .notes = "f_leak => cde\nf_leak => fgh\nf_leak => bcd_updt\nf_leak => def_updt\nf_leak => fgh_updt\nf_leak => fgh_updt", .rows = "3|cde_updt|regress_rls_carol;7|fgh_updt|regress_rls_carol;2|bcd_updt_updt|regress_rls_bob;4|def_updt_updt|regress_rls_carol;6|fgh_updt_updt|regress_rls_bob;8|fgh_updt_updt|regress_rls_carol" },
    .{ .sql = "DELETE FROM x1 WHERE f_leak(b) RETURNING *", .notes = "f_leak => cde_updt\nf_leak => fgh_updt\nf_leak => bcd_updt_updt\nf_leak => def_updt_updt\nf_leak => fgh_updt_updt\nf_leak => fgh_updt_updt", .rows = "3|cde_updt|regress_rls_carol;7|fgh_updt|regress_rls_carol;2|bcd_updt_updt|regress_rls_bob;4|def_updt_updt|regress_rls_carol;6|fgh_updt_updt|regress_rls_bob;8|fgh_updt_updt|regress_rls_carol" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_alice" },
    .{ .sql = "CREATE TABLE y1 (a int, b text)" },
    .{ .sql = "CREATE TABLE y2 (a int, b text)" },
    .{ .sql = "GRANT ALL ON y1, y2 TO regress_rls_bob" },
    .{ .sql = "CREATE POLICY p1 ON y1 FOR ALL USING (a % 2 = 0)" },
    .{ .sql = "CREATE POLICY p2 ON y1 FOR SELECT USING (a > 2)" },
    .{ .sql = "CREATE POLICY p1 ON y1 FOR SELECT USING (a % 2 = 1)", .fails = "policy \"p1\" for table \"y1\" already exists" },
    .{ .sql = "CREATE POLICY p1 ON y2 FOR ALL USING (a % 2 = 0)" },
    .{ .sql = "ALTER TABLE y1 ENABLE ROW LEVEL SECURITY" },
    .{ .sql = "ALTER TABLE y2 ENABLE ROW LEVEL SECURITY" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_alice" },
    .{ .sql = "CREATE VIEW rls_sbv WITH (security_barrier) AS\n    SELECT * FROM y1 WHERE f_leak(b)" },
    .{ .sql = "DROP VIEW rls_sbv" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_bob" },
    .{ .sql = "CREATE VIEW rls_sbv WITH (security_barrier) AS\n    SELECT * FROM y1 WHERE f_leak(b)" },
    .{ .sql = "DROP VIEW rls_sbv" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_alice" },
    .{ .sql = "INSERT INTO y2 (SELECT x, public.fipshash(x::text) FROM generate_series(0,20) x)" },
    .{ .sql = "CREATE POLICY p2 ON y2 USING (a % 3 = 0)" },
    .{ .sql = "CREATE POLICY p3 ON y2 USING (a % 4 = 0)" },
    .{ .sql = "SET SESSION AUTHORIZATION regress_rls_bob" },
    .{ .sql = "SELECT * FROM y2 WHERE f_leak(b)", .notes = "f_leak => 5feceb66ffc86f38d952786c6d696c79\nf_leak => d4735e3a265e16eee03f59718b9b5d03\nf_leak => 4e07408562bedb8b60ce05c1decfe3ad\nf_leak => 4b227777d4dd1fc61c6f884f48641d02\nf_leak => e7f6c011776e8db7cd330b54174fd76f\nf_leak => 2c624232cdd221771294dfbb310aca00\nf_leak => 19581e27de7ced00ff1ce50b2047e7a5\nf_leak => 4a44dc15364204a80fe80e9039455cc1\nf_leak => 6b51d431df5d7f141cbececcf79edf3d\nf_leak => 8527a891e224136950ff32ca212b45bc\nf_leak => e629fa6598d732768f7c726b4b621285\nf_leak => b17ef6d19c7a5b1ee83b907c595526dc\nf_leak => 4ec9599fc203d176a301536c2e091a19\nf_leak => f5ca38f748a1d6eaf726b8a42fb575c3", .rows = "0|5feceb66ffc86f38d952786c6d696c79;2|d4735e3a265e16eee03f59718b9b5d03;3|4e07408562bedb8b60ce05c1decfe3ad;4|4b227777d4dd1fc61c6f884f48641d02;6|e7f6c011776e8db7cd330b54174fd76f;8|2c624232cdd221771294dfbb310aca00;9|19581e27de7ced00ff1ce50b2047e7a5;10|4a44dc15364204a80fe80e9039455cc1;12|6b51d431df5d7f141cbececcf79edf3d;14|8527a891e224136950ff32ca212b45bc;15|e629fa6598d732768f7c726b4b621285;16|b17ef6d19c7a5b1ee83b907c595526dc;18|4ec9599fc203d176a301536c2e091a19;20|f5ca38f748a1d6eaf726b8a42fb575c3" },
    .{ .sql = "SELECT * FROM y2 WHERE f_leak('abc')", .notes = "f_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc\nf_leak => abc", .rows = "0|5feceb66ffc86f38d952786c6d696c79;2|d4735e3a265e16eee03f59718b9b5d03;3|4e07408562bedb8b60ce05c1decfe3ad;4|4b227777d4dd1fc61c6f884f48641d02;6|e7f6c011776e8db7cd330b54174fd76f;8|2c624232cdd221771294dfbb310aca00;9|19581e27de7ced00ff1ce50b2047e7a5;10|4a44dc15364204a80fe80e9039455cc1;12|6b51d431df5d7f141cbececcf79edf3d;14|8527a891e224136950ff32ca212b45bc;15|e629fa6598d732768f7c726b4b621285;16|b17ef6d19c7a5b1ee83b907c595526dc;18|4ec9599fc203d176a301536c2e091a19;20|f5ca38f748a1d6eaf726b8a42fb575c3" },
    .{ .sql = "CREATE TABLE test_qual_pushdown (\n    abc text\n)" },
    .{ .sql = "INSERT INTO test_qual_pushdown VALUES ('abc'),('def')" },
    .{ .sql = "SELECT * FROM y2 JOIN test_qual_pushdown ON (b = abc) WHERE f_leak(abc)", .notes = "f_leak => abc\nf_leak => def", .rows = "" },
    .{ .sql = "SELECT * FROM y2 JOIN test_qual_pushdown ON (b = abc) WHERE f_leak(b)", .notes = "f_leak => 5feceb66ffc86f38d952786c6d696c79\nf_leak => d4735e3a265e16eee03f59718b9b5d03\nf_leak => 4e07408562bedb8b60ce05c1decfe3ad\nf_leak => 4b227777d4dd1fc61c6f884f48641d02\nf_leak => e7f6c011776e8db7cd330b54174fd76f\nf_leak => 2c624232cdd221771294dfbb310aca00\nf_leak => 19581e27de7ced00ff1ce50b2047e7a5\nf_leak => 4a44dc15364204a80fe80e9039455cc1\nf_leak => 6b51d431df5d7f141cbececcf79edf3d\nf_leak => 8527a891e224136950ff32ca212b45bc\nf_leak => e629fa6598d732768f7c726b4b621285\nf_leak => b17ef6d19c7a5b1ee83b907c595526dc\nf_leak => 4ec9599fc203d176a301536c2e091a19\nf_leak => f5ca38f748a1d6eaf726b8a42fb575c3", .rows = "" },
    .{ .sql = "DROP TABLE test_qual_pushdown" },
};

const barrier_views = [_]Case{
    .{ .sql = "CREATE TABLE base_tbl (person text, visibility text)" },
    .{ .sql = "INSERT INTO base_tbl VALUES ('Tom', 'public'),\n                            ('Dick', 'private'),\n                            ('Harry', 'public')" },
    .{ .sql = "CREATE VIEW rw_view1 AS\n  SELECT person FROM base_tbl WHERE visibility = 'public'" },
    .{ .sql = "CREATE FUNCTION snoop(anyelement)\nRETURNS boolean AS\n$$\nBEGIN\n  RAISE NOTICE 'snooped value: %', $1;\n  RETURN true;\nEND;\n$$\nLANGUAGE plpgsql COST 0.000001" },
    .{ .sql = "CREATE OR REPLACE FUNCTION leakproof(anyelement)\nRETURNS boolean AS\n$$\nBEGIN\n  RETURN true;\nEND;\n$$\nLANGUAGE plpgsql STRICT IMMUTABLE LEAKPROOF" },
    .{ .sql = "SELECT * FROM rw_view1 WHERE snoop(person)", .notes = "snooped value: Tom\nsnooped value: Dick\nsnooped value: Harry", .rows = "Tom;Harry" },
    .{ .sql = "UPDATE rw_view1 SET person=person WHERE snoop(person)", .notes = "snooped value: Tom\nsnooped value: Dick\nsnooped value: Harry" },
    .{ .sql = "DELETE FROM rw_view1 WHERE NOT snoop(person)", .notes = "snooped value: Dick\nsnooped value: Tom\nsnooped value: Harry" },
    .{ .sql = "ALTER VIEW rw_view1 SET (security_barrier = true)" },
    .{ .sql = "SELECT * FROM rw_view1 WHERE snoop(person)", .notes = "snooped value: Tom\nsnooped value: Harry", .rows = "Tom;Harry" },
    .{ .sql = "UPDATE rw_view1 SET person=person WHERE snoop(person)", .notes = "snooped value: Tom\nsnooped value: Harry" },
    .{ .sql = "DELETE FROM rw_view1 WHERE NOT snoop(person)", .notes = "snooped value: Tom\nsnooped value: Harry" },
    .{ .sql = "MERGE INTO rw_view1 t\n  USING (VALUES ('Tom'), ('Dick'), ('Harry')) AS v(person) ON t.person = v.person\n  WHEN MATCHED AND snoop(t.person) THEN UPDATE SET person = v.person", .notes = "snooped value: Tom\nsnooped value: Harry" },
    .{ .sql = "CREATE VIEW rw_view2 WITH (security_barrier = true) AS\n  SELECT * FROM rw_view1 WHERE snoop(person)" },
    .{ .sql = "SELECT * FROM rw_view2 WHERE snoop(person)", .notes = "snooped value: Tom\nsnooped value: Tom\nsnooped value: Harry\nsnooped value: Harry", .rows = "Tom;Harry" },
    .{ .sql = "UPDATE rw_view2 SET person=person WHERE snoop(person)", .notes = "snooped value: Tom\nsnooped value: Tom\nsnooped value: Harry\nsnooped value: Harry" },
    .{ .sql = "DELETE FROM rw_view2 WHERE NOT snoop(person)", .notes = "snooped value: Tom\nsnooped value: Tom\nsnooped value: Harry\nsnooped value: Harry" },
    .{ .sql = "MERGE INTO rw_view2 t\n  USING (VALUES ('Tom'), ('Dick'), ('Harry')) AS v(person) ON t.person = v.person\n  WHEN MATCHED AND snoop(t.person) THEN UPDATE SET person = v.person", .notes = "snooped value: Tom\nsnooped value: Tom\nsnooped value: Harry\nsnooped value: Harry" },
    .{ .sql = "DROP TABLE base_tbl CASCADE", .notes = "drop cascades to 2 other objects" },
};

const barrier_family = [_]Case{
    .{ .sql = "CREATE FUNCTION snoop(anyelement)\nRETURNS boolean AS\n$$\nBEGIN\n  RAISE NOTICE 'snooped value: %', $1;\n  RETURN true;\nEND;\n$$\nLANGUAGE plpgsql COST 0.000001" },
    .{ .sql = "CREATE OR REPLACE FUNCTION leakproof(anyelement)\nRETURNS boolean AS\n$$\nBEGIN\n  RETURN true;\nEND;\n$$\nLANGUAGE plpgsql STRICT IMMUTABLE LEAKPROOF" },
    .{ .sql = "CREATE TABLE t1 (a int, b float, c text)" },
    .{ .sql = "CREATE INDEX t1_a_idx ON t1(a)" },
    .{ .sql = "INSERT INTO t1\nSELECT i,i,'t1' FROM generate_series(1,10) g(i)" },
    .{ .sql = "CREATE TABLE t11 (d text) INHERITS (t1)" },
    .{ .sql = "CREATE INDEX t11_a_idx ON t11(a)" },
    .{ .sql = "INSERT INTO t11\nSELECT i,i,'t11','t11d' FROM generate_series(1,10) g(i)" },
    .{ .sql = "CREATE TABLE t12 (e int[]) INHERITS (t1)" },
    .{ .sql = "CREATE INDEX t12_a_idx ON t12(a)" },
    .{ .sql = "INSERT INTO t12\nSELECT i,i,'t12','{1,2}'::int[] FROM generate_series(1,10) g(i)" },
    .{ .sql = "CREATE TABLE t111 () INHERITS (t11, t12)", .notes = "merging multiple inherited definitions of column \"a\"\nmerging multiple inherited definitions of column \"b\"\nmerging multiple inherited definitions of column \"c\"" },
    .{ .sql = "CREATE INDEX t111_a_idx ON t111(a)" },
    .{ .sql = "INSERT INTO t111\nSELECT i,i,'t111','t111d','{1,1,1}'::int[] FROM generate_series(1,10) g(i)" },
    .{ .sql = "CREATE VIEW v1 WITH (security_barrier=true) AS\nSELECT *, (SELECT d FROM t11 WHERE t11.a = t1.a LIMIT 1) AS d\nFROM t1\nWHERE a > 5 AND EXISTS(SELECT 1 FROM t12 WHERE t12.a = t1.a)" },
    .{ .sql = "SELECT * FROM v1 WHERE a=3", .rows = "" },
    .{ .sql = "SELECT * FROM v1 WHERE a=8", .rows = "8|8|t1|t11d;8|8|t11|t11d;8|8|t12|t11d;8|8|t111|t11d" },
    .{ .sql = "UPDATE v1 SET a=100 WHERE snoop(a) AND leakproof(a) AND a < 7 AND a != 6" },
    .{ .sql = "SELECT * FROM v1 WHERE a=100", .rows = "" },
    .{ .sql = "SELECT * FROM t1 WHERE a=100", .rows = "" },
    .{ .sql = "UPDATE v1 SET a=a+1 WHERE snoop(a) AND leakproof(a) AND a = 8", .notes = "snooped value: 8\nsnooped value: 8\nsnooped value: 8\nsnooped value: 8" },
    .{ .sql = "SELECT * FROM v1 WHERE b=8", .rows = "9|8|t111|t11d;9|8|t12|t11d;9|8|t11|t11d;9|8|t1|t11d" },
    .{ .sql = "DELETE FROM v1 WHERE snoop(a) AND leakproof(a)", .notes = "snooped value: 6\nsnooped value: 7\nsnooped value: 9\nsnooped value: 10\nsnooped value: 9\nsnooped value: 6\nsnooped value: 7\nsnooped value: 9\nsnooped value: 10\nsnooped value: 9\nsnooped value: 6\nsnooped value: 7\nsnooped value: 9\nsnooped value: 10\nsnooped value: 9\nsnooped value: 6\nsnooped value: 7\nsnooped value: 9\nsnooped value: 10\nsnooped value: 9" },
    .{ .sql = "TABLE t1", .rows = "1|1|t1;2|2|t1;3|3|t1;4|4|t1;5|5|t1;1|1|t11;2|2|t11;3|3|t11;4|4|t11;5|5|t11;1|1|t12;2|2|t12;3|3|t12;4|4|t12;5|5|t12;1|1|t111;2|2|t111;3|3|t111;4|4|t111;5|5|t111" },
    .{ .sql = "DROP TABLE t1, t11, t12, t111 CASCADE", .notes = "drop cascades to view v1" },
};

const row_triggers = [_]Case{
    .{ .sql = "CREATE TABLE log_table (tstamp timestamp default timeofday()::timestamp)" },
    .{ .sql = "CREATE TABLE main_table (a int unique, b int)" },
    .{ .sql = "INSERT INTO main_table (a,b) VALUES ('5', '10'), ('20', '20'), ('30', '10'), ('50', '35'), ('80', '15')" },
    .{ .sql = "CREATE FUNCTION trigger_func() RETURNS trigger LANGUAGE plpgsql AS '\nBEGIN\n\tRAISE NOTICE ''trigger_func(%) called: action = %, when = %, level = %'', TG_ARGV[0], TG_OP, TG_WHEN, TG_LEVEL;\n\tRETURN NULL;\nEND;'" },
    .{ .sql = "CREATE TRIGGER before_ins_stmt_trig BEFORE INSERT ON main_table\nFOR EACH STATEMENT EXECUTE PROCEDURE trigger_func('before_ins_stmt')" },
    .{ .sql = "CREATE TRIGGER after_ins_stmt_trig AFTER INSERT ON main_table\nFOR EACH STATEMENT EXECUTE PROCEDURE trigger_func('after_ins_stmt')" },
    .{ .sql = "CREATE TRIGGER after_upd_stmt_trig AFTER UPDATE ON main_table\nEXECUTE PROCEDURE trigger_func('after_upd_stmt')" },
    .{ .sql = "INSERT INTO main_table (a, b) VALUES (5, 10) ON CONFLICT (a)\n  DO UPDATE SET b = EXCLUDED.b", .notes = "trigger_func(before_ins_stmt) called: action = INSERT, when = BEFORE, level = STATEMENT\ntrigger_func(after_upd_stmt) called: action = UPDATE, when = AFTER, level = STATEMENT\ntrigger_func(after_ins_stmt) called: action = INSERT, when = AFTER, level = STATEMENT" },
    .{ .sql = "CREATE TRIGGER after_upd_row_trig AFTER UPDATE ON main_table\nFOR EACH ROW EXECUTE PROCEDURE trigger_func('after_upd_row')" },
    .{ .sql = "INSERT INTO main_table DEFAULT VALUES", .notes = "trigger_func(before_ins_stmt) called: action = INSERT, when = BEFORE, level = STATEMENT\ntrigger_func(after_ins_stmt) called: action = INSERT, when = AFTER, level = STATEMENT" },
    .{ .sql = "UPDATE main_table SET a = a + 1 WHERE b < 30", .notes = "trigger_func(after_upd_row) called: action = UPDATE, when = AFTER, level = ROW\ntrigger_func(after_upd_row) called: action = UPDATE, when = AFTER, level = ROW\ntrigger_func(after_upd_row) called: action = UPDATE, when = AFTER, level = ROW\ntrigger_func(after_upd_row) called: action = UPDATE, when = AFTER, level = ROW\ntrigger_func(after_upd_stmt) called: action = UPDATE, when = AFTER, level = STATEMENT" },
    .{ .sql = "UPDATE main_table SET a = a + 2 WHERE b > 100", .notes = "trigger_func(after_upd_stmt) called: action = UPDATE, when = AFTER, level = STATEMENT" },
    .{ .sql = "ALTER TABLE main_table DROP CONSTRAINT main_table_a_key" },
    .{ .sql = "INSERT INTO main_table (a, b) VALUES ('30', '40'), ('50', '60')", .notes = "trigger_func(before_ins_stmt) called: action = INSERT, when = BEFORE, level = STATEMENT\ntrigger_func(after_ins_stmt) called: action = INSERT, when = AFTER, level = STATEMENT" },
    .{ .sql = "SELECT * FROM main_table ORDER BY a, b", .rows = "6|10;21|20;30|40;31|10;50|35;50|60;81|15;|" },
    .{ .sql = "CREATE TRIGGER modified_a BEFORE UPDATE OF a ON main_table\nFOR EACH ROW WHEN (OLD.a <> NEW.a) EXECUTE PROCEDURE trigger_func('modified_a')" },
    .{ .sql = "CREATE TRIGGER modified_any BEFORE UPDATE OF a ON main_table\nFOR EACH ROW WHEN (OLD.* IS DISTINCT FROM NEW.*) EXECUTE PROCEDURE trigger_func('modified_any')" },
    .{ .sql = "CREATE TRIGGER insert_a AFTER INSERT ON main_table\nFOR EACH ROW WHEN (NEW.a = 123) EXECUTE PROCEDURE trigger_func('insert_a')" },
    .{ .sql = "CREATE TRIGGER delete_a AFTER DELETE ON main_table\nFOR EACH ROW WHEN (OLD.a = 123) EXECUTE PROCEDURE trigger_func('delete_a')" },
    .{ .sql = "CREATE TRIGGER insert_when BEFORE INSERT ON main_table\nFOR EACH STATEMENT WHEN (true) EXECUTE PROCEDURE trigger_func('insert_when')" },
    .{ .sql = "CREATE TRIGGER delete_when AFTER DELETE ON main_table\nFOR EACH STATEMENT WHEN (true) EXECUTE PROCEDURE trigger_func('delete_when')" },
    .{ .sql = "INSERT INTO main_table (a) VALUES (123), (456)", .notes = "trigger_func(before_ins_stmt) called: action = INSERT, when = BEFORE, level = STATEMENT\ntrigger_func(insert_when) called: action = INSERT, when = BEFORE, level = STATEMENT\ntrigger_func(insert_a) called: action = INSERT, when = AFTER, level = ROW\ntrigger_func(after_ins_stmt) called: action = INSERT, when = AFTER, level = STATEMENT" },
    .{ .sql = "INSERT INTO main_table  VALUES ('123', '999'), ('456', '999')", .notes = "trigger_func(before_ins_stmt) called: action = INSERT, when = BEFORE, level = STATEMENT\ntrigger_func(insert_when) called: action = INSERT, when = BEFORE, level = STATEMENT\ntrigger_func(insert_a) called: action = INSERT, when = AFTER, level = ROW\ntrigger_func(after_ins_stmt) called: action = INSERT, when = AFTER, level = STATEMENT" },
    .{ .sql = "DELETE FROM main_table WHERE a IN (123, 456)", .notes = "trigger_func(delete_a) called: action = DELETE, when = AFTER, level = ROW\ntrigger_func(delete_a) called: action = DELETE, when = AFTER, level = ROW\ntrigger_func(delete_when) called: action = DELETE, when = AFTER, level = STATEMENT" },
    .{ .sql = "UPDATE main_table SET a = 50, b = 60", .notes = "trigger_func(modified_any) called: action = UPDATE, when = BEFORE, level = ROW\ntrigger_func(modified_any) called: action = UPDATE, when = BEFORE, level = ROW\ntrigger_func(modified_a) called: action = UPDATE, when = BEFORE, level = ROW\ntrigger_func(modified_a) called: action = UPDATE, when = BEFORE, level = ROW\ntrigger_func(modified_a) called: action = UPDATE, when = BEFORE, level = ROW\ntrigger_func(modified_a) called: action = UPDATE, when = BEFORE, level = ROW\ntrigger_func(modified_a) called: action = UPDATE, when = BEFORE, level = ROW\ntrigger_func(after_upd_row) called: action = UPDATE, when = AFTER, level = ROW\ntrigger_func(after_upd_stmt) called: action = UPDATE, when = AFTER, level = STATEMENT" },
    .{ .sql = "SELECT * FROM main_table ORDER BY a, b", .rows = "6|10;21|20;30|40;31|10;50|35;50|60;81|15;|" },
};

const self_change = [_]Case{
    .{ .sql = "create temp table self_ref_trigger (\n    id int primary key,\n    parent int references self_ref_trigger,\n    data text,\n    nchildren int not null default 0\n)" },
    .{ .sql = "create function self_ref_trigger_ins_func()\n  returns trigger language plpgsql as\n$$\nbegin\n  if new.parent is not null then\n    update self_ref_trigger set nchildren = nchildren + 1\n      where id = new.parent;\n  end if;\n  return new;\nend;\n$$" },
    .{ .sql = "create trigger self_ref_trigger_ins_trig before insert on self_ref_trigger\n  for each row execute procedure self_ref_trigger_ins_func()" },
    .{ .sql = "create function self_ref_trigger_del_func()\n  returns trigger language plpgsql as\n$$\nbegin\n  if old.parent is not null then\n    update self_ref_trigger set nchildren = nchildren - 1\n      where id = old.parent;\n  end if;\n  return old;\nend;\n$$" },
    .{ .sql = "create trigger self_ref_trigger_del_trig before delete on self_ref_trigger\n  for each row execute procedure self_ref_trigger_del_func()" },
    .{ .sql = "insert into self_ref_trigger values (1, null, 'root')" },
    .{ .sql = "insert into self_ref_trigger values (2, 1, 'root child A')" },
    .{ .sql = "insert into self_ref_trigger values (3, 1, 'root child B')" },
    .{ .sql = "insert into self_ref_trigger values (4, 2, 'grandchild 1')" },
    .{ .sql = "insert into self_ref_trigger values (5, 3, 'grandchild 2')" },
    .{ .sql = "update self_ref_trigger set data = 'root!' where id = 1" },
    .{ .sql = "select * from self_ref_trigger", .rows = "2|1|root child A|1;4|2|grandchild 1|0;3|1|root child B|1;5|3|grandchild 2|0;1||root!|2" },
    .{ .sql = "delete from self_ref_trigger", .fails = "tuple to be updated was already modified by an operation triggered by the current command" },
    .{ .sql = "select * from self_ref_trigger", .rows = "2|1|root child A|1;4|2|grandchild 1|0;3|1|root child B|1;5|3|grandchild 2|0;1||root!|2" },
    .{ .sql = "drop table self_ref_trigger" },
    .{ .sql = "drop function self_ref_trigger_ins_func()" },
    .{ .sql = "drop function self_ref_trigger_del_func()" },
};

const unread_with = [_]Case{
    .{ .sql = "create table parted_stmt_trig (a int) partition by list (a)" },
    .{ .sql = "create table parted_stmt_trig1 partition of parted_stmt_trig for values in (1)" },
    .{ .sql = "create table parted_stmt_trig2 partition of parted_stmt_trig for values in (2)" },
    .{ .sql = "create table parted2_stmt_trig (a int) partition by list (a)" },
    .{ .sql = "create table parted2_stmt_trig1 partition of parted2_stmt_trig for values in (1)" },
    .{ .sql = "create table parted2_stmt_trig2 partition of parted2_stmt_trig for values in (2)" },
    .{ .sql = "create or replace function trigger_notice() returns trigger as $$\n  begin\n    raise notice 'trigger % on % % % for %', TG_NAME, TG_TABLE_NAME, TG_WHEN, TG_OP, TG_LEVEL;\n    if TG_LEVEL = 'ROW' then\n       return NEW;\n    end if;\n    return null;\n  end;\n  $$ language plpgsql" },
    .{ .sql = "create trigger trig_ins_before before insert on parted_stmt_trig\n  for each statement execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_ins_after after insert on parted_stmt_trig\n  for each statement execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_upd_before before update on parted_stmt_trig\n  for each statement execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_upd_after after update on parted_stmt_trig\n  for each statement execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_del_before before delete on parted_stmt_trig\n  for each statement execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_del_after after delete on parted_stmt_trig\n  for each statement execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_ins_after_parent after insert on parted_stmt_trig\n  for each row execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_upd_after_parent after update on parted_stmt_trig\n  for each row execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_del_after_parent after delete on parted_stmt_trig\n  for each row execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_ins_before_child before insert on parted_stmt_trig1\n  for each row execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_ins_after_child after insert on parted_stmt_trig1\n  for each row execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_upd_before_child before update on parted_stmt_trig1\n  for each row execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_upd_after_child after update on parted_stmt_trig1\n  for each row execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_del_before_child before delete on parted_stmt_trig1\n  for each row execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_del_after_child after delete on parted_stmt_trig1\n  for each row execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_ins_before_3 before insert on parted2_stmt_trig\n  for each statement execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_ins_after_3 after insert on parted2_stmt_trig\n  for each statement execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_upd_before_3 before update on parted2_stmt_trig\n  for each statement execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_upd_after_3 after update on parted2_stmt_trig\n  for each statement execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_del_before_3 before delete on parted2_stmt_trig\n  for each statement execute procedure trigger_notice()" },
    .{ .sql = "create trigger trig_del_after_3 after delete on parted2_stmt_trig\n  for each statement execute procedure trigger_notice()" },
    .{ .sql = "with ins (a) as (\n  insert into parted2_stmt_trig values (1), (2) returning a\n) insert into parted_stmt_trig select a from ins returning tableoid::regclass::text, a", .notes = "trigger trig_ins_before on parted_stmt_trig BEFORE INSERT for STATEMENT\ntrigger trig_ins_before_3 on parted2_stmt_trig BEFORE INSERT for STATEMENT\ntrigger trig_ins_before_child on parted_stmt_trig1 BEFORE INSERT for ROW\ntrigger trig_ins_after_child on parted_stmt_trig1 AFTER INSERT for ROW\ntrigger trig_ins_after_parent on parted_stmt_trig1 AFTER INSERT for ROW\ntrigger trig_ins_after_parent on parted_stmt_trig2 AFTER INSERT for ROW\ntrigger trig_ins_after_3 on parted2_stmt_trig AFTER INSERT for STATEMENT\ntrigger trig_ins_after on parted_stmt_trig AFTER INSERT for STATEMENT", .rows = "parted_stmt_trig1|1;parted_stmt_trig2|2" },
    .{ .sql = "with upd as (\n  update parted2_stmt_trig set a = a\n) update parted_stmt_trig  set a = a", .notes = "trigger trig_upd_before on parted_stmt_trig BEFORE UPDATE for STATEMENT\ntrigger trig_upd_before_child on parted_stmt_trig1 BEFORE UPDATE for ROW\ntrigger trig_upd_before_3 on parted2_stmt_trig BEFORE UPDATE for STATEMENT\ntrigger trig_upd_after_child on parted_stmt_trig1 AFTER UPDATE for ROW\ntrigger trig_upd_after_parent on parted_stmt_trig1 AFTER UPDATE for ROW\ntrigger trig_upd_after_parent on parted_stmt_trig2 AFTER UPDATE for ROW\ntrigger trig_upd_after on parted_stmt_trig AFTER UPDATE for STATEMENT\ntrigger trig_upd_after_3 on parted2_stmt_trig AFTER UPDATE for STATEMENT" },
    .{ .sql = "delete from parted_stmt_trig", .notes = "trigger trig_del_before on parted_stmt_trig BEFORE DELETE for STATEMENT\ntrigger trig_del_before_child on parted_stmt_trig1 BEFORE DELETE for ROW\ntrigger trig_del_after_parent on parted_stmt_trig2 AFTER DELETE for ROW\ntrigger trig_del_after on parted_stmt_trig AFTER DELETE for STATEMENT" },
    .{ .sql = "INSERT INTO parted_stmt_trig (a) VALUES ('1'), ('2')", .notes = "trigger trig_ins_before on parted_stmt_trig BEFORE INSERT for STATEMENT\ntrigger trig_ins_before_child on parted_stmt_trig1 BEFORE INSERT for ROW\ntrigger trig_ins_after_child on parted_stmt_trig1 AFTER INSERT for ROW\ntrigger trig_ins_after_parent on parted_stmt_trig1 AFTER INSERT for ROW\ntrigger trig_ins_after_parent on parted_stmt_trig2 AFTER INSERT for ROW\ntrigger trig_ins_after on parted_stmt_trig AFTER INSERT for STATEMENT" },
};

const self_cascade = [_]Case{
    .{ .sql = "CREATE FUNCTION trigger_func() RETURNS trigger LANGUAGE plpgsql AS '\nBEGIN\n\tRAISE NOTICE ''trigger_func(%) called: action = %, when = %, level = %'', TG_ARGV[0], TG_OP, TG_WHEN, TG_LEVEL;\n\tRETURN NULL;\nEND;'" },
    .{ .sql = "create or replace function dump_delete() returns trigger language plpgsql as\n$$\n  begin\n    raise notice 'trigger = %, old table = %',\n                 TG_NAME,\n                 (select string_agg(old_table::text, ', ' order by a) from old_table);\n    return null;\n  end;\n$$" },
    .{ .sql = "create table self_ref (a int primary key,\n                       b int references self_ref(a) on delete cascade)" },
    .{ .sql = "create trigger self_ref_before_trig\n  before delete on self_ref\n  for each statement execute procedure trigger_func('self_ref')" },
    .{ .sql = "create trigger self_ref_r_trig\n  after delete on self_ref referencing old table as old_table\n  for each row execute procedure dump_delete()" },
    .{ .sql = "create trigger self_ref_s_trig\n  after delete on self_ref referencing old table as old_table\n  for each statement execute procedure dump_delete()" },
    .{ .sql = "insert into self_ref values (1, null), (2, 1), (3, 2)" },
    .{ .sql = "delete from self_ref where a = 1", .notes = "trigger_func(self_ref) called: action = DELETE, when = BEFORE, level = STATEMENT\ntrigger = self_ref_r_trig, old table = (1,), (2,1)\ntrigger_func(self_ref) called: action = DELETE, when = BEFORE, level = STATEMENT\ntrigger = self_ref_r_trig, old table = (1,), (2,1)\ntrigger = self_ref_s_trig, old table = (1,), (2,1)\ntrigger = self_ref_r_trig, old table = (3,2)\ntrigger = self_ref_s_trig, old table = (3,2)" },
    .{ .sql = "drop trigger self_ref_r_trig on self_ref" },
    .{ .sql = "insert into self_ref values (1, null), (2, 1), (3, 2), (4, 3)" },
    .{ .sql = "delete from self_ref where a = 1", .notes = "trigger_func(self_ref) called: action = DELETE, when = BEFORE, level = STATEMENT\ntrigger = self_ref_s_trig, old table = (1,), (2,1), (3,2), (4,3)" },
    .{ .sql = "drop table self_ref" },
};

const select_quals = [_]Case{
    .{ .sql = "create table tenk1 (unique1 int, ten int)" },
    .{ .sql = "insert into tenk1 values (2, 2), (1, 1), (0, 0)" },
    .{ .sql = "create function tattle(x int, y int) returns bool\nvolatile language plpgsql as $$\nbegin\n  raise notice 'x = %, y = %', x, y;\n  return x > y;\nend$$" },
    .{ .sql = "select * from\n  (select 9 as x, unnest(array[1,2,3,11,12,13]) as u) ss\n  where tattle(x, 8)", .notes = "x = 9, y = 8\nx = 9, y = 8\nx = 9, y = 8\nx = 9, y = 8\nx = 9, y = 8\nx = 9, y = 8", .rows = "9|1;9|2;9|3;9|11;9|12;9|13" },
    .{ .sql = "alter function tattle(x int, y int) stable" },
    .{ .sql = "select * from\n  (select 9 as x, unnest(array[1,2,3,11,12,13]) as u) ss\n  where tattle(x, 8)", .notes = "x = 9, y = 8", .rows = "9|1;9|2;9|3;9|11;9|12;9|13" },
    .{ .sql = "select * from\n  (select 9 as x, unnest(array[1,2,3,11,12,13]) as u) ss\n  where tattle(x, u)", .notes = "x = 9, y = 1\nx = 9, y = 2\nx = 9, y = 3\nx = 9, y = 11\nx = 9, y = 12\nx = 9, y = 13", .rows = "9|1;9|2;9|3" },
    .{ .sql = "alter function tattle(x int, y int) volatile" },
    .{ .sql = "select * from\n  (select tattle(3, ten) as v, count(*) from tenk1 where unique1 < 3 group by 1) ss\n  where ss.v", .notes = "x = 3, y = 2\nx = 3, y = 1\nx = 3, y = 0", .rows = "t|3" },
    .{ .sql = "alter function tattle(x int, y int) stable" },
    .{ .sql = "select * from\n  (select tattle(3, ten) as v, count(*) from tenk1 where unique1 < 3 group by 1) ss\n  where ss.v", .notes = "x = 3, y = 2\nx = 3, y = 2\nx = 3, y = 1\nx = 3, y = 1\nx = 3, y = 0\nx = 3, y = 0", .rows = "t|3" },
    .{ .sql = "drop function tattle(x int, y int)" },
    .{ .sql = "create table sq_limit (pk int primary key, c1 int, c2 int)" },
    .{ .sql = "insert into sq_limit values\n    (1, 1, 1),\n    (2, 2, 2),\n    (3, 3, 3),\n    (4, 4, 4),\n    (5, 1, 1),\n    (6, 2, 2),\n    (7, 3, 3),\n    (8, 4, 4)" },
    .{ .sql = "create function explain_sq_limit() returns setof text language plpgsql as\n$$\ndeclare ln text;\nbegin\n    for ln in\n        explain (analyze, summary off, timing off, costs off, buffers off)\n        select * from (select pk,c2 from sq_limit order by c1,pk) as x limit 3\n    loop\n        ln := regexp_replace(ln, 'Memory: \\S*',  'Memory: xxx');\n        return next ln;\n    end loop;\nend;\n$$" },
    .{ .sql = "select * from explain_sq_limit()" },
    .{ .sql = "select * from (select pk,c2 from sq_limit order by c1,pk) as x limit 3", .rows = "1|1;5|1;2|2" },
    .{ .sql = "drop function explain_sq_limit()" },
    .{ .sql = "drop table sq_limit" },
};

const shared_states = [_]Case{
    .{ .sql = "create type avg_state as (total bigint, count bigint)" },
    .{ .sql = "create or replace function avg_transfn(state avg_state, n int) returns avg_state as\n$$\ndeclare new_state avg_state;\nbegin\n\traise notice 'avg_transfn called with %', n;\n\tif state is null then\n\t\tif n is not null then\n\t\t\tnew_state.total := n;\n\t\t\tnew_state.count := 1;\n\t\t\treturn new_state;\n\t\tend if;\n\t\treturn null;\n\telsif n is not null then\n\t\tstate.total := state.total + n;\n\t\tstate.count := state.count + 1;\n\t\treturn state;\n\tend if;\n\n\treturn null;\nend\n$$ language plpgsql" },
    .{ .sql = "create function avg_finalfn(state avg_state) returns int4 as\n$$\nbegin\n\tif state is null then\n\t\treturn NULL;\n\telse\n\t\treturn state.total / state.count;\n\tend if;\nend\n$$ language plpgsql" },
    .{ .sql = "create function sum_finalfn(state avg_state) returns int4 as\n$$\nbegin\n\tif state is null then\n\t\treturn NULL;\n\telse\n\t\treturn state.total;\n\tend if;\nend\n$$ language plpgsql" },
    .{ .sql = "create aggregate my_avg(int4)\n(\n   stype = avg_state,\n   sfunc = avg_transfn,\n   finalfunc = avg_finalfn\n)" },
    .{ .sql = "create aggregate my_sum(int4)\n(\n   stype = avg_state,\n   sfunc = avg_transfn,\n   finalfunc = sum_finalfn\n)" },
    .{ .sql = "select my_avg(one),my_avg(one) from (values(1),(3)) t(one)", .notes = "avg_transfn called with 1\navg_transfn called with 3", .rows = "2|2" },
    .{ .sql = "select my_avg(one),my_sum(one) from (values(1),(3)) t(one)", .notes = "avg_transfn called with 1\navg_transfn called with 3", .rows = "2|4" },
    .{ .sql = "select my_avg(distinct one),my_sum(distinct one) from (values(1),(3),(1)) t(one)", .notes = "avg_transfn called with 1\navg_transfn called with 3", .rows = "2|4" },
    .{ .sql = "select my_avg(one) filter (where one > 1),my_sum(one) from (values(1),(3)) t(one)", .notes = "avg_transfn called with 1\navg_transfn called with 3\navg_transfn called with 3", .rows = "3|4" },
    .{ .sql = "select my_avg(one),my_sum(two) from (values(1,2),(3,4)) t(one,two)", .notes = "avg_transfn called with 1\navg_transfn called with 2\navg_transfn called with 3\navg_transfn called with 4", .rows = "2|6" },
    .{ .sql = "create aggregate my_sum_init(int4)\n(\n   stype = avg_state,\n   sfunc = avg_transfn,\n   finalfunc = sum_finalfn,\n   initcond = '(10,0)'\n)" },
    .{ .sql = "create aggregate my_avg_init(int4)\n(\n   stype = avg_state,\n   sfunc = avg_transfn,\n   finalfunc = avg_finalfn,\n   initcond = '(10,0)'\n)" },
    .{ .sql = "create aggregate my_avg_init2(int4)\n(\n   stype = avg_state,\n   sfunc = avg_transfn,\n   finalfunc = avg_finalfn,\n   initcond = '(4,0)'\n)" },
    .{ .sql = "select my_sum_init(one),my_avg_init(one) from (values(1),(3)) t(one)", .notes = "avg_transfn called with 1\navg_transfn called with 3", .rows = "14|7" },
    .{ .sql = "select my_sum_init(one),my_avg_init2(one) from (values(1),(3)) t(one)", .notes = "avg_transfn called with 1\navg_transfn called with 1\navg_transfn called with 3\navg_transfn called with 3", .rows = "14|4" },
};

const shared_plain = [_]Case{
    .{ .sql = "create or replace function sum_transfn(state int4, n int4) returns int4 as\n$$\ndeclare new_state int4;\nbegin\n\traise notice 'sum_transfn called with %', n;\n\tif state is null then\n\t\tif n is not null then\n\t\t\tnew_state := n;\n\t\t\treturn new_state;\n\t\tend if;\n\t\treturn null;\n\telsif n is not null then\n\t\tstate := state + n;\n\t\treturn state;\n\tend if;\n\n\treturn null;\nend\n$$ language plpgsql" },
    .{ .sql = "create function halfsum_finalfn(state int4) returns int4 as\n$$\nbegin\n\tif state is null then\n\t\treturn NULL;\n\telse\n\t\treturn state / 2;\n\tend if;\nend\n$$ language plpgsql" },
    .{ .sql = "create aggregate my_sum(int4)\n(\n   stype = int4,\n   sfunc = sum_transfn\n)" },
    .{ .sql = "create aggregate my_half_sum(int4)\n(\n   stype = int4,\n   sfunc = sum_transfn,\n   finalfunc = halfsum_finalfn\n)" },
    .{ .sql = "select my_sum(one),my_half_sum(one) from (values(1),(2),(3),(4)) t(one)", .notes = "sum_transfn called with 1\nsum_transfn called with 2\nsum_transfn called with 3\nsum_transfn called with 4", .rows = "10|5" },
};

var assertions: usize = 0;
var failures: usize = 0;
var db: DB = .{};
var result: DB.Result = .{};
var values: [DB.Result.value_bytes]u8 = undefined;
var text: [32768]u8 = undefined;
var notices: [8192]u8 = undefined;
var noticed: usize = 0;

fn noticeSink(_: ?*anyopaque, _: []const u8, message: []const u8) void {
    if (noticed != 0) {
        notices[noticed] = '\n';
        noticed += 1;
    }
    @memcpy(notices[noticed..][0..message.len], message);
    noticed += message.len;
}

fn noShow(_: ?*anyopaque, _: []const u8, _: []u8) ?usize {
    return null;
}

fn noSet(_: ?*anyopaque, _: []const u8, _: []const u8, _: bool, _: bool) sql.Error!bool {
    return false;
}

fn render() ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [DB.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| {
        if (row != 0) {
            text[at] = ';';
            at += 1;
        }
        for (0..result.column_count) |column| {
            if (column != 0) {
                text[at] = '|';
                at += 1;
            }
            const cell = &result.row(row)[column];
            if (cell.* == .null_value) continue;
            const shown = try DB.Io.format(cell, false, DB.Result.default_session, &cell_buffer);
            @memcpy(text[at..][0..shown.len], shown);
            at += shown.len;
        }
    }
    return text[0..at];
}

fn same(name: []const u8, source: []const u8, got: []const u8, wanted: []const u8) void {
    assertions += 1;
    if (std.mem.eql(u8, got, wanted)) return;
    failures += 1;
    std.debug.print("---- {s}: {s}\n  got:\n{s}\n  want:\n{s}\n", .{ name, source, got, wanted });
}

/// The same rows; without an ORDER BY in any order (rows updated in place
/// keep their place).
fn sameRows(name: []const u8, source: []const u8, got: []const u8, wanted: []const u8) void {
    if (std.mem.indexOf(u8, source, "order by") != null or std.mem.indexOf(u8, source, "ORDER BY") != null) return same(name, source, got, wanted);
    var used: [128]bool = @splat(false);
    var rows = std.mem.splitScalar(u8, got, ';');
    const equal = next: while (rows.next()) |row| {
        var others = std.mem.splitScalar(u8, wanted, ';');
        var at: usize = 0;
        while (others.next()) |other| : (at += 1) if (!used[at] and std.mem.eql(u8, row, other)) {
            used[at] = true;
            continue :next;
        };
        break false;
    } else std.mem.count(u8, got, ";") == std.mem.count(u8, wanted, ";");
    if (equal) assertions += 1 else same(name, source, got, wanted);
}

fn section(name: []const u8, cases: []const Case) !void {
    DB.initInPlace(&db);
    db.settings_provider = .{ .context = null, .show = noShow, .set = noSet, .notice = noticeSink };
    for (cases) |*case| {
        noticed = 0;
        result = .{};
        result.bindValueMemory(&values);
        const failed = if (db.execute(case.sql, &result)) |_| false else |err| failed: {
            if (case.fails) |wanted| same(name, case.sql, db.messages.text(.message), wanted) else std.debug.print("---- {s}: {s}: {s} {s}\n", .{ name, case.sql, @errorName(err), db.messages.text(.message) });
            break :failed true;
        };
        assertions += 1;
        if (failed != (case.fails != null)) failures += 1;
        same(name, case.sql, notices[0..noticed], case.notes);
        if (!failed) if (case.rows) |wanted| sameRows(name, case.sql, try render(), wanted);
    }
}

pub fn main() !void {
    try section("select_views", &select_views);
    try section("row_security_update", &row_security_update);
    try section("row_security_view", &row_security_view);
    try section("barrier_views", &barrier_views);
    try section("barrier_family", &barrier_family);
    try section("row_triggers", &row_triggers);
    try section("self_change", &self_change);
    try section("unread_with", &unread_with);
    try section("self_cascade", &self_cascade);
    try section("select_quals", &select_quals);
    try section("shared_states", &shared_states);
    try section("shared_plain", &shared_plain);
    std.debug.print("call order: {d} assertions, {d} failures\n", .{ assertions, failures });
    if (failures != 0) return error.CallOrderContractFailed;
}
