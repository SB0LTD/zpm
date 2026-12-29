//! MySQL dialect contracts (docs/SQL_MYSQL_DIALECT.md): MySQL statements
//! translated and run through a Store connection. What is expected is what
//! MySQL 8 answers with its default sql_mode; tools/test_mysql_dialect.py
//! in the RamSQL repository compares the same areas with a real server.
//! The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");
const db_store = @import("db_store");

const Raw = sql.Database(.{ .mysql_dialect = true, .tables = 40, .columns = 24, .rows_per_table = 64, .result_rows = 128, .work_rows = 512, .name_bytes = 63, .text_bytes = 1024, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 6, .schemas = 8, .sequences = 24, .expr_nodes = 16384, .relations = 16, .subqueries = 96, .ctes = 8, .expr_depth = 64, .routines = 8, .triggers = 8, .rules = 4, .catalog_objects = 160, .object_text_bytes = 1024, .savepoints = 8, .projection_columns = 48 });
const Store = db_store.Store(Raw);
const Connection = Store.Connection;
const Result = Raw.Result;

var assertions: usize = 0;
var store: Store = .{};
var workspace: Store.MysqlWorkspace = undefined;
var sessions: [3]Store.MysqlSessionSlot = @splat(.{});
var first: Connection = undefined;
var second: Connection = undefined;
var values: [Result.value_bytes]u8 = undefined;
var result: Result = .{};
var rendered: [32768]u8 = undefined;

/// Statements whose answers differ. All are reported before the suite fails,
/// so one run shows every difference.
var differing: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (ok) return;
    std.debug.print("mysql-dialect contract: assertion {d} differs\n", .{assertions});
    differing += 1;
}

fn clock() ?i64 {
    // 2026-12-28 10:20:30.123456 in PostgreSQL's epoch.
    return 851768430123456;
}

fn fill(out: []u8) bool {
    for (out, 0..) |*byte, index| byte.* = @truncate(index *% 37 +% 11);
    return true;
}

fn runOn(conn: *Connection, source: []const u8) !void {
    result.bindValueMemory(&values);
    conn.execute(source, &result) catch |err| {
        const message = if (conn.errorReport(err)) |report| report.text(.message) else "";
        std.debug.print("{s}\n  {s}: {s}\n", .{ source, @errorName(err), message });
        return err;
    };
}

/// A statement that has to work; what it leads to is seen by the next ones.
fn run(source: []const u8) !void {
    assertions += 1;
    runOn(&first, source) catch {
        differing += 1;
        result.row_count = 0;
        result.column_count = 0;
    };
}

/// A part whose connection cannot go on is one difference of the report.
fn part(name: []const u8, body: *const fn () anyerror!void) void {
    body() catch |err| {
        std.debug.print("mysql-dialect contract: {s} stopped: {s}\n", .{ name, @errorName(err) });
        differing += 1;
    };
}

