//! Native PostgreSQL JSON/JSONB operator fixtures; value and type checked.
const std = @import("std");
const sql = @import("sql");
const DB = sql.Database(.{ .tables=2, .columns=6, .rows_per_table=8, .text_bytes=1024, .expr_nodes=512, .json_depth=16 });
var db: DB = .{};
var result: DB.Result = .{};
var assertions: usize = 0;
const Kind = enum { json, jsonb, text };
fn check(ok: bool) !void { assertions += 1; if (!ok) return error.JsonOperatorContractFailed; }
fn row(source: []const u8, wanted: ?[]const u8, ty: Kind) !void {
    db.execute(source, &result) catch |err| { std.debug.print("{s}: {s}\n", .{source,@errorName(err)}); return err; };
    try check(result.row_count==1 and result.column_count==1);
    try check(std.mem.eql(u8,result.column_names[0].slice(),"value"));
    try check(switch(ty){ .json=>result.column_types[0]==.json, .jsonb=>result.column_types[0]==.jsonb, .text=>result.column_types[0]==.text });
    const cell=&result.row(0)[0];
    if(wanted) |expected| {
        try check(cell.*!=.null_value);
        var buffer:[DB.Io.format_bytes]u8=undefined;
        const got=try DB.Io.format(cell,false,&db.session,&buffer);
        if(!std.mem.eql(u8,got,expected)) std.debug.print("{s}\n got {s}\n expected {s}\n",.{source,got,expected});
        try check(std.mem.eql(u8,got,expected));
    } else try check(cell.*==.null_value);
    try check(db.usage().transactions==0 and db.usage().pending_versions==0);
}
fn rejects(source: []const u8, wanted: anyerror) !void {
    if(db.execute(source,&result)) |_| { std.debug.print("accepted: {s}\n",.{source});return error.InvalidSqlAccepted; } else |err| {
        if(err!=wanted) std.debug.print("{s}: got {s}, expected {s}\n",.{source,@errorName(err),@errorName(wanted)});
        try check(err==wanted);
    }
    try check(db.usage().transactions==0 and db.usage().pending_versions==0);
}
fn cancel(_: ?*anyopaque) sql.Error!void { return error.QueryCanceled; }
fn resources() !void {
    const doc = "{" ++ "\"x\":1," ** 35 ++ "\"y\":2}";
    var control: sql.ExecutionControl = .{ .max_work = 64 };
    db.session.control = &control;
    defer db.session.control = null;
    try rejects("SELECT '" ++ doc ++ "'::jsonb", error.QueryWorkLimit);
    control.reset(0); control.poll=cancel;
    try rejects("SELECT '{\"a\":1}'::jsonb", error.QueryCanceled);
    db.session.control=null;
    try db.execute("CREATE TABLE docs (id INTEGER PRIMARY KEY, doc JSONB)",&result);
    try db.execute("INSERT INTO docs VALUES (1,'{\"a\":1}'),(2,'{\"a\":1}')",&result);
    const update = "UPDATE docs SET doc = doc || '{\"b\":2}'";
    control.poll=null;control.reset(0);db.session.control=&control;
    try db.execute(update,&result);
    const work = control.used;
    db.session.control=null;
    try db.execute("UPDATE docs SET doc = '{\"a\":1}'",&result);
    // Fail at every charged work boundary, including after an earlier row
    // has changed. No failed statement may expose a partial write.
    var limit:u64=1;
    while(limit<work) : (limit+=1) {
        control.reset(limit);db.session.control=&control;
        try rejects(update,error.QueryWorkLimit);
        db.session.control=null;
        try row("SELECT doc AS value FROM docs WHERE id=1", "{\"a\": 1}", .jsonb);
        try row("SELECT doc AS value FROM docs WHERE id=2", "{\"a\": 1}", .jsonb);
    }
    // Concatenation must not create values deeper than replay accepts.
    try rejects("SELECT '" ++ "{\"a\":" ** 15 ++ "{}" ++ "}" ** 15 ++ "'::jsonb || '[]'::jsonb", error.StatementTooComplex);
}
pub fn main() !void {
    try resources();
    try row("SELECT ('{}'::jsonb || '{}'::jsonb) AS value", "{}", .jsonb);
    try row("SELECT ('{}'::jsonb || '[]'::jsonb) AS value", "[{}]", .jsonb);
    try row("SELECT ('{}'::jsonb || 'null'::jsonb) AS value", "[{}, null]", .jsonb);
    try row("SELECT ('{}'::jsonb || '1'::jsonb) AS value", "[{}, 1]", .jsonb);
    try row("SELECT ('{}'::jsonb || 'true'::jsonb) AS value", "[{}, true]", .jsonb);
    try row("SELECT ('{}'::jsonb || '\"s\"'::jsonb) AS value", "[{}, \"s\"]", .jsonb);
    try row("SELECT ('{}'::jsonb || '{\"a\":1}'::jsonb) AS value", "{\"a\": 1}", .jsonb);
    try row("SELECT ('{}'::jsonb || '[1,2]'::jsonb) AS value", "[{}, 1, 2]", .jsonb);
    try row("SELECT ('{}'::jsonb || '{\"a\":{\"x\":1}}'::jsonb) AS value", "{\"a\": {\"x\": 1}}", .jsonb);
    try row("SELECT ('[]'::jsonb || '{}'::jsonb) AS value", "[{}]", .jsonb);
    try row("SELECT ('[]'::jsonb || '[]'::jsonb) AS value", "[]", .jsonb);
    try row("SELECT ('[]'::jsonb || 'null'::jsonb) AS value", "[null]", .jsonb);
    try row("SELECT ('[]'::jsonb || '1'::jsonb) AS value", "[1]", .jsonb);
    try row("SELECT ('[]'::jsonb || 'true'::jsonb) AS value", "[true]", .jsonb);
    try row("SELECT ('[]'::jsonb || '\"s\"'::jsonb) AS value", "[\"s\"]", .jsonb);
    try row("SELECT ('[]'::jsonb || '{\"a\":1}'::jsonb) AS value", "[{\"a\": 1}]", .jsonb);
    try row("SELECT ('[]'::jsonb || '[1,2]'::jsonb) AS value", "[1, 2]", .jsonb);
    try row("SELECT ('[]'::jsonb || '{\"a\":{\"x\":1}}'::jsonb) AS value", "[{\"a\": {\"x\": 1}}]", .jsonb);
    try row("SELECT ('null'::jsonb || '{}'::jsonb) AS value", "[null, {}]", .jsonb);
    try row("SELECT ('null'::jsonb || '[]'::jsonb) AS value", "[null]", .jsonb);
    try row("SELECT ('null'::jsonb || 'null'::jsonb) AS value", "[null, null]", .jsonb);
    try row("SELECT ('null'::jsonb || '1'::jsonb) AS value", "[null, 1]", .jsonb);
    try row("SELECT ('null'::jsonb || 'true'::jsonb) AS value", "[null, true]", .jsonb);
    try row("SELECT ('null'::jsonb || '\"s\"'::jsonb) AS value", "[null, \"s\"]", .jsonb);
    try row("SELECT ('null'::jsonb || '{\"a\":1}'::jsonb) AS value", "[null, {\"a\": 1}]", .jsonb);
    try row("SELECT ('null'::jsonb || '[1,2]'::jsonb) AS value", "[null, 1, 2]", .jsonb);
    try row("SELECT ('null'::jsonb || '{\"a\":{\"x\":1}}'::jsonb) AS value", "[null, {\"a\": {\"x\": 1}}]", .jsonb);
    try row("SELECT ('1'::jsonb || '{}'::jsonb) AS value", "[1, {}]", .jsonb);
    try row("SELECT ('1'::jsonb || '[]'::jsonb) AS value", "[1]", .jsonb);
    try row("SELECT ('1'::jsonb || 'null'::jsonb) AS value", "[1, null]", .jsonb);
    try row("SELECT ('1'::jsonb || '1'::jsonb) AS value", "[1, 1]", .jsonb);
    try row("SELECT ('1'::jsonb || 'true'::jsonb) AS value", "[1, true]", .jsonb);
    try row("SELECT ('1'::jsonb || '\"s\"'::jsonb) AS value", "[1, \"s\"]", .jsonb);
    try row("SELECT ('1'::jsonb || '{\"a\":1}'::jsonb) AS value", "[1, {\"a\": 1}]", .jsonb);
    try row("SELECT ('1'::jsonb || '[1,2]'::jsonb) AS value", "[1, 1, 2]", .jsonb);
    try row("SELECT ('1'::jsonb || '{\"a\":{\"x\":1}}'::jsonb) AS value", "[1, {\"a\": {\"x\": 1}}]", .jsonb);
    try row("SELECT ('true'::jsonb || '{}'::jsonb) AS value", "[true, {}]", .jsonb);
    try row("SELECT ('true'::jsonb || '[]'::jsonb) AS value", "[true]", .jsonb);
    try row("SELECT ('true'::jsonb || 'null'::jsonb) AS value", "[true, null]", .jsonb);
    try row("SELECT ('true'::jsonb || '1'::jsonb) AS value", "[true, 1]", .jsonb);
    try row("SELECT ('true'::jsonb || 'true'::jsonb) AS value", "[true, true]", .jsonb);
    try row("SELECT ('true'::jsonb || '\"s\"'::jsonb) AS value", "[true, \"s\"]", .jsonb);
    try row("SELECT ('true'::jsonb || '{\"a\":1}'::jsonb) AS value", "[true, {\"a\": 1}]", .jsonb);
    try row("SELECT ('true'::jsonb || '[1,2]'::jsonb) AS value", "[true, 1, 2]", .jsonb);
    try row("SELECT ('true'::jsonb || '{\"a\":{\"x\":1}}'::jsonb) AS value", "[true, {\"a\": {\"x\": 1}}]", .jsonb);
    try row("SELECT ('\"s\"'::jsonb || '{}'::jsonb) AS value", "[\"s\", {}]", .jsonb);
    try row("SELECT ('\"s\"'::jsonb || '[]'::jsonb) AS value", "[\"s\"]", .jsonb);
    try row("SELECT ('\"s\"'::jsonb || 'null'::jsonb) AS value", "[\"s\", null]", .jsonb);
    try row("SELECT ('\"s\"'::jsonb || '1'::jsonb) AS value", "[\"s\", 1]", .jsonb);
    try row("SELECT ('\"s\"'::jsonb || 'true'::jsonb) AS value", "[\"s\", true]", .jsonb);
    try row("SELECT ('\"s\"'::jsonb || '\"s\"'::jsonb) AS value", "[\"s\", \"s\"]", .jsonb);
    try row("SELECT ('\"s\"'::jsonb || '{\"a\":1}'::jsonb) AS value", "[\"s\", {\"a\": 1}]", .jsonb);
    try row("SELECT ('\"s\"'::jsonb || '[1,2]'::jsonb) AS value", "[\"s\", 1, 2]", .jsonb);
    try row("SELECT ('\"s\"'::jsonb || '{\"a\":{\"x\":1}}'::jsonb) AS value", "[\"s\", {\"a\": {\"x\": 1}}]", .jsonb);
    try row("SELECT ('{\"a\":1}'::jsonb || '{}'::jsonb) AS value", "{\"a\": 1}", .jsonb);
    try row("SELECT ('{\"a\":1}'::jsonb || '[]'::jsonb) AS value", "[{\"a\": 1}]", .jsonb);
    try row("SELECT ('{\"a\":1}'::jsonb || 'null'::jsonb) AS value", "[{\"a\": 1}, null]", .jsonb);
    try row("SELECT ('{\"a\":1}'::jsonb || '1'::jsonb) AS value", "[{\"a\": 1}, 1]", .jsonb);
    try row("SELECT ('{\"a\":1}'::jsonb || 'true'::jsonb) AS value", "[{\"a\": 1}, true]", .jsonb);
    try row("SELECT ('{\"a\":1}'::jsonb || '\"s\"'::jsonb) AS value", "[{\"a\": 1}, \"s\"]", .jsonb);
    try row("SELECT ('{\"a\":1}'::jsonb || '{\"a\":1}'::jsonb) AS value", "{\"a\": 1}", .jsonb);
    try row("SELECT ('{\"a\":1}'::jsonb || '[1,2]'::jsonb) AS value", "[{\"a\": 1}, 1, 2]", .jsonb);
    try row("SELECT ('{\"a\":1}'::jsonb || '{\"a\":{\"x\":1}}'::jsonb) AS value", "{\"a\": {\"x\": 1}}", .jsonb);
    try row("SELECT ('[1,2]'::jsonb || '{}'::jsonb) AS value", "[1, 2, {}]", .jsonb);
    try row("SELECT ('[1,2]'::jsonb || '[]'::jsonb) AS value", "[1, 2]", .jsonb);
    try row("SELECT ('[1,2]'::jsonb || 'null'::jsonb) AS value", "[1, 2, null]", .jsonb);
    try row("SELECT ('[1,2]'::jsonb || '1'::jsonb) AS value", "[1, 2, 1]", .jsonb);
    try row("SELECT ('[1,2]'::jsonb || 'true'::jsonb) AS value", "[1, 2, true]", .jsonb);
    try row("SELECT ('[1,2]'::jsonb || '\"s\"'::jsonb) AS value", "[1, 2, \"s\"]", .jsonb);
    try row("SELECT ('[1,2]'::jsonb || '{\"a\":1}'::jsonb) AS value", "[1, 2, {\"a\": 1}]", .jsonb);
    try row("SELECT ('[1,2]'::jsonb || '[1,2]'::jsonb) AS value", "[1, 2, 1, 2]", .jsonb);
    try row("SELECT ('[1,2]'::jsonb || '{\"a\":{\"x\":1}}'::jsonb) AS value", "[1, 2, {\"a\": {\"x\": 1}}]", .jsonb);
    try row("SELECT ('{\"a\":{\"x\":1}}'::jsonb || '{}'::jsonb) AS value", "{\"a\": {\"x\": 1}}", .jsonb);
    try row("SELECT ('{\"a\":{\"x\":1}}'::jsonb || '[]'::jsonb) AS value", "[{\"a\": {\"x\": 1}}]", .jsonb);
    try row("SELECT ('{\"a\":{\"x\":1}}'::jsonb || 'null'::jsonb) AS value", "[{\"a\": {\"x\": 1}}, null]", .jsonb);
    try row("SELECT ('{\"a\":{\"x\":1}}'::jsonb || '1'::jsonb) AS value", "[{\"a\": {\"x\": 1}}, 1]", .jsonb);
    try row("SELECT ('{\"a\":{\"x\":1}}'::jsonb || 'true'::jsonb) AS value", "[{\"a\": {\"x\": 1}}, true]", .jsonb);
    try row("SELECT ('{\"a\":{\"x\":1}}'::jsonb || '\"s\"'::jsonb) AS value", "[{\"a\": {\"x\": 1}}, \"s\"]", .jsonb);
    try row("SELECT ('{\"a\":{\"x\":1}}'::jsonb || '{\"a\":1}'::jsonb) AS value", "{\"a\": 1}", .jsonb);
    try row("SELECT ('{\"a\":{\"x\":1}}'::jsonb || '[1,2]'::jsonb) AS value", "[{\"a\": {\"x\": 1}}, 1, 2]", .jsonb);
    try row("SELECT ('{\"a\":{\"x\":1}}'::jsonb || '{\"a\":{\"x\":1}}'::jsonb) AS value", "{\"a\": {\"x\": 1}}", .jsonb);
    try row("SELECT ('{\"aa\":1,\"b\":2,\"a\":3}'::jsonb || '{\"a\":4,\"b\":null,\"z\":9}'::jsonb) AS value", "{\"a\": 4, \"b\": null, \"z\": 9, \"aa\": 1}", .jsonb);
    try row("SELECT ('{\"a\":{\"x\":1}}'::jsonb || '{\"a\":{\"y\":2}}'::jsonb) AS value", "{\"a\": {\"y\": 2}}", .jsonb);
    try row("SELECT ('{\"a\":1}'::jsonb || '{\"b\":2}') AS value", "{\"a\": 1, \"b\": 2}", .jsonb);
    try row("SELECT ('{\"a\":1}' || '{\"b\":2}'::jsonb) AS value", "{\"a\": 1, \"b\": 2}", .jsonb);
    try row("SELECT ('1'::jsonb || 'x'::text) AS value", "1x", .text);
    try row("SELECT ('x'::text || '1'::jsonb) AS value", "x1", .text);
    try row("SELECT (NULL::jsonb || '{}'::jsonb) AS value", null, .jsonb);
    try row("SELECT ('{}'::jsonb || NULL) AS value", null, .jsonb);
    try rejects("SELECT ('{}'::jsonb || 1) AS value", error.UndefinedFunction);
    try rejects("SELECT (1 || '{}'::jsonb) AS value", error.UndefinedFunction);
    try rejects("SELECT ('{}'::jsonb || 'not json') AS value", error.InvalidTextRepresentation);
    try rejects("SELECT ('{\"a\":1}'::json @> '{}'::json) AS value", error.UndefinedFunction);
    try row("SELECT (' { \"b\" : 2, \"a\" : 1, \"a\" : 3 } '::json -> 'a') AS value", "3", .json);
    try row("SELECT (' { \"b\" : 2, \"a\" : 1, \"a\" : 3 } '::json ->> 'a') AS value", "3", .text);
    try row("SELECT (' { \"b\" : 2, \"a\" : 1, \"a\" : 3 } '::json -> 0) AS value", null, .json);
    try row("SELECT (' { \"b\" : 2, \"a\" : 1, \"a\" : 3 } '::json -> -1) AS value", null, .json);
    try row("SELECT (' { \"b\" : 2, \"a\" : 1, \"a\" : 3 } '::json ->> 1) AS value", null, .text);
    try row("SELECT (' { \"b\" : 2, \"a\" : 1, \"a\" : 3 } '::json #> '{}') AS value", "{ \"b\" : 2, \"a\" : 1, \"a\" : 3 }", .json);
    try row("SELECT (' { \"b\" : 2, \"a\" : 1, \"a\" : 3 } '::json #>> '{}') AS value", "{ \"b\" : 2, \"a\" : 1, \"a\" : 3 }", .text);
    try row("SELECT (' { \"b\" : 2, \"a\" : 1, \"a\" : 3 } '::json #> '{a,b,1}') AS value", null, .json);
    try row("SELECT (' { \"b\" : 2, \"a\" : 1, \"a\" : 3 } '::json #>> '{a,b,1,x}') AS value", null, .text);
    try row("SELECT ('[ 1, 2.50, { \"x\" : true } ]'::json -> 'a') AS value", null, .json);
    try row("SELECT ('[ 1, 2.50, { \"x\" : true } ]'::json ->> 'a') AS value", null, .text);
    try row("SELECT ('[ 1, 2.50, { \"x\" : true } ]'::json -> 0) AS value", "1", .json);
    try row("SELECT ('[ 1, 2.50, { \"x\" : true } ]'::json -> -1) AS value", "{ \"x\" : true }", .json);
    try row("SELECT ('[ 1, 2.50, { \"x\" : true } ]'::json ->> 1) AS value", "2.50", .text);
    try row("SELECT ('[ 1, 2.50, { \"x\" : true } ]'::json #> '{}') AS value", "[ 1, 2.50, { \"x\" : true } ]", .json);
    try row("SELECT ('[ 1, 2.50, { \"x\" : true } ]'::json #>> '{}') AS value", "[ 1, 2.50, { \"x\" : true } ]", .text);
    try row("SELECT ('[ 1, 2.50, { \"x\" : true } ]'::json #> '{a,b,1}') AS value", null, .json);
    try row("SELECT ('[ 1, 2.50, { \"x\" : true } ]'::json #>> '{a,b,1,x}') AS value", null, .text);
    try row("SELECT ('{\"a\":null,\"b\":\"a\\tb\",\"c\":\"\\u00e9\"}'::json -> 'a') AS value", "null", .json);
    try row("SELECT ('{\"a\":null,\"b\":\"a\\tb\",\"c\":\"\\u00e9\"}'::json ->> 'a') AS value", null, .text);
    try row("SELECT ('{\"a\":null,\"b\":\"a\\tb\",\"c\":\"\\u00e9\"}'::json -> 0) AS value", null, .json);
    try row("SELECT ('{\"a\":null,\"b\":\"a\\tb\",\"c\":\"\\u00e9\"}'::json -> -1) AS value", null, .json);
    try row("SELECT ('{\"a\":null,\"b\":\"a\\tb\",\"c\":\"\\u00e9\"}'::json ->> 1) AS value", null, .text);
    try row("SELECT ('{\"a\":null,\"b\":\"a\\tb\",\"c\":\"\\u00e9\"}'::json #> '{}') AS value", "{\"a\":null,\"b\":\"a\\tb\",\"c\":\"\\u00e9\"}", .json);
    try row("SELECT ('{\"a\":null,\"b\":\"a\\tb\",\"c\":\"\\u00e9\"}'::json #>> '{}') AS value", "{\"a\":null,\"b\":\"a\\tb\",\"c\":\"\\u00e9\"}", .text);
    try row("SELECT ('{\"a\":null,\"b\":\"a\\tb\",\"c\":\"\\u00e9\"}'::json #> '{a,b,1}') AS value", null, .json);
    try row("SELECT ('{\"a\":null,\"b\":\"a\\tb\",\"c\":\"\\u00e9\"}'::json #>> '{a,b,1,x}') AS value", null, .text);
    try row("SELECT ('1'::json -> 'a') AS value", null, .json);
    try row("SELECT ('1'::json ->> 'a') AS value", null, .text);
    try row("SELECT ('1'::json -> 0) AS value", null, .json);
    try row("SELECT ('1'::json -> -1) AS value", null, .json);
    try row("SELECT ('1'::json ->> 1) AS value", null, .text);
    try row("SELECT ('1'::json #> '{}') AS value", "1", .json);
    try row("SELECT ('1'::json #>> '{}') AS value", "1", .text);
    try row("SELECT ('1'::json #> '{a,b,1}') AS value", null, .json);
    try row("SELECT ('1'::json #>> '{a,b,1,x}') AS value", null, .text);
    try row("SELECT ('null'::json -> 'a') AS value", null, .json);
    try row("SELECT ('null'::json ->> 'a') AS value", null, .text);
    try row("SELECT ('null'::json -> 0) AS value", null, .json);
    try row("SELECT ('null'::json -> -1) AS value", null, .json);
    try row("SELECT ('null'::json ->> 1) AS value", null, .text);
    try row("SELECT ('null'::json #> '{}') AS value", "null", .json);
    try row("SELECT ('null'::json #>> '{}') AS value", null, .text);
    try row("SELECT ('null'::json #> '{a,b,1}') AS value", null, .json);
    try row("SELECT ('null'::json #>> '{a,b,1,x}') AS value", null, .text);
    try row("SELECT ('\"hello\"'::json -> 'a') AS value", null, .json);
    try row("SELECT ('\"hello\"'::json ->> 'a') AS value", null, .text);
    try row("SELECT ('\"hello\"'::json -> 0) AS value", null, .json);
    try row("SELECT ('\"hello\"'::json -> -1) AS value", null, .json);
    try row("SELECT ('\"hello\"'::json ->> 1) AS value", null, .text);
    try row("SELECT ('\"hello\"'::json #> '{}') AS value", "\"hello\"", .json);
    try row("SELECT ('\"hello\"'::json #>> '{}') AS value", "hello", .text);
    try row("SELECT ('\"hello\"'::json #> '{a,b,1}') AS value", null, .json);
    try row("SELECT ('\"hello\"'::json #>> '{a,b,1,x}') AS value", null, .text);
    try row("SELECT ('{\"a\":{\"b\":[1,{ \"x\":2.50 }]}}'::json -> 'a') AS value", "{\"b\":[1,{ \"x\":2.50 }]}", .json);
    try row("SELECT ('{\"a\":{\"b\":[1,{ \"x\":2.50 }]}}'::json ->> 'a') AS value", "{\"b\":[1,{ \"x\":2.50 }]}", .text);
    try row("SELECT ('{\"a\":{\"b\":[1,{ \"x\":2.50 }]}}'::json -> 0) AS value", null, .json);
    try row("SELECT ('{\"a\":{\"b\":[1,{ \"x\":2.50 }]}}'::json -> -1) AS value", null, .json);
    try row("SELECT ('{\"a\":{\"b\":[1,{ \"x\":2.50 }]}}'::json ->> 1) AS value", null, .text);
    try row("SELECT ('{\"a\":{\"b\":[1,{ \"x\":2.50 }]}}'::json #> '{}') AS value", "{\"a\":{\"b\":[1,{ \"x\":2.50 }]}}", .json);
    try row("SELECT ('{\"a\":{\"b\":[1,{ \"x\":2.50 }]}}'::json #>> '{}') AS value", "{\"a\":{\"b\":[1,{ \"x\":2.50 }]}}", .text);
    try row("SELECT ('{\"a\":{\"b\":[1,{ \"x\":2.50 }]}}'::json #> '{a,b,1}') AS value", "{ \"x\":2.50 }", .json);
    try row("SELECT ('{\"a\":{\"b\":[1,{ \"x\":2.50 }]}}'::json #>> '{a,b,1,x}') AS value", "2.50", .text);
    try row("SELECT ('{\"\\u0061\":1,\"a\":2}'::json -> 'a') AS value", "2", .json);
    try row("SELECT ('{\"\\u0061\":1,\"a\":2}'::json ->> 'a') AS value", "2", .text);
    try row("SELECT ('{\"\\u0061\":1,\"a\":2}'::json -> 0) AS value", null, .json);
    try row("SELECT ('{\"\\u0061\":1,\"a\":2}'::json -> -1) AS value", null, .json);
    try row("SELECT ('{\"\\u0061\":1,\"a\":2}'::json ->> 1) AS value", null, .text);
    try row("SELECT ('{\"\\u0061\":1,\"a\":2}'::json #> '{}') AS value", "{\"\\u0061\":1,\"a\":2}", .json);
    try row("SELECT ('{\"\\u0061\":1,\"a\":2}'::json #>> '{}') AS value", "{\"\\u0061\":1,\"a\":2}", .text);
    try row("SELECT ('{\"\\u0061\":1,\"a\":2}'::json #> '{a,b,1}') AS value", null, .json);
    try row("SELECT ('{\"\\u0061\":1,\"a\":2}'::json #>> '{a,b,1,x}') AS value", null, .text);
    try rejects("SELECT ('{\"bad\":\"\\ud800\",\"a\":1}'::json -> 'a') AS value", error.InvalidTextRepresentation);
    try rejects("SELECT ('{\"bad\":\"\\ud800\",\"a\":1}'::json ->> 'a') AS value", error.InvalidTextRepresentation);
    try rejects("SELECT ('{\"bad\":\"\\ud800\",\"a\":1}'::json -> 0) AS value", error.InvalidTextRepresentation);
    try rejects("SELECT ('{\"bad\":\"\\ud800\",\"a\":1}'::json -> -1) AS value", error.InvalidTextRepresentation);
    try rejects("SELECT ('{\"bad\":\"\\ud800\",\"a\":1}'::json ->> 1) AS value", error.InvalidTextRepresentation);
    try rejects("SELECT ('{\"bad\":\"\\ud800\",\"a\":1}'::json #> '{}') AS value", error.InvalidTextRepresentation);
    try rejects("SELECT ('{\"bad\":\"\\ud800\",\"a\":1}'::json #>> '{}') AS value", error.InvalidTextRepresentation);
    try rejects("SELECT ('{\"bad\":\"\\ud800\",\"a\":1}'::json #> '{a,b,1}') AS value", error.InvalidTextRepresentation);
    try rejects("SELECT ('{\"bad\":\"\\ud800\",\"a\":1}'::json #>> '{a,b,1,x}') AS value", error.InvalidTextRepresentation);
    try rejects("SELECT ('{\"bad\":\"\\u0000\",\"a\":1}'::json -> 'a') AS value", error.UntranslatableCharacter);
    try rejects("SELECT ('{\"bad\":\"\\u0000\",\"a\":1}'::json ->> 'a') AS value", error.UntranslatableCharacter);
    try rejects("SELECT ('{\"bad\":\"\\u0000\",\"a\":1}'::json -> 0) AS value", error.UntranslatableCharacter);
    try rejects("SELECT ('{\"bad\":\"\\u0000\",\"a\":1}'::json -> -1) AS value", error.UntranslatableCharacter);
    try rejects("SELECT ('{\"bad\":\"\\u0000\",\"a\":1}'::json ->> 1) AS value", error.UntranslatableCharacter);
    try rejects("SELECT ('{\"bad\":\"\\u0000\",\"a\":1}'::json #> '{}') AS value", error.UntranslatableCharacter);
    try rejects("SELECT ('{\"bad\":\"\\u0000\",\"a\":1}'::json #>> '{}') AS value", error.UntranslatableCharacter);
    try rejects("SELECT ('{\"bad\":\"\\u0000\",\"a\":1}'::json #> '{a,b,1}') AS value", error.UntranslatableCharacter);
    try rejects("SELECT ('{\"bad\":\"\\u0000\",\"a\":1}'::json #>> '{a,b,1,x}') AS value", error.UntranslatableCharacter);
    try rejects("SELECT ('{\"bad\":\"\\ud800\",\"a\":1}'::json ->> 'bad' ) AS value", error.InvalidTextRepresentation);
    try rejects("SELECT ('{\"bad\":\"\\u0000\",\"a\":1}'::json ->> 'bad' ) AS value", error.UntranslatableCharacter);
    try row("SELECT (NULL::json -> 'a') AS value", null, .json);
    try row("SELECT ('{}'::json -> NULL::text) AS value", null, .json);
    try rejects("SELECT ('{}'::json -> 1::bigint) AS value", error.UndefinedFunction);
    try rejects("SELECT ('{}'::jsonb -> 1::bigint) AS value", error.UndefinedFunction);
    try row("SELECT ('[10,20]'::json #> '{+1}') AS value", "20", .json);
    try row("SELECT ('[10,20]'::jsonb #> '{+1}') AS value", "20", .jsonb);
    try row("SELECT ('[10,20]'::json #> '{ 1}') AS value", "20", .json);
    try row("SELECT ('[10,20]'::jsonb #> '{ 1}') AS value", "20", .jsonb);
    try row("SELECT ('1'::jsonb -> 0) AS value", "1", .jsonb);
    try row("SELECT ('1'::jsonb #> '{0}') AS value", null, .jsonb);
    try row("SELECT ('1'::jsonb #> '{}') AS value", "1", .jsonb);
    try row("SELECT ('[1]'::jsonb #> '{0,0}') AS value", null, .jsonb);
    try row("SELECT ('1'::json -> 0) AS value", null, .json);
    try row("SELECT ('1'::json #> '{0}') AS value", null, .json);
    try row("SELECT ('\"\\ud800\"'::json) AS value", "\"\\ud800\"", .json);
    try row("SELECT ('\"\\u0000\"'::json) AS value", "\"\\u0000\"", .json);
    try regressionLane();
    std.debug.print("{{\"suite\":\"json-operators\",\"pass\":true,\"assertions\":{d}}}\n",.{assertions});
}

