//! T-SQL batches over the engine (docs/tsql.md): each case runs one batch
//! and compares everything the wire layer would send. What is expected is
//! what SQL Server 2022 answers; the RamSQL test tools/test_tsql_dialect.py
//! compares the same kinds of batches with a real one.
//!
//! The transcript: a line per row (`a|b`, NULL as `~`), `(n)` for a DONE
//! with a count, `ok` for one without, `print: text`, `!number message` for
//! an error and `return n` for a procedure's status. `asks b l`: the wire
//! layer is given the statement's text first; b: browse mode, l: it is the
//! batch's last.
const std = @import("std");
const sql = @import("sql");
const Raw = sql.Database(.{
    .tables = 16, .columns = 16, .rows_per_table = 32, .versions_per_table = 128, .text_bytes = 512, .integer_bits = 32, .nulls_first_ascending = true,
    .name_bytes = 63, .expr_nodes = 16384, .relations = 48, .projection_columns = 64, .result_rows = 64, .work_rows = 4096, .sequences = 40,
    .catalog_objects = 128, .schemas = 8, .object_text_bytes = 2048, .expansion_bytes = 65536, .subqueries = 128, .ctes = 32, .expr_depth = 128,
});
const Store = @import("db_store").Store(Raw);
const Runner = Store.Connection.TsqlRunner;
// The TDS codec keeps it in a session's scratch bytes (tds.sig).
comptime {
    std.debug.assert(@sizeOf(Runner.Scratch) <= 131072 and @alignOf(Runner.Scratch) <= 8);
}

var assertions: usize = 0;
var transcript: [65536]u8 = undefined;
var used: usize = 0;

fn say(text: []const u8) void {
    const length = @min(text.len, transcript.len - used);
    @memcpy(transcript[used..][0..length], text[0..length]);
    used += length;
}

fn sayPrint(comptime format: []const u8, args: anytype) void {
    const written = std.fmt.bufPrint(transcript[used..], format, args) catch return;
    used += written.len;
}

const Session = struct {
    store: Store = .{},
    conn: Store.Connection = .{ .store = undefined, .id = 1 },
    other: Store.Connection = .{ .store = undefined, .id = 2 },
    runner: Runner = .{},
    second: Runner = .{},
    memory: Runner.Memory = .{},
    second_memory: Runner.Memory = .{},
    scratch: Runner.Scratch = .{},
    result: Raw.Result = .{},
};
const s = &struct {
    var fixture: Session = undefined;
}.fixture;

/// CREATE PROCEDURE keeps its date (sys.objects), as a server's clock has it.
fn clock() ?i64 {
    // 2026-12-28 10:20:30.123456 in PostgreSQL's epoch.
    return 851768430123456;
}

fn rows(conn: *Store.Connection) !void {
    var buffer: [8192]u8 = undefined;
    for (0..s.result.row_count) |row| {
        for (0..s.result.column_count) |column| {
            if (column != 0) say("|");
            const cell = &s.result.row(row)[column];
            if (cell.* == .null_value) say("~") else say(try Raw.Result.ValueIo.format(cell, false, conn.valueSession(), &buffer));
        }
        say("\n");
    }
}

/// One event at a time; true when the batch is over.
fn drive(runner: *Runner, conn: *Store.Connection) !bool {
    switch (try runner.next(conn, &s.scratch, &s.result)) {
        .rows => {
            try rows(conn);
            while (runner.moreRows(conn, &s.scratch, &s.result)) try rows(conn);
        },
        .done => |done| if (done.count) |count| sayPrint("({d})\n", .{count}) else say("ok\n"),
        .message => |message| sayPrint("print: {s}\n", .{message.message.slice()}),
        .failure => |failure| sayPrint("!{d} {s}\n", .{ failure.number, failure.message.slice() }),
        .return_status => |status| sayPrint("return {d}\n", .{status}),
        .statement => |told| {
            sayPrint("asks {c} {c}\n", .{ @as(u8, if (told.browse) 't' else 'f'), @as(u8, if (told.last) 't' else 'f') });
            try check(told.text.len != 0);
        },
        .unprepare => |handle| runner.known = handle == 3,
        .transaction, .paused => {},
        .finished => return true,
    }
    return false;
}

/// Batches whose answers differ. All are reported before the suite fails, so
/// one run shows every difference.
var differing: usize = 0;

