const std = @import("std");
const sql = @import("sql");
const registry = @import("database_registry");
const TestStore = struct { value: u32 };
const Registry = registry.Registry(TestStore, 12);

fn ownerOnly(_: ?*anyopaque, principal: u32, db: Registry.Metadata) bool {
    return principal == db.owner;
}

fn admit(principal: u32) Registry.Admission {
    return .{ .principal = principal, .allowed = &ownerOnly };
}

fn clusterGrammar() !void {
    const Raw = sql.Database(.{ .tables = 1, .columns = 2, .rows_per_table = 2 });
    const ordinary = (try Raw.parseDatabaseCommand("/* owned */ CREATE DATABASE MyDB;", .{})).?.create;
    try std.testing.expectEqualStrings("mydb", ordinary.name.slice());
    try std.testing.expect(ordinary.template == null);
    const drop = (try Raw.parseDatabaseCommand("DROP DATABASE IF EXISTS \"Two\"\"Words\"", .{})).?.drop;
    try std.testing.expect(drop.if_exists);
    try std.testing.expectEqualStrings("Two\"Words", drop.name.slice());
    try std.testing.expect((try Raw.parseDatabaseCommand("DROP TABLE data", .{})) == null);
    try std.testing.expect((try Raw.parseDatabaseCommand("CREATE DATABASE alpha", .{ .dialect = .mysql })) == null);
    try std.testing.expect((try Raw.parseDatabaseCommand("CREATE DATABASE alpha", .{ .mode = .legacy_alpha })) == null);
    try std.testing.expectError(error.Syntax, Raw.parseDatabaseCommand("CREATE DATABASE alpha; SELECT 1", .{}));
    try std.testing.expectError(error.Syntax, Raw.parseDatabaseCommand("DROP DATABASE IF alpha", .{}));
    const owned = (try Raw.parseDatabaseCommand("CREATE DATABASE alpha OWNER = bob TABLESPACE = DEFAULT CONNECTION LIMIT -1 ALLOW_CONNECTIONS off IS_TEMPLATE = 'on'", .{})).?.create;
    try std.testing.expectEqualStrings("bob", owned.owner.?.slice());
    try std.testing.expect(owned.tablespace == null and owned.connection_limit == -1 and !owned.allow_connections and owned.is_template);
    try std.testing.expect((try Raw.parseDatabaseCommand("CREATE DATABASE alpha CONNECTION_LIMIT 12", .{})).?.create.connection_limit == 12);
    try std.testing.expectError(error.InvalidParameterValue, Raw.parseDatabaseCommand("CREATE DATABASE alpha CONNECTION LIMIT -2", .{}));
    const pristine = (try Raw.parseDatabaseCommand("CREATE DATABASE \"Archive Child\" WITH TEMPLATE = template0 ENCODING = 'UTF8' LOCALE_PROVIDER = libc LOCALE = 'C'", .{})).?.create;
    try std.testing.expectEqualStrings("Archive Child", pristine.name.slice());
    try std.testing.expectEqualStrings("template0", pristine.template.?.slice());
    const template = (try Raw.parseDatabaseCommand("CREATE DATABASE alpha TEMPLATE 'Sales Model'", .{})).?.create.template.?;
    try std.testing.expectEqualStrings("Sales Model", template.slice());
    // ALTER DATABASE is an ordinary catalog change of the engine.
    try std.testing.expect((try Raw.parseDatabaseCommand("ALTER DATABASE \"Archive Child\" OWNER TO \"ramsql\"", .{})) == null);
    try std.testing.expectError(error.Syntax, Raw.parseDatabaseCommand("CREATE DATABASE alpha TEMPLATE template1 TEMPLATE template0", .{}));
    try std.testing.expectError(error.UnsupportedStatement, Raw.parseDatabaseCommand("CREATE DATABASE alpha ENCODING 'LATIN1'", .{}));
    try std.testing.expectError(error.Syntax, Raw.parseDatabaseCommand("CREATE DATABASE alpha ENCODING 'UTF8' ENCODING 6", .{}));
}