/// `source` fails with `wanted` and PostgreSQL's message (DETAIL, HINT).
fn fails(source: []const u8, wanted: anyerror, message: []const u8, detail: ?[]const u8, hint: ?[]const u8) !void {
    try rejects(source, wanted);
    const report = db.errorReport(wanted);
    for ([_]?[]const u8{ message, detail, hint }, 0..) |text, field| {
        const want = text orelse continue;
        const got = if (report) |r| switch (field) {
            0 => r.text(.message),
            1 => r.text(.detail),
            else => r.text(.hint),
        } else "";
        if (!std.mem.eql(u8, got, want)) std.debug.print("{s}: field {d} \"{s}\", expected \"{s}\"\n", .{ source, field, got, want });
        try check(std.mem.eql(u8, got, want));
    }
}

/// PostgreSQL 18 json / jsonb / jsonpath regression behavior (json lane).
fn regressionLane() !void {
    // jsonb subscripts (jsonb_subscript_fetch / _assign diagnostics).
    try fails("SELECT ('[1, \"2\", null]'::jsonb)[1:2]", error.TypeMismatch, "jsonb subscript does not support slices", null, null);
    try fails("SELECT ('[1, \"2\", null]'::jsonb)[1.0]", error.TypeMismatch, "subscript type numeric is not supported", null, "jsonb subscript must be coercible to either integer or text.");
    try db.execute("CREATE TABLE jsub (id int, j jsonb)", &result);
    try db.execute("INSERT INTO jsub VALUES (1, '[0, 1]'), (2, '{\"a\": 1}')", &result);
    try fails("UPDATE jsub SET j[NULL] = '1'", error.NullValueNotAllowed, "jsonb subscript in assignment must not be null", null, null);
    try fails("UPDATE jsub SET j[-8] = '1' WHERE id = 1", error.InvalidParameterValue, "path element at position 1 is out of range: -8", null, null);
    try fails("UPDATE jsub SET j['a']['b'] = '1' WHERE id = 2", error.InvalidParameterValue, "cannot replace existing key", "The path assumes key is a composite object, but it is a scalar value.", null);
    try db.execute("DROP TABLE jsub", &result);
    // populate_array: the shape of a JSON array value of an array field.
    try fails("SELECT * FROM jsonb_to_record('{\"ia\": [[1], 2]}') AS x(ia int[])", error.InvalidTextRepresentation, "expected JSON array", null, "See the array element [1] of key \"ia\".");
    try fails("SELECT * FROM json_to_record('{\"ia\": [[1, 2], 3]}') AS x(ia int[])", error.InvalidTextRepresentation, "expected JSON array", null, "See the array element [1] of key \"ia\".");
    try fails("SELECT * FROM jsonb_to_record('{\"ia\": [[1], [2, 3]]}') AS x(ia int[])", error.InvalidTextRepresentation, "malformed JSON array", "Multidimensional arrays must have sub-arrays with matching dimensions.", null);
    try fails("SELECT * FROM jsonb_to_record('{\"ia\": 5}') AS x(ia int[])", error.InvalidTextRepresentation, "expected JSON array", null, "See the value of key \"ia\".");
    try row("SELECT ia::text AS value FROM jsonb_to_record('{\"ia\": [[], []]}') AS x(ia int[])", "{}", .text);
    try row("SELECT ia::text AS value FROM json_to_record('{\"ia\": [[1, 2], [null, 4]]}') AS x(ia int[])", "{{1,2},{NULL,4}}", .text);
    // json[b]_populate_record[set] in a select list: composite values.
    try db.execute("CREATE TYPE jpair AS (x int, y text)", &result);
    try row("SELECT jsonb_populate_record(null::jpair, '{\"x\": 0, \"y\": 1}')::text AS value", "(0,1)", .text);
    try row("SELECT json_populate_record(row(5,'a')::jpair, '{\"x\": 2}')::text AS value", "(2,a)", .text);
    try row("SELECT (jsonb_populate_record(null::jpair, '{\"x\": 7}')).x::text AS value", "7", .text);
    try row("SELECT count(*)::text AS value FROM (SELECT jsonb_populate_recordset(null::jpair, '[{\"x\": 0}, {\"y\": \"q\"}]')) s", "2", .text);
    try fails("SELECT jsonb_populate_record(null::record, '{\"x\": 0}')", error.UnsupportedStatement, "could not determine row type for result of jsonb_populate_record", null, "Provide a non-null record argument, or call the function in the FROM clause using a column definition list.");
    // An anonymous record column: each row's own type (json.out).
    try row("SELECT string_agg(i::text || ' ' || p::text, ';' ORDER BY i) AS value FROM (SELECT i, json_populate_recordset(r, '[{\"f1\":\"10000\",\"f2\":\"20000\",\"f3\":\"30000\"}]') AS p FROM (VALUES (1, row(0,0)), (2, row(0,0,0)), (3, row(0,0))) v(i, r)) q", "1 (10000,20000);2 (10000,20000,30000);3 (10000,20000)", .text);
    try fails("SELECT jsonb_populate_record(r, '{\"x\": 0}') FROM (VALUES (row(1,2)), (NULL)) v(r)", error.UnsupportedStatement, "could not determine row type for result of jsonb_populate_record", null, "Provide a non-null record argument, or call the function in the FROM clause using a column definition list.");
    try db.execute("DROP TYPE jpair", &result);
    // Composite types with domain attributes: populate_record checks them.
    try db.execute("CREATE DOMAIN jdom_nn AS int NOT NULL", &result);
    try db.execute("CREATE DOMAIN jdom_a3 AS int[] CHECK(array_length(VALUE, 1) = 3)", &result);
    try db.execute("CREATE TYPE jdrec AS (i jdom_nn, a jdom_a3, t text)", &result);
    try row("SELECT i::text AS value FROM jsonb_populate_record(NULL::jdrec, '{\"i\": 12345}') q", "12345", .text);
    try row("SELECT a::text AS value FROM json_populate_record(NULL::jdrec, '{\"i\": 1, \"a\": [1, \"2\", null]}') q", "{1,2,NULL}", .text);
    try fails("SELECT i FROM json_populate_record(NULL::jdrec, '{\"x\": 43.2}') q", error.NotNullViolation, "domain jdom_nn does not allow null values", null, null);
    try fails("SELECT i FROM jsonb_populate_record(NULL::jdrec, '{\"i\": null}') q", error.NotNullViolation, "domain jdom_nn does not allow null values", null, null);
    try fails("SELECT a FROM jsonb_populate_record(NULL::jdrec, '{\"i\": 1, \"a\": [1, 2, 3, 4]}') q", error.CheckViolation, "value for domain jdom_a3 violates check constraint \"jdom_a3_check\"", null, null);
    try rejects("DROP DOMAIN jdom_nn", error.DependentObjects);
    // JSON_VALUE / JSON_QUERY RETURNING a domain.
    try db.execute("CREATE DOMAIN jqnn AS int NOT NULL", &result);
    try db.execute("CREATE DOMAIN jqc2 AS char(2) CHECK (VALUE NOT IN ('12'))", &result);
    try fails("SELECT JSON_VALUE(jsonb 'null', '$' RETURNING jqnn)", error.TypeMismatch, "could not coerce ON ERROR expression (NULL) to the RETURNING type", "domain jqnn does not allow null values", null);
    try fails("SELECT JSON_VALUE(jsonb 'null', '$' RETURNING jqnn ERROR ON ERROR)", error.NotNullViolation, "domain jqnn does not allow null values", null, null);
    try row("SELECT JSON_VALUE(jsonb '1', '$.a' RETURNING jqnn DEFAULT 2 ON EMPTY ERROR ON ERROR)::text AS value", "2", .text);
    try fails("SELECT JSON_VALUE(jsonb '1', '$.a' RETURNING jqnn DEFAULT NULL ON EMPTY ERROR ON ERROR)", error.NotNullViolation, "domain jqnn does not allow null values", null, null);
    try fails("SELECT JSON_QUERY(jsonb '{\"a\": 1}', '$.b' RETURNING jqnn)", error.TypeMismatch, "could not coerce ON EMPTY expression (NULL) to the RETURNING type", "domain jqnn does not allow null values", null);
    try row("SELECT JSON_QUERY(jsonb '{\"a\": 1}', '$.a' RETURNING jqnn)::text AS value", "1", .text);
    try row("SELECT JSON_VALUE(NULL::jsonb, 'strict $.a' RETURNING jqnn DEFAULT 1 ON ERROR)::text AS value", "1", .text);
    try fails("SELECT JSON_VALUE(jsonb '\"a\"', '$' RETURNING jqnn DEFAULT NULL ON ERROR)", error.TypeMismatch, "could not coerce ON ERROR expression (DEFAULT) to the RETURNING type", "domain jqnn does not allow null values", null);
    try row("SELECT JSON_VALUE(jsonb '12', '$' RETURNING jqc2)::text AS value", null, .text);
    try fails("SELECT JSON_VALUE(jsonb '123', '$' RETURNING jqc2 ERROR ON ERROR)", error.StringDataRightTruncation, "value too long for type character(2)", null, null);
    // JSON_SERIALIZE RETURNING a domain (sqljson.sql; round 14 close).
    try fails("SELECT JSON_SERIALIZE('123' RETURNING jqc2)", error.StringDataRightTruncation, "value too long for type character(2)", null, null);
    try fails("SELECT JSON_SERIALIZE('12' RETURNING jqc2)", error.CheckViolation, "value for domain jqc2 violates check constraint \"jqc2_check\"", null, null);
    try fails("SELECT JSON_VALUE(jsonb '[\"1\"]', '$[*]' RETURNING record)", error.UnsupportedStatement, "returning pseudo-types is not supported in SQL/JSON functions", null, null);
    // JSON_TABLE domain-typed columns.
    try db.execute("CREATE DOMAIN jqd0 AS int CHECK (VALUE <> 0)", &result);
    try fails("SELECT a FROM JSON_TABLE(jsonb '{\"a\":1}', '$' COLUMNS (a jqd0 EXISTS PATH '$.b'))", error.TypeMismatch, "could not coerce ON ERROR expression (FALSE) to the RETURNING type", "value for domain jqd0 violates check constraint \"jqd0_check\"", null);
    try fails("SELECT a FROM JSON_TABLE(jsonb '{\"a\":1}', '$' COLUMNS (a jqd0 EXISTS PATH '$.b' ERROR ON ERROR))", error.CheckViolation, "value for domain jqd0 violates check constraint \"jqd0_check\"", null, null);
    try row("SELECT a::text AS value FROM JSON_TABLE(jsonb '{\"a\":1}', '$' COLUMNS (a jqd0 EXISTS PATH '$.b' TRUE ON ERROR))", "1", .text);
    try row("SELECT a::text AS value FROM JSON_TABLE(jsonb '{\"a\":0}', '$' COLUMNS (a jqd0 PATH '$.a'))", null, .text);
    try row("SELECT a::text AS value FROM JSON_TABLE(jsonb '{\"a\":0}', '$' COLUMNS (a jqnn PATH '$.a'))", "0", .text);
    try fails("SELECT * FROM JSON_TABLE('{}', '$' COLUMNS (a int PATH '$.a' DEFAULT (0::jqd0 + 0) ON EMPTY))", error.TypeMismatch, "could not coerce ON EMPTY expression (DEFAULT) to the RETURNING type", "value for domain jqd0 violates check constraint \"jqd0_check\"", null);
    // Behavior validity and JSON_TABLE name errors.
    try fails("SELECT * FROM JSON_TABLE(jsonb '1', '$' COLUMNS (a int) NULL ON ERROR)", error.Syntax, "invalid ON ERROR behavior", "Only EMPTY [ ARRAY ] or ERROR is allowed in the top-level ON ERROR clause.", null);
    try fails("SELECT * FROM JSON_TABLE(jsonb '1', '$' COLUMNS (a int true on empty))", error.Syntax, "invalid ON EMPTY behavior for column \"a\"", "Only ERROR, NULL, or DEFAULT expression is allowed in ON EMPTY for scalar columns.", null);
    try fails("SELECT * FROM JSON_TABLE(jsonb '1', '$' COLUMNS (a int exists empty object on error))", error.Syntax, "invalid ON ERROR behavior for column \"a\"", "Only ERROR, TRUE, FALSE, or UNKNOWN is allowed in ON ERROR for EXISTS columns.", null);
    try fails("SELECT JSON_QUERY(jsonb '1', '$' TRUE ON ERROR)", error.Syntax, "invalid ON ERROR behavior", "Only ERROR, NULL, EMPTY ARRAY, EMPTY OBJECT, or DEFAULT expression is allowed in ON ERROR for JSON_QUERY().", null);
    try fails("SELECT JSON_EXISTS(jsonb '1', '$' DEFAULT 1 ON ERROR)", error.Syntax, "invalid ON ERROR behavior", "Only ERROR, TRUE, FALSE, or UNKNOWN is allowed in ON ERROR for JSON_EXISTS().", null);
    try fails("SELECT * FROM JSON_TABLE(jsonb '\"1.23\"', '$.a' as js2 COLUMNS (js2 int path '$'))", error.DuplicateAlias, "duplicate JSON_TABLE column or path name: js2", null, null);
    try fails("SELECT * FROM JSON_TABLE(jsonb '1', '$' COLUMNS (a int PATH '$.a' ERROR ON EMPTY)) jt", error.NoSqlJsonItem, "no SQL/JSON item found for specified path of column \"a\"", null, null);
    try fails("SELECT * FROM JSON_TABLE(jsonb '\"a\"', '$' COLUMNS (a float4 EXISTS PATH '$.a'))", error.TypeMismatch, "could not coerce ON ERROR expression (FALSE) to the RETURNING type", "invalid input syntax for type real: \"false\"", null);
    try fails("SELECT * FROM JSON_TABLE(jsonb '\"err\"', '$' COLUMNS (a int PATH '$' ERROR ON ERROR))", error.InvalidTextRepresentation, "invalid input syntax for type integer: \"err\"", null, null);
    // JSON constructors: RETURNING bytea, encodings, FORMAT JSON values, keys.
    try row("SELECT encode(JSON_OBJECT(RETURNING bytea), 'hex') AS value", "7b7d", .text);
    try row("SELECT encode(JSON_ARRAY(RETURNING bytea FORMAT JSON ENCODING UTF8), 'hex') AS value", "5b5d", .text);
    try row("SELECT encode(JSON_SERIALIZE('{ \"a\" : 1 } ' RETURNING bytea), 'hex') AS value", "7b20226122203a2031207d20", .text);
    try fails("SELECT JSON_OBJECT(RETURNING bytea FORMAT JSON ENCODING UTF16)", error.UnsupportedStatement, "unsupported JSON encoding", null, "Only UTF8 JSON encoding is supported.");
    try fails("SELECT JSON_ARRAY(RETURNING text FORMAT JSON ENCODING INVALID_ENCODING)", error.InvalidParameterValue, "unrecognized JSON encoding: invalid_encoding", null, null);
    try fails("SELECT JSON_OBJECT('foo': NULL::int FORMAT JSON)", error.TypeMismatch, "cannot use non-string types with explicit FORMAT JSON clause", null, null);
    try fails("SELECT JSON_OBJECT('foo': NULL::int FORMAT JSON ENCODING UTF8)", error.InvalidParameterValue, "JSON ENCODING clause is only allowed for bytea input type", null, null);
    try row("SELECT JSON_OBJECT('foo': NULL::json FORMAT JSON)::text AS value", "{\"foo\" : null}", .text);
    try fails("SELECT JSON_OBJECT(1: 1, '1': NULL WITH UNIQUE)", error.DuplicateJsonObjectKeyValue, "duplicate JSON object key value: \"1\"", null, null);
    try fails("SELECT JSON_OBJECT(1: 1, '1': NULL WITH UNIQUE RETURNING jsonb)", error.DuplicateJsonObjectKeyValue, "duplicate JSON object key value", null, null);
    try fails("SELECT JSON_OBJECTAGG(k: v WITH UNIQUE KEYS) FROM (VALUES (1, 1), (1, NULL), (2, 2)) foo(k, v)", error.DuplicateJsonObjectKeyValue, "duplicate JSON object key value: \"1\"", null, null);
    try db.execute("DROP DOMAIN jqd0", &result);
    try db.execute("DROP DOMAIN jqnn", &result);
    try db.execute("DROP DOMAIN jqc2", &result);
    // jsonb_populate_record_valid: field errors caught softly.
    try db.execute("CREATE TYPE jvc2 AS (a char(2))", &result);
    try db.execute("CREATE TYPE jvia AS (a int[])", &result);
    try row("SELECT jsonb_populate_record_valid(NULL::jvc2, '{\"a\": \"aaa\"}')::text AS value", "false", .text);
    try row("SELECT jsonb_populate_record_valid(NULL::jvc2, '{\"a\": \"aa\"}')::text AS value", "true", .text);
    try row("SELECT jsonb_populate_record_valid(NULL::jvia, '{\"a\": 43.2}')::text AS value", "false", .text);
    try row("SELECT jsonb_populate_record_valid(NULL::jvia, '{\"a\": [[1], [2, 3]]}')::text AS value", "false", .text);
    try row("SELECT jsonb_populate_record_valid(NULL::jdrec, '{\"i\": null}')::text AS value", "false", .text);
    try row("SELECT jsonb_populate_record_valid(NULL::jdrec, '{\"i\": 1}')::text AS value", "true", .text);
    try db.execute("DROP TYPE jvc2", &result);
    try db.execute("DROP TYPE jvia", &result);
    // `AS (column definition list)` with no alias.
    try row("SELECT x::text || coalesce(y::text, '-') AS value FROM json_populate_record(null::record, '{\"x\": 776}') AS (x int, y int)", "776-", .text);
    try row("SELECT count(*)::text AS value FROM jsonb_populate_recordset(null::record, '[]') AS (x int, y int)", "0", .text);
    try row("SELECT a || b AS value FROM jsonb_to_record('{\"a\": \"p\", \"b\": \"q\"}') AS (a text, b text)", "pq", .text);
    // A domain over a composite type as populate_record's base.
    try db.execute("CREATE TYPE jdpair AS (x int, y int)", &result);
    try db.execute("CREATE DOMAIN jdordered AS jdpair CHECK((VALUE).x <= (VALUE).y)", &result);
    try row("SELECT json_populate_record(null::jdordered, '{\"x\": 0, \"y\": 1}')::text AS value", "(0,1)", .text);
    try row("SELECT jsonb_populate_record(row(1,2)::jdordered, '{\"x\": 0}')::text AS value", "(0,2)", .text);
    try row("SELECT string_agg(r::text, ';') AS value FROM (SELECT json_populate_recordset(row(1,2)::jdordered, '[{\"x\": 0}, {\"y\": 3}]') AS r) s", "(0,2);(1,3)", .text);
    try fails("SELECT json_populate_record(row(1,2)::jdordered, '{\"x\": 1, \"y\": 0}')", error.CheckViolation, "value for domain jdordered violates check constraint \"jdordered_check\"", null, null);
    try db.execute("DROP DOMAIN jdordered", &result);
    try db.execute("DROP TYPE jdpair", &result);
    try db.execute("DROP TYPE jdrec", &result);
    try db.execute("DROP DOMAIN jdom_nn", &result);
    try db.execute("DROP DOMAIN jdom_a3", &result);
    try fails("SELECT jsonb_object_agg(NULL, '{\"a\":1}')", error.NullValueNotAllowed, "field name must not be null", null, null);
    try fails("SELECT json_object_agg(NULL, '{\"a\":1}')", error.NullValueNotAllowed, "null value not allowed for object key", null, null);
    // #> / #>> over any text[] expression; the operators' own functions.
    try row("SELECT ('{\"a\":{\"b\":[1,2]}}'::json #> ARRAY['a','b']) AS value", "[1,2]", .json);
    try row("SELECT ('{\"a\":{\"b\":[1,2]}}'::jsonb #>> ARRAY['a','b','1']) AS value", "2", .text);
    try row("SELECT jsonb_contains('{\"a\":1,\"b\":2}', '{\"a\":1}')::text AS value", "true", .text);
    try row("SELECT jsonb_contained('{\"a\":1}', '{\"a\":1,\"b\":2}')::text AS value", "true", .text);
    try row("SELECT jsonb_exists('{\"a\":1}', 'b')::text AS value", "false", .text);
    try row("SELECT jsonb_concat('[1]', '[2]') AS value", "[1, 2]", .jsonb);
    try row("SELECT jsonb_delete('{\"a\":1,\"b\":2}', 'a') AS value", "{\"b\": 2}", .jsonb);
    // json_object / jsonb_object over text arrays.
    try row("SELECT json_object('{a,1,b,NULL}') AS value", "{\"a\" : \"1\", \"b\" : null}", .json);
    try row("SELECT json_object('{a,b}', '{1,2}') AS value", "{\"a\" : \"1\", \"b\" : \"2\"}", .json);
    try row("SELECT jsonb_object('{{b,2},{a,1}}') AS value", "{\"a\": \"1\", \"b\": \"2\"}", .jsonb);
    try row("SELECT json_object('{}') AS value", "{}", .json);
    try fails("SELECT json_object('{a,b,c}')", error.ArraySubscriptError, "array must have even number of elements", null, null);
    try fails("SELECT json_object('{{a},{b}}')", error.ArraySubscriptError, "array must have two columns", null, null);
    try fails("SELECT json_object('{a,b}', '{1}')", error.ArraySubscriptError, "mismatched array dimensions", null, null);
    try fails("SELECT json_object('{a,NULL}', '{1,2}')", error.NullValueNotAllowed, "null value not allowed for object key", null, null);
    // json_strip_nulls, getdatabaseencoding.
    try row("SELECT json_strip_nulls('{\"a\":1,\"b\":null,\"c\":[2,null,3],\"d\":{\"e\":4,\"f\":null}}') AS value", "{\"a\":1,\"c\":[2,null,3],\"d\":{\"e\":4}}", .json);
    try row("SELECT json_strip_nulls('[1, null, {\"a\": null}]', true) AS value", "[1,{}]", .json);
    try row("SELECT getdatabaseencoding()::text AS value", "UTF8", .text);
    // VARIADIC build functions and their errors.
    try row("SELECT json_build_object(VARIADIC '{a,1,b,2}'::text[]) AS value", "{\"a\" : \"1\", \"b\" : \"2\"}", .json);
    try row("SELECT jsonb_build_array(VARIADIC '{1,2}'::int[]) AS value", "[1, 2]", .jsonb);
    try row("SELECT json_build_object(VARIADIC NULL::text[]) AS value", null, .json);
    try fails("SELECT json_build_object(1, 2, 3)", error.InvalidParameterValue, "argument list must have even number of elements", null, "The arguments of json_build_object() must consist of alternating keys and values.");
    try fails("SELECT jsonb_build_object(VARIADIC '{a,b,c}'::text[])", error.InvalidParameterValue, "argument list must have even number of elements", null, "The arguments of jsonb_build_object() must consist of alternating keys and values.");
    try fails("SELECT jsonb_build_object(NULL, 1)", error.InvalidParameterValue, "argument 1: key must not be null", null, null);
    try fails("SELECT json_build_object(NULL, 1)", error.NullValueNotAllowed, "null value not allowed for object key", null, null);
    try fails("SELECT json_build_object('{1}'::int[], 1)", error.InvalidParameterValue, "key value must be scalar, not array, composite, or json", null, null);
    // to_tsvector over JSON documents.
    try row("SELECT to_tsvector('simple', '{\"a\":\"aaa bbb\",\"b\":[\"ccc\"]}'::json)::text AS value", "'aaa':1 'bbb':2 'ccc':4", .text);
    try row("SELECT json_to_tsvector('simple', '{\"a\":\"x\",\"b\":12,\"c\":true}'::json, '[\"numeric\",\"boolean\"]')::text AS value", "'12':1 'true':3", .text);
    try row("SELECT jsonb_to_tsvector('simple', '{\"b\":\"x\",\"a\":12}'::jsonb, '\"key\"')::text AS value", "'a':1 'b':3", .text);
    try fails("SELECT json_to_tsvector('{}'::json, '\"foo\"')", error.InvalidParameterValue, "wrong flag in flag array: \"foo\"", null, "Possible values are: \"string\", \"numeric\", \"boolean\", \"key\", and \"all\".");
    // jsonb -> scalar casts.
    try row("SELECT ('12345.05'::jsonb::int4)::text AS value", "12345", .text);
    try row("SELECT ('true'::jsonb::bool)::text AS value", "true", .text);
    try row("SELECT ('null'::jsonb::int4)::text AS value", null, .text);
    try fails("SELECT '[]'::jsonb::bool", error.InvalidParameterValue, "cannot cast jsonb array to type boolean", null, null);
    try fails("SELECT '\"x\"'::jsonb::int2", error.InvalidParameterValue, "cannot cast jsonb string to type smallint", null, null);
    // jsonb modification errors.
    try fails("SELECT jsonb_array_length('{}')", error.InvalidParameterValue, "cannot get array length of a non-array", null, null);
    try fails("SELECT jsonb_array_length('1')", error.InvalidParameterValue, "cannot get array length of a scalar", null, null);
    try fails("SELECT jsonb_set('1', '{a}', '2')", error.InvalidParameterValue, "cannot set path in scalar", null, null);
    try fails("SELECT jsonb_insert('{\"a\":1}', '{a}', '2')", error.InvalidParameterValue, "cannot replace existing key", null, "Try using the function jsonb_set to replace key value.");
    try fails("SELECT jsonb_set('[1]', '{x}', '2')", error.InvalidTextRepresentation, "path element at position 1 is not an integer: \"x\"", null, null);
    try fails("SELECT '1'::jsonb - 'a'", error.InvalidParameterValue, "cannot delete from scalar", null, null);
    try fails("SELECT '{\"a\":1}'::jsonb - 0", error.InvalidParameterValue, "cannot delete from object using integer index", null, null);
    try fails("SELECT jsonb_set_lax('{\"a\":1}', '{a}', NULL, true, 'raise_exception')", error.NullValueNotAllowed, "JSON value must not be null", "Exception was raised because null_value_treatment is \"raise_exception\".", "To avoid, either change the null_value_treatment argument or ensure that an SQL NULL is not passed.");
    // Named arguments of the jsonpath functions.
    try row("SELECT jsonb_path_query_first('{\"a\":1}', 'strict $.b', silent => true) AS value", null, .jsonb);
    try row("SELECT jsonb_path_query_first('{\"a\":2}', '$.a ? (@ > $x)', vars => '{\"x\":1}') AS value", "2", .jsonb);
    // jsonpath input errors (jsonpath_scan.l / jsonpath_gram.y wording).
    try fails("SELECT '1a'::jsonpath", error.Syntax, "trailing junk after numeric literal at or near \"1a\" of jsonpath input", null, null);
    try fails("SELECT '1.type()'::jsonpath", error.Syntax, "trailing junk after numeric literal at or near \"1.t\" of jsonpath input", null, null);
    try fails("SELECT '0755'::jsonpath", error.Syntax, "syntax error at end of jsonpath input", null, null);
    try fails("SELECT '$ $'::jsonpath", error.Syntax, "syntax error at or near \"$\" of jsonpath input", null, null);
    try fails("SELECT 'last'::jsonpath", error.Syntax, "LAST is allowed only in array subscripts", null, null);
    try fails("SELECT '@ + 1'::jsonpath", error.Syntax, "@ is not allowed in root expressions", null, null);
    try fails("SELECT ''::jsonpath", error.Syntax, "invalid input syntax for type jsonpath: \"\"", null, null);
    try fails("SELECT '$ ? (@ like_regex \"p\" flag \"a\")'::jsonpath", error.Syntax, "invalid input syntax for type jsonpath", "Unrecognized flag character \"a\" in LIKE_REGEX predicate.", null);
    try fails("SELECT '$ ? (@ like_regex \"p\" flag \"x\")'::jsonpath", error.UnsupportedStatement, "XQuery \"x\" flag (expanded regular expressions) is not implemented", null, null);
    try row("SELECT ('1.2e3'::jsonpath)::text AS value", "1200", .text);
    // JSON() and json input diagnostics.
    try row("SELECT JSON('{\"a\" : 1}') AS value", "{\"a\" : 1}", .json);
    try fails("SELECT JSON('{\"a\":1,\"a\":2}' WITH UNIQUE KEYS)", error.DuplicateJsonObjectKeyValue, "duplicate JSON object key value", null, null);
    try fails("SELECT JSON('1' FORMAT JSON ENCODING UTF8)", error.InvalidParameterValue, "JSON ENCODING clause is only allowed for bytea input type", null, null);
    try fails("SELECT '{\"a\":1,}'::json", error.InvalidTextRepresentation, "invalid input syntax for type json", "Expected string, but found \"}\".", null);
    // A mutable index expression.
    try fails("CREATE INDEX docs_random ON docs ((random() > 0.5))", error.InvalidObjectDefinition, "functions in index expression must be marked IMMUTABLE", null, null);
}