fn expectText(source: []const u8, expected: []const u8) !void {
    assertions += 1;
    if (std.mem.eql(u8, transcript[0..used], expected)) return;
    std.debug.print("T-SQL assertion {d} failed\nbatch: {s}\nexpected:\n{s}got:\n{s}", .{ assertions, source, expected, transcript[0..used] });
    differing += 1;
}

fn case(source: []const u8, expected: []const u8) !void {
    used = 0;
    s.runner.start(&s.conn, source, .{ .buffers = s.memory.buffers() });
    while (!try drive(&s.runner, &s.conn)) {}
    try expectText(source, expected);
}

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("T-SQL assertion {d} failed\n", .{assertions});
        return error.TsqlContractFailed;
    }
}

fn values() !void {
    try case("SELECT 5 / 2, -5 / 2, 5.0 / 2, 7 % 3", "2|-2|2.500000|1\n(1)\n");
    try case("SELECT 'a' + 'b', N'a' + NULL, CONCAT('a', NULL, 3)", "ab|~|a3\n(1)\n");
    try case("SELECT 1 WHERE 'abc' = 'ABC  '", "1\n(1)\n");
    try case("SELECT LEN('ab  '), DATALENGTH(N'ab  '), LEN(NULL)", "2|8|~\n(1)\n");
    try case("SELECT ISNULL(NULL, 3), COALESCE(NULL, 4), NULLIF(1, 1), IIF(1 > 2, 'y', 'n')", "3|4|~|n\n(1)\n");
    try case("SELECT CAST(3.7 AS int), CONVERT(varchar(10), 42), TRY_CAST('x' AS int)", "3|42|~\n(1)\n");
    try case("SELECT DATEADD(day, 1, CAST('2024-02-28' AS date)), DATEDIFF(day, '2024-01-01', '2024-03-01')", "2024-02-29|60\n(1)\n");
    try case("SELECT CHARINDEX('b', 'abc'), SUBSTRING('hello', 2, 3), STUFF('abc', 2, 1, 'xx'), REPLICATE('a', 3)", "2|ell|axxc|aaa\n(1)\n");
    try case("SELECT CONVERT(varchar(10), CAST('2024-05-06' AS date), 103)", "06/05/2024\n(1)\n");
    try case("SELECT CAST(255 AS TINYINT), CAST('7' AS TINYINT)", "255|7\n(1)\n");
    try case("BEGIN TRY SELECT CAST(300 AS TINYINT) END TRY BEGIN CATCH SELECT ERROR_NUMBER() END CATCH", "220\n(1)\n");
    try case("SELECT 'a/b' AS u, 'c\\/d' AS v FOR JSON PATH, WITHOUT_ARRAY_WRAPPER", "{\"u\":\"a\\/b\",\"v\":\"c\\\\\\/d\"}\n(1)\n");
}

fn controlFlow() !void {
    try case("DECLARE @a int = 5, @b nvarchar(3) = N'abcdef'; SELECT @a + 1, @b", "6|abc\n(1)\n");
    try case("DECLARE @i int = 0; WHILE @i < 5 BEGIN SET @i += 1; IF @i = 2 CONTINUE; IF @i = 4 BREAK; PRINT @i END PRINT 'end'", "print: 1\nprint: 3\nprint: end\n");
    try case("IF 1 = 0 SELECT 1 ELSE IF 1 = 1 SELECT 2 ELSE SELECT 3 SELECT 4", "2\n(1)\n4\n(1)\n");
    try case("IF 1 = 1 BEGIN SELECT 1 END; ELSE SELECT 2", "1\n(1)\n");
    try case("BEGIN TRY SELECT 1 / 0 END TRY BEGIN CATCH SELECT ERROR_NUMBER(), ERROR_SEVERITY(), ERROR_MESSAGE() END CATCH; SELECT ERROR_NUMBER()", "8134|16|Divide by zero error encountered.\n(1)\n~\n(1)\n");
    try case("BEGIN TRY THROW 50001, 'mine', 3 END TRY BEGIN CATCH PRINT ERROR_STATE(); THROW END CATCH; SELECT 1", "print: 3\n!50001 mine\n");
    try case("RAISERROR('%s has %d of %5d%%', 16, 1, 'x', 7, 42); SELECT @@ERROR", "!50000 x has 7 of    42%\n50000\n(1)\n");
    try case("RAISERROR('note', 10, 1)", "print: note\n");
    try case("SELECT 1; RETURN; SELECT 2", "1\n(1)\n");
    try case("SET NOCOUNT ON; SELECT 1; SET NOCOUNT OFF", "1\nok\n");
    try case("SELECT @missing", "!137 Must declare the scalar variable \"@missing\".\n");
    // Nothing of a batch runs that cannot be read.
    try case("SELECT 1; SELECT 'open", "!105 Unclosed quotation mark, comment or name, or a character that no statement has.\n");
}