/// Rows as `a|b;c|d`.
fn render() ![]const u8 {
    var at: usize = 0;
    var buffer: [Raw.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| {
        if (row != 0) {
            rendered[at] = ';';
            at += 1;
        }
        for (0..result.column_count) |column| {
            if (column != 0) {
                rendered[at] = '|';
                at += 1;
            }
            const cell = &result.row(row)[column];
            // (bytes as they are, as a MySQL client gets them)
            const text = if (cell.* == .null_value) "NULL" else if (cell.* == .bytea) cell.bytea.slice() else try Raw.Io.format(cell, false, Result.default_session, &buffer);
            @memcpy(rendered[at..][0..text.len], text);
            at += text.len;
        }
    }
    return rendered[0..at];
}

fn expectOn(conn: *Connection, source: []const u8, wanted: []const u8) !void {
    runOn(conn, source) catch {
        assertions += 1;
        differing += 1;
        return;
    };
    const got = try render();
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

fn expect(source: []const u8, wanted: []const u8) !void {
    return expectOn(&first, source, wanted);
}

fn fails(source: []const u8, wanted: anyerror) !void {
    result.bindValueMemory(&values);
    if (first.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        try check(false);
    } else |err| {
        if (err != wanted) {
            const message = if (first.errorReport(err)) |report| report.text(.message) else "";
            std.debug.print("{s}: {s} ({s}), wanted {s}\n", .{ source, @errorName(err), message, @errorName(wanted) });
        }
        try check(err == wanted);
    }
}

/// Affected rows of a statement.
fn affects(source: []const u8, count: usize) !void {
    try run(source);
    if (result.affected_rows != count) std.debug.print("{s}\n  affected {d}, want {d}\n", .{ source, result.affected_rows, count });
    try check(result.affected_rows == count);
}

fn all(pairs: []const [2][]const u8) !void {
    for (pairs) |pair| try expect(pair[0], pair[1]);
}

fn lexing() !void {
    try all(&.{
        .{ "SELECT 'it''s', \"dq\", 'a\\'b', 'tab\\tx'", "it's|dq|a'b|tab\tx" },
        .{ "SELECT 1 # comment\n + 1", "2" },
        .{ "SELECT 1 -- comment\n + 2", "3" },
        .{ "SELECT /* c */ 1 /*!40101 + 3 */", "4" },
        .{ "SELECT _utf8mb4'x', N'y'", "x|y" },
        .{ "SELECT HEX(x'4d7953'), HEX(0x4D79), b'101' + 0", "4D7953|4D79|5" },
        .{ "SELECT 'a' 'b'", "ab" },
        .{ "SELECT @x := 5", "5" },
        .{ "SELECT @x + 1, @missing", "6|NULL" },
        .{ "SELECT @@autocommit, @@sql_mode LIKE '%STRICT%'", "1|1" },
    });
    try fails("SELECT FROM WHERE", error.Syntax);
    try fails("SELECT @@no_such_variable", error.UndefinedSetting);
}

fn expressions() !void {
    try all(&.{
        .{ "SELECT 1/2, 7 DIV 2, 7 MOD 3, 7 % 3", "0.5000|3|1|1" },
        .{ "SELECT 1/0, 1 DIV 0, 5 MOD 0", "NULL|NULL|NULL" },
        .{ "SELECT NULL <=> NULL, 1 <=> NULL, 1 <=> 1", "1|0|1" },
        .{ "SELECT 1 || 0, 1 && 0, !1, 1 XOR 1, 1 XOR 0", "1|0|0|0|1" },
        .{ "SELECT '10' + 5, '3abc' + 1, 'abc' = 'ABC'", "15|4|1" },
        .{ "SELECT 'abc' = BINARY 'ABC', 'a' < 'B'", "0|1" },
        .{ "SELECT '10' = 10, '2' > '10', 2 > 10", "1|1|0" },
        .{ "SELECT 'abc' REGEXP '^A', 'abc' NOT REGEXP 'z', 'abc' RLIKE 'b.'", "1|1|1" },
        .{ "SELECT 'abc' LIKE 'AB%', 'a_c' LIKE 'a\\_c'", "1|1" },
        .{ "SELECT 6 & 3, 6 | 3, 6 ^ 3, 1 << 4, 256 >> 4", "2|7|5|16|16" },
        .{ "SELECT TRUE, FALSE, NOT 0, IF(0, 'a', 'b')", "1|0|1|b" },
        .{ "SELECT IFNULL(NULL, 'x'), NULLIF(1, 1), COALESCE(NULL, 2)", "x|NULL|2" },
        .{ "SELECT 5 BETWEEN 1 AND 9, 3 IN (1, 2, 3), 'B' IN ('a', 'b')", "1|1|1" },
        .{ "SELECT GREATEST(1, 5, 3), LEAST(4, 2, 8), INTERVAL(5, 1, 3, 9)", "5|2|2" },
        .{ "SELECT CASE 2 WHEN 1 THEN 'a' WHEN 2 THEN 'b' END", "b" },
    });
}

fn functions() !void {
    try all(&.{
        .{ "SELECT CONCAT('a', 1, 'b'), CONCAT('a', NULL), CONCAT_WS('-', 'a', NULL, 'b')", "a1b|NULL|a-b" },
        .{ "SELECT SUBSTRING_INDEX('www.example.com', '.', 2), SUBSTRING_INDEX('www.example.com', '.', -2)", "www.example|example.com" },
        .{ "SELECT FIND_IN_SET('b', 'a,b,c'), FIELD('c', 'a', 'b', 'c'), ELT(2, 'x', 'y')", "2|3|y" },
        .{ "SELECT LPAD('7', 3, '0'), RPAD('ab', 4, '-'), LPAD('abcd', 2, 'x')", "007|ab--|ab" },
        .{ "SELECT HEX('MySQL'), UNHEX('4D79'), HEX(255)", "4D7953514C|My|FF" },
        .{ "SELECT MD5('a'), SHA1('a')", "0cc175b9c0f1b6a831c399e269772661|86f7e437faa5a7fce15d1ddcb9eaeaea377667b8" },
        .{ "SELECT SHA2('a', 256)", "ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb" },
        .{ "SELECT LENGTH('h\xc3\xa9'), CHAR_LENGTH('h\xc3\xa9'), UPPER('ab'), LCASE('AB')", "3|2|AB|ab" },
        .{ "SELECT LOCATE('b', 'abcb'), LOCATE('b', 'abcb', 3), INSTR('foobar', 'BAR'), POSITION('o' IN 'foo')", "2|4|4|2" },
        .{ "SELECT LEFT('abcdef', 2), RIGHT('abcdef', 2), MID('abcdef', 2, 3), SUBSTR('abcdef', -2)", "ab|ef|bcd|ef" },
        .{ "SELECT REPLACE('aXbX', 'X', '-'), REVERSE('abc'), REPEAT('ab', 2), TRIM('  x '), INSERT('Quadratic', 3, 4, 'What')", "a-b-|cba|abab|x|QuWhattic" },
        .{ "SELECT ROUND(2.5), ROUND(1.235, 2), TRUNCATE(1.999, 1), CEIL(1.2), FLOOR(-1.2), ABS(-3), SIGN(-9)", "3|1.24|1.9|2|-2|3|-1" },
        .{ "SELECT CAST('12' AS SIGNED), CAST('2024-01-02' AS DATE), CONVERT('7', UNSIGNED), CAST(3 AS CHAR)", "12|2024-01-02|7|3" },
        .{ "SELECT DATE_FORMAT('2024-03-05 04:06:07', '%Y/%m/%d %H:%i:%s'), DATE_FORMAT('2024-03-05', '%W %M %e %y')", "2024/03/05 04:06:07|Tuesday March 5 24" },
        .{ "SELECT STR_TO_DATE('05,3,2024', '%d,%m,%Y'), DATEDIFF('2024-03-01', '2024-02-01')", "2024-03-05|29" },
        .{ "SELECT DATE_ADD('2024-01-31', INTERVAL 1 MONTH), DATE_SUB('2024-01-01', INTERVAL 1 DAY)", "2024-02-29|2023-12-31" },
        .{ "SELECT '2024-01-01' + INTERVAL 90 MINUTE, DATE '2024-01-01' + INTERVAL 1 DAY", "2024-01-01 01:30:00|2024-01-02" },
        .{ "SELECT TIMESTAMPDIFF(MONTH, '2024-01-31', '2024-03-30'), TIMESTAMPDIFF(HOUR, '2024-01-01', '2024-01-02 03:00:00')", "1|27" },
        .{ "SELECT YEAR('2024-05-06'), MONTH('2024-05-06'), DAYOFWEEK('2024-05-06'), LAST_DAY('2024-02-05'), WEEKDAY('2024-05-06')", "2024|5|2|2024-02-29|0" },
        .{ "SELECT UNIX_TIMESTAMP('1970-01-02 00:00:00'), FROM_UNIXTIME(86400)", "86400|1970-01-02 00:00:00" },
        .{ "SELECT NOW(), CURDATE(), LENGTH(NOW(3))", "2026-12-28 10:20:30|2026-12-28|23" },
        // A day stays a day, however it is moved by whole days.
        .{ "SELECT ADDDATE('2024-01-01', 5), SUBDATE('2024-01-01', 1), ADDDATE('2024-01-01 02:03:04', 5)", "2024-01-06|2023-12-31|2024-01-06 02:03:04" },
        .{ "SELECT TIMESTAMPADD(WEEK, 1, '2024-01-01'), TIMESTAMPADD(HOUR, 1, '2024-01-01'), INTERVAL 1 DAY + '2024-01-01'", "2024-01-08|2024-01-01 01:00:00|2024-01-02" },
        // Moved from a string it leaves as a string, but it compares as a date.
        .{ "SELECT DATE_ADD('2024-01-01', INTERVAL 1 DAY) = '2024-1-2', DATE_ADD('2024-01-01', INTERVAL 1 DAY) UNION SELECT 0, DATE '2024-01-02' WHERE 1 = 0", "1|2024-01-02" },
        .{ "WITH RECURSIVE d AS (SELECT '2024-01-30' AS day UNION ALL SELECT DATE_ADD(day, INTERVAL 1 DAY) FROM d WHERE day < '2024-02-01') SELECT day FROM d", "2024-01-30;2024-01-31;2024-02-01" },
        .{ "SELECT DATE_ADD(d, INTERVAL 1 DAY), d - INTERVAL 1 MONTH, ADDDATE(d, 1), TIMESTAMPADD(DAY, 1, d), DATE_ADD(d, INTERVAL 1 HOUR) FROM (SELECT '2024-01-31' AS d UNION ALL SELECT '2024-01-31 00:00:00') t",
            "2024-02-01|2023-12-31|2024-02-01|2024-02-01|2024-01-31 01:00:00;2024-02-01 00:00:00|2023-12-31 00:00:00|2024-02-01 00:00:00|2024-02-01 00:00:00|2024-01-31 01:00:00" },
        // A string that is no date is NULL in a query, with a warning.
        .{ "SELECT DATE_FORMAT('2024-02-30', '%Y'), DATEDIFF('nonsense', '2024-01-01')", "NULL|NULL" },
        .{ "SELECT YEAR('nonsense'), HOUR('nonsense'), DATE('nonsense'), TIME('nonsense'), TIMESTAMP('nonsense'), LAST_DAY('nonsense')", "NULL|NULL|NULL|NULL|NULL|NULL" },
        .{ "SELECT DATE_ADD('nonsense', INTERVAL 1 DAY), ADDDATE('nonsense', 1), TIMESTAMPADD(DAY, 1, 'nonsense'), TIMESTAMPDIFF(DAY, 'nonsense', '2024-01-01')", "NULL|NULL|NULL|NULL" },
        .{ "SELECT CAST('nonsense' AS DATE), CAST('nonsense' AS DATETIME), CONVERT_TZ('nonsense', '+00:00', '+02:00'), UNIX_TIMESTAMP('nonsense')", "NULL|NULL|NULL|0" },
        .{ "SELECT TIMESTAMP('2024-01-01', 'nonsense'), TIMESTAMP('2024-01-01', '10:00:00'), ADDTIME('nonsense', '01:00:00'), HOUR('10:20:30')", "NULL|2024-01-01 10:00:00|NULL|10" },
        // Text has every fractional digit of the type.
        .{ "SELECT LENGTH(CAST('2024-01-02 03:04:05.120' AS DATETIME(3))), CONCAT(CAST('2024-01-02 03:04:05' AS DATETIME(2))), CONCAT(CAST('03:04:05.5' AS TIME(3)))", "23|2024-01-02 03:04:05.00|03:04:05.500" },
        .{ "SELECT LENGTH(NOW()), LENGTH(NOW(6)), LENGTH(CURTIME(3)), CONCAT(DATE_ADD(CAST('2024-01-02 03:04:05.120' AS DATETIME(3)), INTERVAL 1 DAY))", "19|26|12|2024-01-03 03:04:05.120" },
        .{ "SELECT LENGTH(UUID()), DATABASE(), VERSION()", "36|NULL|8.4.0-RAMSQL" },
        .{ "SELECT JSON_EXTRACT('{\"a\": [1, 2]}', '$.a[1]'), JSON_UNQUOTE(JSON_EXTRACT('{\"a\": \"x\"}', '$.a'))", "2|x" },
        .{ "SELECT JSON_LENGTH('[1,2,3]'), JSON_VALID('{'), JSON_CONTAINS('[1,2]', '2'), JSON_TYPE('[1]')", "3|0|1|ARRAY" },
        .{ "SELECT JSON_OBJECT('k', 1), JSON_ARRAY(1, 'a', NULL), JSON_SET('{\"a\": 1}', '$.b', 2)", "{\"k\": 1}|[1, \"a\", null]|{\"a\": 1, \"b\": 2}" },
    });
}

fn dateWarnings() !void {
    try run("SELECT DATE_FORMAT('2024-02-30', '%Y'), DATEDIFF('nonsense', '2024-01-01')");
    try check(first.mysqlWarningCount() == 2);
    try expect("SHOW WARNINGS", "Warning|1292|Incorrect datetime value: '2024-02-30';Warning|1292|Incorrect datetime value: 'nonsense'");
    // A strict statement that stores rows fails; IGNORE stores the NULL.
    try run("CREATE TABLE moments (d INT, c3 DATETIME(3), s2 TIMESTAMP(2) NULL, t1 TIME(1))");
    try fails("INSERT INTO moments (d) VALUES (DATEDIFF('nonsense', '2024-01-01'))", error.InvalidDatetimeFormat);
    try affects("INSERT IGNORE INTO moments (d) VALUES (DATEDIFF('nonsense', '2024-01-01'))", 1);
    try run("INSERT INTO moments VALUES (1, '2024-01-02 03:04:05.120', '2024-01-02 03:04:05', '03:04:05')");
    try expect("SELECT CONCAT(c3), CONCAT(s2), CONCAT(t1), LENGTH(MAX(c3)) FROM moments WHERE d = 1 GROUP BY c3, s2, t1", "2024-01-02 03:04:05.120|2024-01-02 03:04:05.00|03:04:05.0|23");
    try expect("SELECT LENGTH(x) FROM (SELECT c3 AS x FROM moments WHERE d = 1) y", "23");
    try run("DROP TABLE moments");
}

fn schemas() !void {
    try run(
        \\CREATE TABLE `users` (
        \\  `id` bigint unsigned NOT NULL AUTO_INCREMENT,
        \\  `email` varchar(100) COLLATE utf8mb4_unicode_ci NOT NULL,
        \\  `name` varchar(50) DEFAULT NULL COMMENT 'shown name',
        \\  `role` enum('admin','user') NOT NULL DEFAULT 'user',
        \\  `flags` set('a','b','c') DEFAULT NULL,
        \\  `active` tinyint(1) NOT NULL DEFAULT '1',
        \\  `age` tinyint unsigned DEFAULT NULL,
        \\  `balance` decimal(10,2) NOT NULL DEFAULT '0.00',
        \\  `meta` json DEFAULT NULL,
        \\  `created_at` timestamp NULL DEFAULT CURRENT_TIMESTAMP,
        \\  `updated_at` datetime DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
        \\  PRIMARY KEY (`id`),
        \\  UNIQUE KEY `users_email` (`email`),
        \\  KEY `users_name` (`name`(10))
        \\) ENGINE=InnoDB AUTO_INCREMENT=10 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='people'
    );
    try affects("INSERT INTO users (email, name) VALUES ('Ann@x.com', 'Ann'), ('bob@x.com', 'Bob')", 2);
    try check(result.mysql_insert_id == 10);
    try all(&.{
        .{ "SELECT LAST_INSERT_ID(), ROW_COUNT()", "10|2" },
        .{ "SELECT id, email, role, active, balance FROM users ORDER BY id", "10|Ann@x.com|user|1|0.00;11|bob@x.com|user|1|0.00" },
        .{ "SELECT id FROM users WHERE email = 'ANN@X.COM'", "10" },
        .{ "SELECT id FROM users WHERE email LIKE 'BOB%'", "11" },
    });
    try fails("INSERT INTO users (email) VALUES ('ANN@x.com')", error.PrimaryKeyViolation);
    try fails("INSERT INTO users (email, age) VALUES ('c@x.com', 300)", error.NumericValueOutOfRange);
    try fails("INSERT INTO users (email, age) VALUES ('c@x.com', -1)", error.NumericValueOutOfRange);
    try fails("INSERT INTO users (email, role) VALUES ('c@x.com', 'root')", error.InvalidTextRepresentation);
    try run("UPDATE users SET role = 'ADMIN', flags = 'a,c', meta = '{\"k\": {\"n\": \"v\"}}' WHERE id = 10");
    try all(&.{
        .{ "SELECT role, flags, role + 0 FROM users WHERE id = 10", "admin|a,c|1" },
        .{ "SELECT meta->'$.k.n', meta->>'$.k.n' FROM users WHERE id = 10", "\"v\"|v" },
        .{ "SELECT updated_at FROM users WHERE id = 10", "2026-12-28 10:20:30" },
        .{ "SHOW TABLES", "users" },
        .{ "SHOW TABLES LIKE 'us%'", "users" },
        .{ "SHOW COLUMNS FROM users LIKE 'a%'", "active|tinyint(1)|NO||1|;age|tinyint unsigned|YES||NULL|" },
        .{ "SELECT COLUMN_NAME, COLUMN_TYPE, COLUMN_KEY, EXTRA FROM information_schema.COLUMNS WHERE TABLE_NAME = 'users' AND ORDINAL_POSITION < 5 ORDER BY ORDINAL_POSITION", "id|bigint unsigned|PRI|auto_increment;email|varchar(100)|UNI|;name|varchar(50)|MUL|;role|enum('admin','user')||" },
        .{ "SELECT INDEX_NAME, NON_UNIQUE, COLUMN_NAME, SUB_PART FROM information_schema.STATISTICS WHERE TABLE_NAME = 'users' ORDER BY INDEX_NAME", "PRIMARY|0|id|NULL;users_email|0|email|NULL;users_name|1|name|NULL" },
        .{ "SELECT TABLE_TYPE, ENGINE, TABLE_COMMENT FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'ramsql'", "BASE TABLE|InnoDB|people" },
    });
    try run("DESCRIBE users");
    try check(result.row_count == 11 and result.column_count == 6);
    try run("SHOW CREATE TABLE users");
    const text = try render();
    try check(std.mem.indexOf(u8, text, "`id` bigint unsigned NOT NULL AUTO_INCREMENT") != null);
    try check(std.mem.indexOf(u8, text, "UNIQUE KEY `users_email` (`email`)") != null);
    try check(std.mem.indexOf(u8, text, "`role` enum('admin','user') NOT NULL DEFAULT 'user'") != null);
    try check(std.mem.indexOf(u8, text, "COMMENT 'shown name'") != null);
    try check(std.mem.indexOf(u8, text, "ON UPDATE CURRENT_TIMESTAMP") != null);
}

fn changes() !void {
    try run("CREATE TABLE posts (id INT PRIMARY KEY AUTO_INCREMENT, user_id BIGINT UNSIGNED NOT NULL, title VARCHAR(40) NOT NULL, KEY (user_id), CONSTRAINT posts_user FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE)");
    try all(&.{.{ "SELECT CONSTRAINT_NAME, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME FROM information_schema.KEY_COLUMN_USAGE WHERE TABLE_NAME = 'posts' AND REFERENCED_TABLE_NAME IS NOT NULL", "posts_user|users|id" }});
    // InnoDB takes the AUTO_INCREMENT value before it checks the foreign
    // key and never gives it back: the next row is 2.
    try fails("INSERT INTO posts (user_id, title) VALUES (99, 'x')", error.ForeignKeyViolation);
    try run("ALTER TABLE posts ADD COLUMN views INT UNSIGNED NOT NULL DEFAULT 0, ADD COLUMN slug VARCHAR(20) NULL AFTER title, ADD INDEX by_title (title)");
    try run("INSERT INTO posts SET user_id = 10, title = 'One', views = 3");
    try expect("SELECT id, title, slug, views FROM posts", "2|One|NULL|3");
    // Strict mode does not turn a NULL into '' (1138): nothing changes.
    try fails("ALTER TABLE posts CHANGE COLUMN slug handle VARCHAR(30) NOT NULL DEFAULT 'h'", error.NotNullViolation);
    try expect("SELECT slug FROM posts", "NULL");
    try affects("UPDATE posts SET slug = 'one' WHERE slug IS NULL", 1);
    try run("ALTER TABLE posts CHANGE COLUMN slug handle VARCHAR(30) NOT NULL DEFAULT 'h', MODIFY title VARCHAR(80) NOT NULL");
    try expect("SHOW COLUMNS FROM posts WHERE Field IN ('handle', 'title')", "title|varchar(80)|NO|MUL|NULL|;handle|varchar(30)|NO||h|");
    try run("ALTER TABLE posts DROP INDEX by_title, DROP COLUMN handle");
    try expect("SELECT CONSTRAINT_NAME, COLUMN_NAME, ORDINAL_POSITION FROM information_schema.KEY_COLUMN_USAGE WHERE TABLE_NAME = 'posts' ORDER BY REFERENCED_TABLE_NAME", "PRIMARY|id|1;posts_user|user_id|1");
    try expect("SELECT CONSTRAINT_NAME, UNIQUE_CONSTRAINT_NAME, DELETE_RULE, UPDATE_RULE, REFERENCED_TABLE_NAME FROM information_schema.REFERENTIAL_CONSTRAINTS WHERE TABLE_NAME = 'posts'", "posts_user|PRIMARY|CASCADE|NO ACTION|users");
    try run("CREATE TABLE copy_of LIKE posts");
    try expect("SELECT COUNT(*) FROM copy_of", "0");
    try run("RENAME TABLE copy_of TO copies");
    try expect("SHOW TABLES LIKE 'cop%'", "copies");
    try run("DROP TABLE IF EXISTS copies, never_there");
    try fails("SELECT * FROM copies", error.TableNotFound);
    try fails("CREATE TABLE f (a TEXT, FULLTEXT KEY (a))", error.UnsupportedStatement);
    try run("CREATE DATABASE shop");
    try run("USE shop");
    try expect("SELECT DATABASE()", "shop");
    try run("CREATE TABLE t (a INT)");
    try expect("SELECT COUNT(*) FROM shop.t", "0");
    try run("USE ramsql");
    try run("DROP DATABASE shop");
    try fails("USE shop", error.UndefinedSchema);
}

fn writes() !void {
    try run("CREATE TABLE kv (k VARCHAR(20) PRIMARY KEY, v INT, n INT NOT NULL DEFAULT 0)");
    try affects("INSERT INTO kv (k, v) VALUES ('a', 1), ('b', 2)", 2);
    try affects("INSERT IGNORE INTO kv (k, v) VALUES ('A', 9), ('c', 3)", 1);
    try affects("INSERT INTO kv (k, v) VALUES ('a', 5) ON DUPLICATE KEY UPDATE v = VALUES(v), n = n + 1", 2);
    try affects("INSERT INTO kv (k, v) VALUES ('a', 7) AS new ON DUPLICATE KEY UPDATE v = new.v + kv.v", 2);
    try affects("INSERT INTO kv (k, v) VALUES ('d', 1), ('d', 2) ON DUPLICATE KEY UPDATE v = v + VALUES(v)", 3);
    // A row the update leaves as it is counts as neither: 1 row of which 1
    // is unchanged, 0 for ROW_COUNT(), 1 with CLIENT_FOUND_ROWS.
    try affects("INSERT INTO kv (k, v) VALUES ('a', 7) ON DUPLICATE KEY UPDATE v = v", 1);
    try check(result.mysql_unchanged_rows == 1);
    try expect("SELECT ROW_COUNT()", "0");
    first.mysql_found_rows = true;
    try affects("INSERT INTO kv (k, v) VALUES ('a', 7) ON DUPLICATE KEY UPDATE v = v", 1);
    try expect("SELECT ROW_COUNT()", "1");
    first.mysql_found_rows = false;
    try affects("REPLACE INTO kv (k, v) VALUES ('b', 20)", 2);
    try expect("SELECT k, v, n FROM kv ORDER BY k", "a|12|1;b|20|0;c|3|0;d|3|0");
    try affects("UPDATE kv SET v = v + 1 ORDER BY k DESC LIMIT 2", 2);
    try affects("DELETE FROM kv ORDER BY v, k LIMIT 1", 1);
    try expect("SELECT k, v FROM kv ORDER BY k LIMIT 1, 2", "b|20;d|4");
    try run("CREATE TABLE extra (k VARCHAR(20), w INT)");
    try run("INSERT INTO extra VALUES ('A', 100), ('b', 200)");
    try affects("UPDATE kv JOIN extra e ON e.k = kv.k SET kv.v = e.w", 2);
    try expect("SELECT k, v FROM kv ORDER BY k", "a|100;b|200;d|4");
    // Rows of every target count, and those that stay as they are apart.
    try affects("UPDATE kv JOIN extra e ON e.k = kv.k SET kv.v = 100, e.w = 100", 4);
    try check(result.mysql_unchanged_rows == 2 and result.command == .update);
    try expect("SELECT ROW_COUNT()", "2");
    try run("UPDATE kv JOIN extra e ON e.k = kv.k SET kv.v = 200, e.w = 200 WHERE e.k = 'b'");
    try affects("DELETE kv FROM kv INNER JOIN extra e ON e.k = kv.k WHERE e.w = 100", 1);
    try expect("SELECT k FROM kv ORDER BY k", "b;d");
    try run("CREATE TABLE seq (id INT NOT NULL AUTO_INCREMENT PRIMARY KEY, a INT)");
    try run("INSERT INTO seq VALUES (NULL, 1), (0, 2), (50, 3)");
    try run("INSERT INTO seq (a) VALUES (4)");
    try expect("SELECT id FROM seq ORDER BY id", "1;2;50;51");
    try run("TRUNCATE TABLE seq");
    try run("INSERT INTO seq (a) VALUES (1)");
    try expect("SELECT id FROM seq", "1");
    try fails("INSERT INTO seq (a) VALUES ('abc')", error.InvalidTextRepresentation);
}

fn chars() !void {
    // CHAR has no trailing blanks when it is read, VARCHAR keeps its own.
    try run("CREATE TABLE padded (id INT PRIMARY KEY, c CHAR(3), v VARCHAR(5))");
    try run("INSERT INTO padded VALUES (1, 'ab ', 'ab '), (2, 'ab    ', 'x'), (3, CONCAT('a', '  '), 'y')");
    try expect("SELECT LENGTH(c), LENGTH(v), CONCAT(c, '|') = 'ab|' FROM padded WHERE id < 3 ORDER BY id", "2|3|1;2|1|1");
    try expect("SELECT LENGTH(c) FROM padded WHERE id = 3", "1");
    try run("UPDATE padded SET c = 'z ' WHERE id = 1");
    try run("INSERT INTO padded (id, c) VALUES (2, 'q ') ON DUPLICATE KEY UPDATE c = VALUES(c)");
    try run("INSERT INTO padded (id, c) SELECT 4, v FROM padded WHERE id = 1");
    try expect("SELECT id, LENGTH(c) FROM padded ORDER BY id", "1|1;2|1;3|1;4|2");
    try fails("INSERT INTO padded (id, c) VALUES (5, 'abcd')", error.StringDataRightTruncation);
    try run("DROP TABLE padded");
}

fn clamps() !void {
    try run("CREATE TABLE narrow (id INT PRIMARY KEY, t TINYINT, tu TINYINT UNSIGNED, s SMALLINT, su SMALLINT UNSIGNED, m MEDIUMINT, mu MEDIUMINT UNSIGNED, i INT, iu INT UNSIGNED, b BIGINT, bu BIGINT UNSIGNED)");
    const high = "127|255|32767|65535|8388607|16777215|2147483647|4294967295|9223372036854775807|18446744073709551615";
    const low = "-128|0|-32768|0|-8388608|0|-2147483648|0|-9223372036854775808|0";
    const every = "SELECT t, tu, s, su, m, mu, i, iu, b, bu FROM narrow WHERE id = ";
    try fails("INSERT INTO narrow (id, t) VALUES (1, 300)", error.NumericValueOutOfRange);
    try run("SET sql_mode = ''");
    try affects("INSERT INTO narrow VALUES (1, 99999999999999999999, 99999999999999999999, 99999999999999999999, 99999999999999999999, 99999999999999999999, 99999999999999999999, 99999999999999999999, 99999999999999999999, 99999999999999999999, 99999999999999999999)", 1);
    try check(first.mysqlWarningCount() == 8);
    try expect(every ++ "1", high);
    try affects("INSERT INTO narrow VALUES (2, -99999999999999999999, -99999999999999999999, -99999999999999999999, -99999999999999999999, -99999999999999999999, -99999999999999999999, -99999999999999999999, -99999999999999999999, -99999999999999999999, -99999999999999999999)", 1);
    try expect(every ++ "2", low);
    // Expressions, UPDATE, ON DUPLICATE KEY UPDATE and a query's rows.
    try run("INSERT INTO narrow (id, t, tu) VALUES (3, 100, 5)");
    try check(first.mysqlWarningCount() == 0);
    try run("UPDATE narrow SET t = t * 2, tu = 5 - 9 WHERE id = 3");
    try expect("SHOW WARNINGS", "Warning|1264|Out of range value for column 't' at row 1;Warning|1264|Out of range value for column 'tu' at row 1");
    try expect("SELECT t, tu FROM narrow WHERE id = 3", "127|0");
    try run("INSERT INTO narrow (id, t) VALUES (3, 1) ON DUPLICATE KEY UPDATE t = t - 1000, tu = '999'");
    try expect("SELECT t, tu FROM narrow WHERE id = 3", "-128|255");
    try run("INSERT INTO narrow (id, t, s) SELECT 4, 1000, NULL");
    try expect("SELECT t, s FROM narrow WHERE id = 4", "127|NULL");
    try run("DROP TABLE narrow");
    try run("CREATE TABLE lax (t TINYINT, v VARCHAR(3), n INT NOT NULL)");
    try affects("INSERT INTO lax (t, v) VALUES (300, 'abcdef')", 1);
    try check(first.mysqlWarningCount() == 3);
    try expect("SELECT t, v, n FROM lax", "127|abc|0");
    try run("SET sql_mode = DEFAULT");
    try fails("UPDATE lax SET t = 300", error.NumericValueOutOfRange);
    try affects("INSERT IGNORE INTO lax VALUES (-300, 'a', 1)", 1);
    try expect("SELECT t FROM lax WHERE n = 1", "-128");
    try run("DROP TABLE lax");
}

fn queries() !void {
    try run("CREATE TABLE sales (region VARCHAR(10), item VARCHAR(10), qty INT)");
    try run("INSERT INTO sales VALUES ('North', 'pen', 1), ('north', 'ink', 2), ('South', 'pen', 4), (NULL, 'pen', 8)");
    try all(&.{
        .{ "SELECT region, SUM(qty) FROM sales GROUP BY region ORDER BY region", "NULL|8;North|3;South|4" },
        .{ "SELECT item AS i, SUM(qty) AS total FROM sales GROUP BY i HAVING total > 2 ORDER BY total DESC", "pen|13" },
        .{ "SELECT item, SUM(qty) FROM sales GROUP BY item WITH ROLLUP", "ink|2;pen|13;NULL|15" },
        .{ "SELECT GROUP_CONCAT(qty ORDER BY qty DESC SEPARATOR '/') FROM sales", "8/4/2/1" },
        .{ "SELECT COUNT(DISTINCT region) FROM sales", "2" },
        .{ "SELECT COUNT(DISTINCT region), AVG(qty), MIN(item), MAX(qty) FROM sales", "2|3.7500|ink|8" },
        .{ "SELECT LOWER(MIN(region)), MAX(region), MAX(item) FROM sales", "north|South|pen" },
        .{ "SELECT item, MIN(region) FROM sales GROUP BY item HAVING MAX(region) = 'SOUTH'", "pen|North" },
        .{ "SELECT qty FROM sales HAVING qty > 3 ORDER BY qty", "4;8" },
        .{ "SELECT region FROM sales ORDER BY region DESC, qty LIMIT 1", "South" },
        .{ "SELECT SQL_CALC_FOUND_ROWS qty FROM sales ORDER BY qty LIMIT 2", "1;2" },
        .{ "SELECT FOUND_ROWS()", "4" },
        .{ "SELECT qty FROM sales WHERE region = 'NORTH' ORDER BY qty FOR UPDATE", "1;2" },
        .{ "SELECT qty FROM sales WHERE qty = '4' LOCK IN SHARE MODE", "4" },
        .{ "SELECT DISTINCT region FROM sales WHERE region IS NOT NULL ORDER BY 1", "North;South" },
        .{ "WITH t AS (SELECT 1 AS a UNION ALL SELECT 2) SELECT SUM(a) FROM t", "3" },
        .{ "SELECT a.qty FROM sales a, sales b WHERE a.qty = b.qty * 2 AND a.qty > 4", "8" },
    });
    try fails("SELECT region, qty FROM sales GROUP BY region", error.GroupingError);
    try run("SET sql_mode = 'STRICT_TRANS_TABLES'");
    try run("SELECT region, qty FROM sales GROUP BY region");
    try check(result.row_count == 3);
    try run("SET sql_mode = DEFAULT");
    try fails("SELECT region, qty FROM sales GROUP BY region", error.GroupingError);
}

fn transactions() !void {
    try run("CREATE TABLE tx (id INT PRIMARY KEY, a INT)");
    try run("START TRANSACTION");
    try run("INSERT INTO tx VALUES (1, 1)");
    // A failed statement is undone alone; the transaction goes on.
    try fails("INSERT INTO tx VALUES (2, 2), (1, 3)", error.PrimaryKeyViolation);
    try run("INSERT INTO tx VALUES (3, 3)");
    try check(first.in_transaction);
    try expectOn(&second, "SELECT COUNT(*) FROM tx", "0");
    try run("SAVEPOINT s");
    try run("DELETE FROM tx");
    try run("ROLLBACK TO s");
    try run("COMMIT");
    try expect("SELECT id FROM tx ORDER BY id", "1;3");
    // REPEATABLE READ is the default.
    try run("BEGIN");
    try expect("SELECT COUNT(*) FROM tx", "2");
    try runOn(&second, "INSERT INTO tx VALUES (4, 4)");
    try expect("SELECT COUNT(*) FROM tx", "2");
    try run("COMMIT");
    try expect("SELECT COUNT(*) FROM tx", "3");
    // Definitions commit; autocommit = 0 opens a transaction by itself.
    try run("SET autocommit = 0");
    try run("INSERT INTO tx VALUES (5, 5)");
    try check(first.in_transaction);
    try run("CREATE TABLE commits (a INT)");
    try check(!first.in_transaction);
    try run("INSERT INTO tx VALUES (6, 6)");
    try run("ROLLBACK");
    try run("SET autocommit = 1");
    try expect("SELECT id FROM tx ORDER BY id", "1;3;4;5");
    try run("SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED");
    try expect("SELECT @@transaction_isolation", "READ-COMMITTED");
    try run("SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ");
}

fn session() !void {
    try run("SET NAMES utf8mb4 COLLATE utf8mb4_unicode_ci");
    try expect("SHOW VARIABLES LIKE 'collation_connection'", "collation_connection|utf8mb4_unicode_ci");
    try run("SET @a = 2, @c = 1");
    try run("SET @b = @a * 3");
    try fails("SET @c = 5, @b = @c", error.UnsupportedStatement);
    try expect("SELECT @a, @b", "2|6");
    try run("SET time_zone = '+02:00'");
    try expect("SELECT NOW()", "2026-12-28 12:20:30");
    try run("BEGIN");
    try run("ROLLBACK");
    try expect("SELECT NOW(), @@time_zone", "2026-12-28 12:20:30|+02:00");
    try run("SET time_zone = 'SYSTEM'");
    try run("SET @old = @@sql_mode, sql_mode = CONCAT(@@sql_mode, ',ANSI_QUOTES')");
    try expect("SELECT \"id\" FROM tx WHERE \"id\" = 1", "1");
    try run("SET sql_mode = @old");
    try expect("SELECT \"id\"", "id");
    try fails("SET GLOBAL max_connections = 5", error.UnsupportedStatement);
    try fails("SET version = '9'", error.InvalidSettingValue);
    try fails("SELECT * FROM missing", error.TableNotFound);
    try expect("SHOW COUNT(*) ERRORS", "1");
    try run("SHOW WARNINGS");
    try check(result.row_count == 1);
    try check(first.mysqlWarningCount() == 1);
    try run("SELECT 1");
    try check(first.mysqlWarningCount() == 0);
    // Each connection has its own session.
    try expectOn(&second, "SELECT @a", "NULL");
    try first.mysqlUseDatabase("ramsql");
    first.mysqlResetSession();
    try expect("SELECT @a, DATABASE()", "NULL|ramsql");
    // Columns of a derived table's own tables are not the query's.
    try expect("SELECT s.id FROM (SELECT a AS id FROM (SELECT 7 AS a, 8 AS id) x) s WHERE id = 7", "7");
    try expect("SHOW STATUS WHERE Variable_name = 'no_such'", "");
}

const waiting_keys = "SELECT TABLE_NAME, CONSTRAINT_NAME, COLUMN_NAME, REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME FROM information_schema.KEY_COLUMN_USAGE WHERE TABLE_NAME = 'child' AND REFERENCED_TABLE_NAME IS NOT NULL";

fn showsKey(wanted: []const u8) !void {
    try run("SHOW CREATE TABLE child");
    const text = try render();
    if (std.mem.indexOf(u8, text, wanted) == null) std.debug.print("SHOW CREATE TABLE child\n  got  {s}\n  want {s}\n", .{ text, wanted });
    try check(std.mem.indexOf(u8, text, wanted) != null);
    try check(std.mem.indexOf(u8, text, "CHECK") == null);
}

fn foreignKeys() !void {
    // A foreign key to a table that comes later, as in a dump. It is part
    // of the child's definition from the start.
    try run("SET FOREIGN_KEY_CHECKS = 0");
    try run("CREATE TABLE child (id INT PRIMARY KEY, p INT, CONSTRAINT child_p FOREIGN KEY (p) REFERENCES parent (id) ON DELETE CASCADE)");
    const declared = "CONSTRAINT `child_p` FOREIGN KEY (`p`) REFERENCES `parent` (`id`) ON DELETE CASCADE";
    try showsKey(declared);
    try expect(waiting_keys, "child|child_p|p|ramsql|parent|id");
    try expectOn(&second, waiting_keys, "child|child_p|p|ramsql|parent|id");
    try expect("SELECT CONSTRAINT_NAME, ENFORCED FROM information_schema.TABLE_CONSTRAINTS WHERE TABLE_NAME = 'child' AND CONSTRAINT_TYPE = 'FOREIGN KEY'", "child_p|YES");
    try expect("SELECT CONSTRAINT_NAME, UNIQUE_CONSTRAINT_NAME, DELETE_RULE FROM information_schema.REFERENTIAL_CONSTRAINTS WHERE TABLE_NAME = 'child'", "child_p|NULL|CASCADE");
    try expect("SELECT COUNT(*) FROM information_schema.CHECK_CONSTRAINTS WHERE CONSTRAINT_NAME = 'child_p'", "0");
    // The columns it names are the table's, whatever they are called.
    try run("ALTER TABLE child RENAME COLUMN p TO parent_id");
    try expect(waiting_keys, "child|child_p|parent_id|ramsql|parent|id");
    try run("ALTER TABLE child RENAME COLUMN parent_id TO p");
    try run("CREATE TABLE childless LIKE child");
    try expect("SELECT COUNT(*) FROM information_schema.TABLE_CONSTRAINTS WHERE TABLE_NAME = 'childless' AND CONSTRAINT_TYPE = 'FOREIGN KEY'", "0");
    try run("DROP TABLE childless");
    // Another session makes the table: the key does not belong to one.
    try runOn(&second, "CREATE TABLE parent (id INT PRIMARY KEY)");
    try run("SET FOREIGN_KEY_CHECKS = 1");
    try showsKey(declared);
    try fails("INSERT INTO child VALUES (1, 1)", error.ForeignKeyViolation);
    try fails("DROP TABLE parent", error.DependentObjects);
    // Dropped while the checks are off, it waits again; a rename brings it.
    try run("SET FOREIGN_KEY_CHECKS = 0");
    try run("DROP TABLE parent");
    try showsKey(declared);
    try run("CREATE TABLE forebear (id INT PRIMARY KEY)");
    try run("RENAME TABLE forebear TO parent");
    try run("SET FOREIGN_KEY_CHECKS = 1");
    try showsKey(declared);
    try fails("INSERT INTO child VALUES (1, 1)", error.ForeignKeyViolation);
    try run("INSERT INTO parent VALUES (1)");
    try run("INSERT INTO child VALUES (1, 1)");
    try affects("DELETE FROM parent", 1);
    try expect("SELECT COUNT(*) FROM child", "0");
    // A waiting key is dropped by its name, and with its table.
    try run("SET FOREIGN_KEY_CHECKS = 0");
    try run("DROP TABLE parent");
    try run("ALTER TABLE child DROP FOREIGN KEY child_p");
    try expect("SELECT COUNT(*) FROM information_schema.TABLE_CONSTRAINTS WHERE TABLE_NAME = 'child' AND CONSTRAINT_TYPE = 'FOREIGN KEY'", "0");
    try run("ALTER TABLE child ADD FOREIGN KEY (p) REFERENCES later (id)");
    try expect(waiting_keys, "child|child_ibfk_1|p|ramsql|later|id");
    try run("DROP TABLE child");
    // An index of the key's own name is not the key.
    try run("CREATE TABLE child (id INT PRIMARY KEY, p INT, KEY child_p (p), CONSTRAINT child_p FOREIGN KEY (p) REFERENCES parent (id) ON DELETE CASCADE)");
    try run("CREATE TABLE parent (id INT PRIMARY KEY)");
    try run("DROP TABLE parent");
    try run("CREATE TABLE forebear (id INT PRIMARY KEY)");
    try run("RENAME TABLE forebear TO parent");
    try expect(waiting_keys, "child|child_p|p|ramsql|parent|id");
    try run("ALTER TABLE child DROP FOREIGN KEY child_p");
    try expect(waiting_keys, "");
    try expect("SELECT INDEX_NAME FROM information_schema.STATISTICS WHERE TABLE_NAME = 'child' AND INDEX_NAME = 'child_p'", "child_p");
    try fails("ALTER TABLE child DROP FOREIGN KEY child_p", error.UndefinedObject);
    try run("DROP TABLE child");
    try run("DROP TABLE parent");
    try run("CREATE TABLE later (id INT PRIMARY KEY)");
    try run("SET FOREIGN_KEY_CHECKS = 1");
    try fails("CREATE TABLE child (p INT, FOREIGN KEY (p) REFERENCES never (id))", error.TableNotFound);
    // A CHECK that is not enforced stays one.
    try run("CREATE TABLE loose (a INT, CONSTRAINT small CHECK (a < 5) NOT ENFORCED)");
    try run("INSERT INTO loose VALUES (9)");
    try expect("SELECT CONSTRAINT_TYPE, ENFORCED FROM information_schema.TABLE_CONSTRAINTS WHERE TABLE_NAME = 'loose'", "CHECK|NO");
}

fn plans() !void {
    try run("EXPLAIN SELECT * FROM tx WHERE id = 1");
    try check(result.row_count >= 1);
    try first.describe("SELECT id, a FROM tx", &result);
    try check(result.column_count == 2 and result.row_count == 0);
    try first.describe("SET @described = 1", &result);
    try check(result.column_count == 0);
    try expect("SELECT @described", "NULL");
}

fn postgresUntouched() !void {
    // The same store, a PostgreSQL connection: its own rules, none of these.
    second.dialect = .postgres;
    defer second.dialect = .mysql;
    try expectOn(&second, "SELECT 1/2, 'a' || 'b', 'abc' = 'ABC'", "0|ab|f");
    if (second.execute("SELECT mysql_num('1')", &result)) |_| return error.HostFunctionLeaked else |err| try check(err == error.UndefinedFunction);
    try runOn(&second, "BEGIN");
    if (second.execute("SELECT * FROM missing", &result)) |_| return error.InvalidStatementAccepted else |_| {}
    if (second.execute("SELECT 1", &result)) |_| return error.FailedBlockAccepted else |err| try check(err == error.TransactionFailed);
    try runOn(&second, "ROLLBACK");
    // Its BOOLEAN column takes what a MySQL client sends for one.
    try runOn(&second, "CREATE TABLE pg_flags (id bigint PRIMARY KEY, active boolean, label text)");
    try run("INSERT INTO pg_flags VALUES (1, 0, 'off'), (2, 1, 'on'), (3, TRUE, 'word'), (4, 2 - 2, 'sum'), (5, NULL, 'none')");
    try run("UPDATE pg_flags SET active = 1 WHERE id = 1");
    try run("INSERT INTO pg_flags VALUES (2, 0, 'again') ON DUPLICATE KEY UPDATE active = 0");
    try expectOn(&second, "SELECT string_agg(coalesce(active::text, '-'), ',' ORDER BY id) FROM pg_flags", "true,false,true,false,-");
    try expect("SELECT COUNT(*) FROM pg_flags WHERE active = 1", "2");
    try run("DROP TABLE pg_flags");
}

pub fn main() !void {
    result.bindValueMemory(&values);
    store.wall_clock = &clock;
    store.entropy = &fill;
    workspace.init(&sessions);
    store.bindMysqlWorkspace(&workspace);
    first.initInPlace(&store, 1);
    first.dialect = .mysql;
    second.initInPlace(&store, 2);
    second.dialect = .mysql;
    part("lexing", &lexing);
    part("expressions", &expressions);
    part("functions", &functions);
    part("dateWarnings", &dateWarnings);
    part("schemas", &schemas);
    part("changes", &changes);
    part("writes", &writes);
    part("chars", &chars);
    part("clamps", &clamps);
    part("queries", &queries);
    part("transactions", &transactions);
    part("session", &session);
    part("foreignKeys", &foreignKeys);
    part("plans", &plans);
    part("postgresUntouched", &postgresUntouched);
    first.disconnect();
    second.disconnect();
    std.debug.print("mysql-dialect contract: {d} assertions, {d} differ\n", .{ assertions, differing });
    if (differing != 0) return error.MysqlDialectContractFailed;
}