pub fn main() !void {
    try clusterGrammar();
    var entries: [2]Registry.Entry = undefined;
    var tokens: [2]Registry.LeaseEntry = undefined;
    var cluster = Registry.init(&entries, &tokens);
    var alpha: TestStore = .{ .value = 10 };
    var beta: TestStore = .{ .value = 20 };
    const old = try cluster.reserve("alpha", 5, 10);
    try std.testing.expect(cluster.lookup("alpha") == null);
    try std.testing.expectError(error.AdmissionDenied, cluster.attach("alpha", admit(0)));
    try std.testing.expectError(error.DatabaseNotFound, cluster.attach("alpha", admit(10)));
    try std.testing.expectError(error.DuplicateDatabase, cluster.reserve("alpha", 6, 10));
    try std.testing.expectError(error.StoreNotStaged, cluster.publish(old));
    try cluster.stageStore(old, &alpha);
    try std.testing.expect(cluster.lookup("alpha") == null);
    try cluster.publish(old);
    const other = try cluster.reserve("beta", 6, 11);
    try std.testing.expectError(error.StoreAlreadyRegistered, cluster.stageStore(other, &alpha));
    try cluster.stageStore(other, &beta);
    try cluster.publish(other);
    try std.testing.expectEqual(@as(u32, 5), cluster.lookup("alpha").?.oid);
    try std.testing.expectError(error.AdmissionDenied, cluster.attach("alpha", admit(11)));
    const first = try cluster.attach("alpha", admit(10));
    try std.testing.expectEqual(@as(usize, 1), cluster.lookup("alpha").?.clients);
    const second = try cluster.attach("beta", admit(11));
    try std.testing.expectEqual(@as(u32, 10), first.store.value);
    try std.testing.expectEqual(@as(u32, 20), second.store.value);
    try std.testing.expectError(error.DatabaseBusy, cluster.beginDrop(old));
    try std.testing.expectError(error.LeaseCapacity, cluster.attach("alpha", admit(10)));
    try cluster.release(first.lease);
    const replacement = try cluster.attach("alpha", admit(10));
    try std.testing.expectError(error.StaleLease, cluster.release(first.lease));
    try std.testing.expectError(error.DatabaseBusy, cluster.beginDrop(old));
    try cluster.release(replacement.lease);
    try cluster.beginDrop(old);
    try std.testing.expect(cluster.lookup("alpha") == null);
    try std.testing.expectError(error.DatabaseNotFound, cluster.attach("alpha", admit(10)));
    try cluster.cancelDrop(old);
    try std.testing.expectEqual(@as(u32, 5), cluster.lookup("alpha").?.oid);
    try cluster.beginDrop(old);
    try std.testing.expectEqual(&alpha, try cluster.finishDrop(old));
    try std.testing.expectError(error.StaleDatabase, cluster.finishDrop(old));
    try std.testing.expectError(error.InvalidDatabaseIdentity, cluster.reserve("alpha", 5, 10));
    const newer = try cluster.reserve("alpha", 7, 10);
    try std.testing.expect(old.index == newer.index and old.generation != newer.generation);
    try std.testing.expectError(error.StaleDatabase, cluster.stageStore(old, &alpha));
    try cluster.stageStore(newer, &alpha);
    try std.testing.expectEqual(&alpha, (try cluster.abortReservation(newer)).?);
    try std.testing.expectError(error.InvalidDatabaseIdentity, cluster.reserve("alpha", 7, 10));
    try std.testing.expectError(error.InvalidDatabaseName, cluster.reserve("bad\x00name", 8, 10));
    try std.testing.expectError(error.InvalidDatabaseName, cluster.reserve("bad\xff", 8, 10));
    try cluster.release(second.lease);
    std.debug.print("PASS database registry: route, ownership, quiescence and stale handles\n", .{});
}