fn tablesAndData() !void {
    try case("CREATE TABLE dbo.[Orders] ([Id] int IDENTITY(10, 5) NOT NULL CONSTRAINT [PK_Orders] PRIMARY KEY CLUSTERED, [Name] nvarchar(20) NOT NULL, [Paid] bit NOT NULL CONSTRAINT [DF_Paid] DEFAULT (0), [Price] decimal(10, 2) NULL)", "ok\n");
    try case("INSERT INTO Orders ([Name], Price) VALUES (N'one', 1.5), (N'two', 2.5); SELECT SCOPE_IDENTITY(), @@ROWCOUNT", "(2)\n15|2\n(1)\n");
    try case("SELECT id, name, paid FROM orders WHERE NAME = 'ONE'", "10|one|f\n(1)\n");
    try case("INSERT INTO Orders (Name) OUTPUT inserted.Id VALUES ('three')", "20\n(1)\n");
    try case("UPDATE o SET Price = o.Price * 2 FROM Orders AS o WHERE o.Id < 20; DELETE TOP (1) FROM Orders WHERE Id = 20", "(2)\n(1)\n");
    try case("INSERT INTO Orders (Name) VALUES (NULL)", "!515 Cannot insert the value NULL into column 'Name', table 'postgres.dbo.Orders'; column does not allow nulls. INSERT fails.\n");
    try case("INSERT INTO Orders (Id, Name) VALUES (1, 'x')", "!544 Cannot insert explicit value for identity column in table 'Orders' when IDENTITY_INSERT is set to OFF.\n");
    try case("SET IDENTITY_INSERT Orders ON; INSERT INTO Orders (Id, Name) VALUES (100, 'x'); SET IDENTITY_INSERT Orders OFF; INSERT INTO Orders (Name) VALUES ('y'); SELECT SCOPE_IDENTITY()", "(1)\n(1)\n105\n(1)\n");
    // A lower value does not move the sequence. Its own is not known then:
    // SCOPE_IDENTITY() is 1 in SQL Server (docs/tsql.md).
    try case("SET IDENTITY_INSERT Orders ON; INSERT INTO Orders (Id, Name) VALUES (1, 'low'); SET IDENTITY_INSERT Orders OFF; SELECT SCOPE_IDENTITY(); DELETE Orders WHERE Id = 1", "(1)\n~\n(1)\n(1)\n");
    try case("CREATE TABLE Fresh (Id int IDENTITY(7, 1)); SELECT IDENT_CURRENT('Fresh'); DROP TABLE Fresh", "ok\n7\n(1)\nok\n");
    try case("CREATE UNIQUE INDEX IX_Name ON Orders (Name) INCLUDE (Price)", "ok\n");
    // Unique in any letter case. SQL Server names the value as it was
    // written (ONE); here it is the folded key.
    try case("INSERT INTO Orders (Name) VALUES ('ONE')", "!2601 Cannot insert duplicate key row in object 'dbo.Orders' with unique index 'IX_Name'. The duplicate key value is (one).\n");
    try case("SELECT TOP (2) WITH TIES Id FROM Orders ORDER BY Id; SELECT Id FROM Orders ORDER BY Id OFFSET 1 ROWS FETCH NEXT 1 ROWS ONLY", "10\n15\n(2)\n15\n(1)\n");
    try case("MERGE Orders AS t USING (VALUES (10, N'one!'), (0, N'new')) AS v (Id, Name) ON t.Id = v.Id WHEN MATCHED THEN UPDATE SET Name = v.Name WHEN NOT MATCHED THEN INSERT (Name) VALUES (v.Name) OUTPUT $action, inserted.Name;", "UPDATE|one!\nINSERT|new\n(2)\n");
    try case("DECLARE @t TABLE (a int, b nvarchar(5)); INSERT @t VALUES (1, 'x'); SELECT * FROM @t; SELECT a INTO #copy FROM @t; SELECT a FROM #copy; DROP TABLE #copy", "(1)\n1|x\n(1)\n(1)\n1\n(1)\nok\n");
    try case("SELECT o.Id, x.n FROM Orders o CROSS APPLY (SELECT 1 AS n) x WHERE o.Id = 10", "10|1\n(1)\n");
    try case("SELECT STRING_AGG(v, ',') WITHIN GROUP (ORDER BY v DESC) FROM (VALUES ('a'), ('b')) t (v)", "b,a\n(1)\n");
    try case("DECLARE @n nvarchar(20); SELECT @n = Name FROM Orders WHERE Id = 15; SELECT @n, @@ROWCOUNT", "(1)\ntwo|1\n(1)\n");
}

fn catalogViews() !void {
    try case("SELECT c.name, t.name, c.max_length, c.is_identity FROM sys.columns c JOIN sys.types t ON t.user_type_id = c.user_type_id WHERE c.object_id = OBJECT_ID(N'dbo.Orders') ORDER BY c.column_id", "Id|int|4|t\nName|nvarchar|40|f\nPaid|bit|1|f\nPrice|decimal|9|f\n(4)\n");
    try case("SELECT name, type_desc, is_unique FROM sys.indexes WHERE object_id = OBJECT_ID('Orders') ORDER BY name", "IX_Name|NONCLUSTERED|t\nPK_Orders|CLUSTERED|t\n(2)\n");
    // An argument is the outer row's column, whatever the system view calls its own.
    try case("SELECT TYPE_NAME(system_type_id), TYPE_NAME(user_type_id), COLUMNPROPERTY(object_id, name, 'IsIdentity'), COL_LENGTH('Orders', name) FROM sys.columns WHERE object_id = OBJECT_ID('Orders') ORDER BY column_id", "int|int|1|4\nnvarchar|nvarchar|0|40\nbit|bit|0|1\ndecimal|decimal|0|9\n(4)\n");
    try case("SELECT name, definition FROM sys.default_constraints", "DF_Paid|((0))\n(1)\n");
    try case("SELECT TABLE_SCHEMA, COLUMN_NAME, DATA_TYPE, CHARACTER_MAXIMUM_LENGTH FROM INFORMATION_SCHEMA.COLUMNS WHERE TABLE_NAME = 'Orders' AND COLUMN_NAME = 'Name'", "dbo|Name|nvarchar|20\n(1)\n");
    // How EF Core drops a default it has no name for.
    try case(
        \\DECLARE @var0 sysname;
        \\SELECT @var0 = [d].[name] FROM [sys].[default_constraints] [d]
        \\INNER JOIN [sys].[columns] [c] ON [d].[parent_column_id] = [c].[column_id] AND [d].[parent_object_id] = [c].[object_id]
        \\WHERE ([d].[parent_object_id] = OBJECT_ID(N'[Orders]') AND [c].[name] = N'Paid');
        \\IF @var0 IS NOT NULL EXEC(N'ALTER TABLE [Orders] DROP CONSTRAINT [' + @var0 + '];');
        \\ALTER TABLE [Orders] ADD DEFAULT CAST(1 AS bit) FOR [Paid];
    , "(1)\nok\nok\n");
    try case("IF OBJECT_ID(N'[Missing]') IS NULL BEGIN CREATE TABLE [Missing] ([Id] int NOT NULL, [Total] AS ([Id] * 2) PERSISTED, CONSTRAINT [PK_Missing] PRIMARY KEY ([Id])); END;", "ok\n");
    try case("INSERT Missing (Id) VALUES (4); SELECT Total FROM Missing", "(1)\n8\n(1)\n");
}

fn procedures() !void {
    try case("CREATE PROCEDURE dbo.AddUp @a int, @b int = 2, @sum int OUTPUT AS BEGIN SET NOCOUNT ON; SET @sum = @a + @b; RETURN 7 END", "ok\n");
    try case("DECLARE @r int, @s int; EXEC @r = AddUp 1, @sum = @s OUTPUT; SELECT @r, @s", "return 7\n7|3\n(1)\n");
    // A procedure's SET options end with it: the count is back.
    try case("DECLARE @s int; EXEC AddUp 1, 1, @s OUTPUT; UPDATE Orders SET Price = 1 WHERE Id = 10", "return 7\n(1)\n");
    try case("EXEC AddUp @b = 1", "!201 Procedure or function 'AddUp' expects parameter '@a', which was not supplied.\n");
    try case("EXEC NoSuch; SELECT 1", "!2812 Could not find stored procedure 'NoSuch'.\n1\n(1)\n");
    try case("CREATE PROC AddUp AS SELECT 1", "!2714 There is already an object named 'AddUp' in the database.\n");
    try case("EXEC sp_executesql N'SELECT @x * 2', N'@x int', @x = 21", "42\n(1)\nreturn 0\n");
    try case("DROP PROCEDURE IF EXISTS AddUp; EXEC sp_rename 'Missing', 'Found'; SELECT COUNT(*) FROM Found", "ok\nreturn 0\n1\n(1)\n");
    // A parameter the wire layer declares, and its value afterwards.
    used = 0;
    s.runner.start(&s.conn, "SET @p = @p + 1", .{ .buffers = s.memory.buffers(), .scoped = true });
    try s.runner.declare("@p", "int", "41");
    while (!try drive(&s.runner, &s.conn)) {}
    try expectText("SET @p", "");
    try check(std.mem.eql(u8, s.runner.value("@p").?.text.?, "42"));
    try check(std.mem.eql(u8, s.runner.parameterAt(0).name, "p") and std.mem.eql(u8, s.runner.parameterAt(0).text.?, "42"));
}

/// Answers without rows, and what a wire layer is asked or told.
fn descriptions() !void {
    try case("SET FMTONLY ON; SELECT Id, Name FROM Orders; SET FMTONLY OFF; SELECT 1", "asks f f\n(0)\n1\n(1)\n");
    // Both branches, one pass of the loop, and nothing is written.
    try case("SET FMTONLY ON; INSERT tx VALUES (99); IF 1 = 0 SELECT 1 ELSE SELECT 2; WHILE 1 = 1 SELECT 3; SET FMTONLY OFF; SELECT COUNT(*) FROM tx WHERE id = 99", "ok\nasks f f\n(0)\nasks f f\n(0)\nasks f f\n(0)\n0\n(1)\n");
    try case("SELECT Id FROM Orders WHERE Id = 10 FOR BROWSE", "asks t t\n10\n(1)\n");
    try case("SET NO_BROWSETABLE ON; SELECT Id FROM Orders WHERE Id = 10; SET NO_BROWSETABLE OFF", "asks t f\n10\n(1)\n");
    try case("SET TEXTSIZE 100; SELECT @@TEXTSIZE; SET TEXTSIZE -1", "100\n(1)\n");
    try case("EXEC sp_unprepare 3; EXEC sp_unprepare 7; SELECT 1", "return 0\n!8179 Could not find prepared statement with handle 7.\n1\n(1)\n");
    try case("EXEC ..sp_tablecollations_100 N'[dbo].[Orders]'", "1|Id|~|~\n2|Name|\\x0904d00034|SQL_Latin1_General_CP1_CI_AS\n3|Paid|~|~\n4|Price|~|~\n(4)\nreturn 0\n");
    used = 0;
    const source = "DECLARE @x int = 10; SET NOCOUNT ON; UPDATE Orders SET Price = 77; SELECT Id FROM Orders WHERE Id = @x";
    s.runner.start(&s.conn, source, .{ .buffers = s.memory.buffers(), .preview = true });
    while (!try drive(&s.runner, &s.conn)) {}
    try expectText(source, "ok\nasks f t\nok\n");
    // Its SET options end with it.
    try case("SELECT COUNT(*) FROM Orders WHERE Price = 77", "0\n(1)\n");
    // Names nobody declared become the engine's parameters.
    s.runner.start(&s.conn, "SELECT Name FROM Orders WHERE Id = @id AND Name = @n AND Id <> @ID", .{ .buffers = s.memory.buffers(), .undeclared = true });
    while (true) switch (try s.runner.next(&s.conn, &s.scratch, &s.result)) {
        .statement => |told| {
            try check(std.mem.indexOf(u8, told.text, "$1") != null and std.mem.indexOf(u8, told.text, "$2") != null and std.mem.indexOf(u8, told.text, "$3") == null);
            break;
        },
        .failure, .finished => return error.TsqlContractFailed,
        else => {},
    };
    try check(s.runner.undeclared_count == 2 and std.mem.eql(u8, s.runner.undeclaredName(1), "id") and std.mem.eql(u8, s.runner.undeclaredName(2), "n"));
    s.runner.cancel(&s.conn);
}

fn transactions() !void {
    try case("BEGIN TRAN; BEGIN TRAN; SELECT @@TRANCOUNT; COMMIT; SELECT @@TRANCOUNT; ROLLBACK; SELECT @@TRANCOUNT", "2\n(1)\n1\n(1)\n0\n(1)\n");
    try case("COMMIT", "!3902 The COMMIT TRANSACTION request has no corresponding BEGIN TRANSACTION.\n");
    try case("CREATE TABLE tx (id int PRIMARY KEY)", "ok\n");
    // XACT_ABORT OFF: the failed statement undoes itself only.
    try case("BEGIN TRAN; INSERT tx VALUES (1); INSERT tx VALUES (1); INSERT tx VALUES (2); COMMIT; SELECT COUNT(*) FROM tx", "(1)\n!2627 Violation of PRIMARY KEY constraint 'tx_pkey'. Cannot insert duplicate key in object 'dbo.tx'. The duplicate key value is (1).\n(1)\n2\n(1)\n");
    try case("SET XACT_ABORT ON; BEGIN TRAN; INSERT tx VALUES (3); INSERT tx VALUES (3); SELECT 1", "(1)\n!2627 Violation of PRIMARY KEY constraint 'tx_pkey'. Cannot insert duplicate key in object 'dbo.tx'. The duplicate key value is (3).\n");
    try case("SELECT @@TRANCOUNT, (SELECT COUNT(*) FROM tx)", "0|2\n(1)\n");
    try case("BEGIN TRY BEGIN TRAN; INSERT tx VALUES (1); COMMIT END TRY BEGIN CATCH SELECT XACT_STATE(); ROLLBACK; SELECT XACT_STATE() END CATCH; SET XACT_ABORT OFF", "-1\n(1)\n0\n(1)\n");
    try case("BEGIN TRAN; INSERT tx VALUES (5); SAVE TRAN sp; INSERT tx VALUES (6); ROLLBACK TRAN sp; COMMIT; SELECT id FROM tx WHERE id > 4", "(1)\n(1)\n5\n(1)\n");
}

/// A lock keeps a batch waiting in the middle; it goes on where it was.
fn waiting() !void {
    try case("BEGIN TRAN; UPDATE tx SET id = 50 WHERE id = 5", "(1)\n");
    used = 0;
    const source = "DECLARE @v int = 60; UPDATE tx SET id = @v WHERE id IN (5, 50); SELECT @@ROWCOUNT, @v";
    s.second.start(&s.other, source, .{ .buffers = s.second_memory.buffers() });
    var blocked = false;
    while (true) {
        const over = drive(&s.second, &s.other) catch |err| {
            if (err != error.WouldBlock or blocked) return err;
            blocked = true;
            break;
        };
        if (over) break;
    }
    try check(blocked);
    const kept = used;
    s.runner.start(&s.conn, "ROLLBACK", .{ .buffers = s.memory.buffers() });
    // The wire layer hears how the transaction ended.
    const ended = try s.runner.next(&s.conn, &s.scratch, &s.result);
    try check(ended == .transaction and ended.transaction);
    while (!try drive(&s.runner, &s.conn)) {}
    try check(used == kept);
    while (!try drive(&s.second, &s.other)) {}
    try expectText(source, "(1)\n1|60\n(1)\n");
}

/// The dialect is a batch's own: the same database answers PostgreSQL's
/// way right after it.
fn postgresUnchanged() !void {
    try s.other.execute("SELECT 'abc' = 'ABC', 5 / 2, length('ab  ')", &s.result);
    try check(!s.result.row(0)[0].boolean and s.result.row(0)[1].integer == 2 and s.result.row(0)[2].integer == 4);
    s.other.execute("SELECT getdate()", &s.result) catch |err| return check(err == error.UndefinedFunction);
    try check(false);
}

pub fn main(init: std.process.Init) !void {
    Raw.mem_init.initInPlaceWith(Session, s, .{});
    s.conn.store = &s.store;
    s.other.store = &s.store;
    s.store.wall_clock = &clock;
    try values();
    try controlFlow();
    try tablesAndData();
    try catalogViews();
    try procedures();
    try transactions();
    try waiting();
    try descriptions();
    try postgresUnchanged();
    if (differing != 0) return error.TsqlContractFailed;
    var buffer: [128]u8 = undefined;
    const report = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"tsql-dialect\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
