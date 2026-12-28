//! Date. Times are milliseconds since 1970 in UTC; the host says how far
//! local time is ahead.
const std = @import("std");
const val = @import("value.sig");
const strings = @import("strings.sig");
const object = @import("object.sig");
const b = @import("builtins.sig");
const vm_mod = @import("vm.sig");
const Vm = vm_mod.Vm;
const Error = vm_mod.Error;
const Value = val.Value;
const Object = val.Object;
const arg = b.arg;
const day_ms = 86400000;
const nan = std.math.nan(f64);

const days = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// Year, month from 0, day, hour, minute, second, ms, weekday.
const Parts = [8]f64;

fn daysOf(y0: f64, m0: f64) f64 {
    // Days from 1970 to the first of a month.
    const y1 = y0 + @floor(m0 / 12);
    const m = @mod(m0, 12);
    if (!(@abs(y1) < 400000)) return nan;
    const y: i64 = @as(i64, @intFromFloat(y1)) - @intFromBool(m < 2);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @mod(@as(i64, @intFromFloat(m)) + 10, 12);
    const doy = @divFloor(153 * mp + 2, 5);
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return @floatFromInt(era * 146097 + doe - 719468);
}
fn make(p: [7]f64) f64 {
    for (p) |x| if (!std.math.isFinite(x)) return nan;
    const t = (daysOf(p[0], p[1]) + p[2] - 1) * day_ms + p[3] * 3600000 + p[4] * 60000 + p[5] * 1000 + p[6];
    return clip(t);
}
fn clip(t: f64) f64 {
    return if (@abs(t) <= 8.64e15) @trunc(t) + 0 else nan;
}
fn split(t: f64) Parts {
    if (t != t) return @splat(nan);
    const d = @floor(t / day_ms);
    const ms: i64 = @intFromFloat(t - d * day_ms);
    const z = @as(i64, @intFromFloat(d)) + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const m = @mod(mp + 2, 12);
    const y = yoe + era * 400 + @intFromBool(m < 2);
    const f = struct {
        fn f(x: i64) f64 {
            return @floatFromInt(x);
        }
    }.f;
    return .{ f(y), f(m), f(doy - @divFloor(153 * mp + 2, 5) + 1), f(@divFloor(ms, 3600000)), f(@mod(@divFloor(ms, 60000), 60)), f(@mod(@divFloor(ms, 1000), 60)), f(@mod(ms, 1000)), f(@mod(z - 719468 + 4, 7)) };
}
fn offset(vm: *Vm, t: f64) f64 {
    return if (t != t) 0 else @floatFromInt(vm.host.offset(vm.host.ctx, t));
}
fn local(vm: *Vm, t: f64) f64 {
    return t + offset(vm, t) * 60000;
}
fn utc(vm: *Vm, t: f64) f64 {
    // The offset that holds at that local time.
    const guess = t - offset(vm, t) * 60000;
    return t - offset(vm, guess) * 60000;
}

/// ISO dates, and those that toString and people write.
pub fn parse(vm: *Vm, c: val.Chars) f64 {
    var buf: [100]u8 = undefined;
    if (c.len() == 0 or c.len() > buf.len) return nan;
    for (0..c.len()) |i| buf[i] = if (c.at(i) < 128) @intCast(c.at(i)) else ' ';
    const s = std.mem.trim(u8, buf[0..c.len()], " ");
    return parseIso(vm, s) orelse parseLoose(vm, s) orelse nan;
}
fn digits(s: []const u8, i: *usize, n: usize) ?f64 {
    if (i.* + n > s.len) return null;
    var x: f64 = 0;
    for (s[i.*..][0..n]) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
        x = x * 10 + @as(f64, @floatFromInt(ch - '0'));
    }
    i.* += n;
    return x;
}
fn parseIso(vm: *Vm, s: []const u8) ?f64 {
    var i: usize = 0;
    var p = [7]f64{ 0, 0, 1, 0, 0, 0, 0 };
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        i = 1;
        p[0] = digits(s, &i, 6) orelse return null;
        if (s[0] == '-') p[0] = -p[0];
    } else p[0] = digits(s, &i, 4) orelse return null;
    if (i < s.len and s[i] == '-') {
        i += 1;
        p[1] = (digits(s, &i, 2) orelse return null) - 1;
        if (p[1] < 0 or p[1] > 11) return nan;
        if (i < s.len and s[i] == '-') {
            i += 1;
            p[2] = digits(s, &i, 2) orelse return null;
            if (p[2] < 1 or p[2] > 31) return nan;
        }
    }
    if (i == s.len) return make(p);
    if (s[i] != 'T' and s[i] != 't' and s[i] != ' ') return null;
    i += 1;
    p[3] = digits(s, &i, 2) orelse return null;
    if (i >= s.len or s[i] != ':') return null;
    i += 1;
    p[4] = digits(s, &i, 2) orelse return null;
    if (i < s.len and s[i] == ':') {
        i += 1;
        p[5] = digits(s, &i, 2) orelse return null;
        if (i < s.len and (s[i] == '.' or s[i] == ',')) {
            i += 1;
            var scale: f64 = 100;
            while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
                p[6] += @as(f64, @floatFromInt(s[i] - '0')) * scale;
                scale /= 10;
            }
            p[6] = @floor(p[6] + 1e-6);
        }
    }
    if (p[3] > 24 or p[4] > 59 or p[5] > 59 or (p[3] == 24 and p[4] + p[5] + p[6] > 0)) return nan;
    if (i == s.len) return utc(vm, make(p));
    if (s[i] == 'Z' or s[i] == 'z') return if (i + 1 == s.len) make(p) else null;
    if (s[i] != '+' and s[i] != '-') return null;
    const sign: f64 = if (s[i] == '-') -1 else 1;
    i += 1;
    const h = digits(s, &i, 2) orelse return null;
    if (i < s.len and s[i] == ':') i += 1;
    const m = digits(s, &i, 2) orelse 0;
    return if (i == s.len) make(p) - sign * (h * 60 + m) * 60000 else null;
}
fn parseLoose(vm: *Vm, s: []const u8) ?f64 {
    var nums: [3]f64 = undefined;
    var n: usize = 0;
    var month: f64 = -1;
    var p = [7]f64{ 0, 0, 1, 0, 0, 0, 0 };
    var zone: ?f64 = null;
    var year_first = false;
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        if (std.ascii.isDigit(ch)) {
            const from = i;
            var x: f64 = 0;
            while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) x = x * 10 + @as(f64, @floatFromInt(s[i] - '0'));
            if (i < s.len and s[i] == ':') {
                p[3] = x;
                var k: usize = 4;
                while (i < s.len and s[i] == ':' and k < 6) : (k += 1) {
                    i += 1;
                    x = 0;
                    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) x = x * 10 + @as(f64, @floatFromInt(s[i] - '0'));
                    p[k] = x;
                }
                if (i < s.len and s[i] == '.') {
                    i += 1;
                    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
                }
                continue;
            }
            if (n == 3) return null;
            if (n == 0 and i - from == 4) year_first = true;
            nums[n] = x;
            n += 1;
        } else if (std.ascii.isAlphabetic(ch)) {
            const from = i;
            while (i < s.len and std.ascii.isAlphabetic(s[i])) i += 1;
            const w = s[from..i];
            if (std.ascii.eqlIgnoreCase(w, "am")) {
                if (p[3] == 12) p[3] = 0;
            } else if (std.ascii.eqlIgnoreCase(w, "pm")) {
                if (p[3] < 12) p[3] += 12;
            } else if (std.ascii.eqlIgnoreCase(w, "gmt") or std.ascii.eqlIgnoreCase(w, "utc") or std.ascii.eqlIgnoreCase(w, "z")) {
                zone = 0;
            } else if (w.len >= 3) {
                for (months, 0..) |m, k| if (std.ascii.eqlIgnoreCase(w[0..3], m)) {
                    month = @floatFromInt(k);
                };
                const known = month >= 0 or for (days) |d| {
                    if (std.ascii.eqlIgnoreCase(w[0..3], d)) break true;
                } else false;
                if (!known) return null;
            } else if (!std.ascii.eqlIgnoreCase(w, "st") and !std.ascii.eqlIgnoreCase(w, "nd") and !std.ascii.eqlIgnoreCase(w, "rd") and !std.ascii.eqlIgnoreCase(w, "th") and !std.ascii.eqlIgnoreCase(w, "t")) return null;
        } else if ((ch == '+' or ch == '-') and (zone != null or p[3] > 0) and i + 2 < s.len and std.ascii.isDigit(s[i + 1])) {
            const sign: f64 = if (ch == '-') -1 else 1;
            i += 1;
            const h = digits(s, &i, 2) orelse return null;
            if (i < s.len and s[i] == ':') i += 1;
            zone = sign * (h * 60 + (digits(s, &i, 2) orelse 0));
        } else if (ch == '(') {
            while (i < s.len and s[i] != ')') i += 1;
            i += 1;
        } else i += 1;
    }
    if (month >= 0) {
        if (n < 1) return null;
        p[1] = month;
        if (n == 1) {
            // "March 2024", or "March 7" in 2001 as others do.
            if (nums[0] > 31) p[0] = nums[0] else {
                p[0] = 2001;
                p[2] = nums[0];
            }
        } else if (nums[0] > 31) {
            p[0] = nums[0];
            p[2] = nums[1];
        } else {
            p[2] = nums[0];
            p[0] = nums[1];
        }
    } else {
        if (n < 3) return null;
        if (year_first) {
            p[0] = nums[0];
            p[1] = nums[1] - 1;
            p[2] = nums[2];
        } else {
            p[1] = nums[0] - 1;
            p[2] = nums[1];
            p[0] = nums[2];
        }
    }
    if (p[0] < 50) p[0] += 2000 else if (p[0] < 100) p[0] += 1900;
    if (p[1] < 0 or p[1] > 11 or p[2] < 1 or p[2] > 31 or p[3] > 24) return nan;
    const t = make(p);
    return if (zone) |z| t - z * 60000 else utc(vm, t);
}

fn of(vm: *Vm, this: Value) Error!*Object {
    return this.as(.date) orelse vm.throw(.TypeError, "this is not a Date object.", .{});
}
fn timeOf(o: *Object) f64 {
    return o.d.boxed.v.asNum();
}
fn now(vm: *Vm, _: Value, _: []const Value) Error!Value {
    return Value.num(@floor(vm.host.now(vm.host.ctx)));
}
fn parts(vm: *Vm, args: []const Value) Error!f64 {
    var p = [7]f64{ nan, 0, 1, 0, 0, 0, 0 };
    for (args[0..@min(7, args.len)], 0..) |a, i| p[i] = @trunc(try vm.toNumber(a));
    if (p[0] >= 0 and p[0] <= 99) p[0] += 1900;
    return make(p);
}
fn create(vm: *Vm, _: Value, args: []const Value) Error!Value {
    const nt = vm.nt;
    if (nt.isUndef()) return Value.str(try text(vm, vm.host.now(vm.host.ctx), .toString));
    const t = if (args.len == 0) @floor(vm.host.now(vm.host.ctx)) else if (args.len > 1) utc(vm, try parts(vm, args)) else blk: {
        if (args[0].as(.date)) |d| break :blk timeOf(d);
        const v = try vm.toPrimitive(args[0], .default);
        if (v.isString()) break :blk parse(vm, (try vm.text(v)).chars());
        break :blk clip(try vm.toNumber(v));
    };
    const o = try vm.newOf(.date, try vm.protoFor(nt, vm.proto.date));
    o.d.boxed.v = Value.num(clip(t));
    return Value.obj(o);
}
fn parseText(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.num(parse(vm, (try vm.text(arg(args, 0))).chars()));
}
fn makeUtc(vm: *Vm, _: Value, args: []const Value) Error!Value {
    return Value.num(try parts(vm, args));
}
const Get = enum { getFullYear, getMonth, getDate, getHours, getMinutes, getSeconds, getMilliseconds, getDay, getUTCFullYear, getUTCMonth, getUTCDate, getUTCHours, getUTCMinutes, getUTCSeconds, getUTCMilliseconds, getUTCDay };
fn get(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const k = vm.callee.d.native.magic;
    const t = timeOf(try of(vm, this));
    return Value.num(split(if (k < 8) local(vm, t) else t)[k % 8]);
}
const Set = enum { setFullYear, setMonth, setDate, setHours, setMinutes, setSeconds, setMilliseconds, _seven, setUTCFullYear, setUTCMonth, setUTCDate, setUTCHours, setUTCMinutes, setUTCSeconds, setUTCMilliseconds };
fn set(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const k = vm.callee.d.native.magic;
    const o = try of(vm, this);
    const t = timeOf(o);
    const first = k % 8;
    const p = split(if (first == 0 and t != t) 0 else if (k < 8) local(vm, t) else t);
    const most: usize = if (first < 3) 3 else 7;
    var q: [7]f64 = p[0..7].*;
    if (args.len == 0) q[first] = nan;
    for (args, first..) |a, i| {
        const x = @trunc(try vm.toNumber(a));
        if (i < most) q[i] = x;
    }
    if (t != t and first != 0) return Value.nan;
    const r = make(q);
    o.d.boxed.v = Value.num(if (k < 8) utc(vm, r) else r);
    return o.d.boxed.v;
}
fn setYear(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try of(vm, this);
    const t = timeOf(o);
    const y = @trunc(try vm.toNumber(arg(args, 0)));
    const p = split(if (t != t) 0 else local(vm, t));
    var q: [7]f64 = p[0..7].*;
    q[0] = if (y >= 0 and y <= 99) y + 1900 else y;
    o.d.boxed.v = Value.num(if (y != y) nan else utc(vm, make(q)));
    return o.d.boxed.v;
}
fn getTime(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return (try of(vm, this)).d.boxed.v;
}
fn setTime(vm: *Vm, this: Value, args: []const Value) Error!Value {
    const o = try of(vm, this);
    o.d.boxed.v = Value.num(clip(try vm.toNumber(arg(args, 0))));
    return o.d.boxed.v;
}
fn getYear(vm: *Vm, this: Value, _: []const Value) Error!Value {
    return Value.num(split(local(vm, timeOf(try of(vm, this))))[0] - 1900);
}
fn zoneOffset(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const t = timeOf(try of(vm, this));
    return if (t != t) Value.nan else Value.num(-offset(vm, t) + 0);
}
const Text = enum { toString, toDateString, toTimeString, toUTCString, toGMTString, toISOString };
fn text(vm: *Vm, t: f64, kind: Text) Error!*val.String {
    if (t != t) {
        if (kind == .toISOString) return vm.throw(.RangeError, "Invalid time value", .{});
        return strings.latin(vm, "Invalid Date");
    }
    const at_utc = @intFromEnum(kind) >= 3;
    const p = split(if (at_utc) t else local(vm, t));
    var n: [8]u32 = undefined;
    for (p[1..], n[1..]) |x, *y| y.* = @intFromFloat(x);
    const y: i32 = @intFromFloat(p[0]);
    var yb: [12]u8 = undefined;
    const ys = std.fmt.bufPrint(&yb, "{s}{d:0>4}", .{ if (y < 0) "-" else "", @abs(y) }) catch "";
    var out: [90]u8 = undefined;
    const off: i32 = @intFromFloat(offset(vm, t));
    const day = days[n[7]];
    const month = months[n[1]];
    const s = switch (kind) {
        .toISOString => if (y >= 0 and y <= 9999)
            std.fmt.bufPrint(&out, "{s}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{ ys, n[1] + 1, n[2], n[3], n[4], n[5], n[6] })
        else
            std.fmt.bufPrint(&out, "{s}{d:0>6}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{ if (y < 0) "-" else "+", @abs(y), n[1] + 1, n[2], n[3], n[4], n[5], n[6] }),
        .toUTCString, .toGMTString => std.fmt.bufPrint(&out, "{s}, {d:0>2} {s} {s} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{ day, n[2], month, ys, n[3], n[4], n[5] }),
        .toDateString => std.fmt.bufPrint(&out, "{s} {s} {d:0>2} {s}", .{ day, month, n[2], ys }),
        else => blk: {
            const a = @abs(off);
            const sign: []const u8 = if (off < 0) "-" else "+";
            break :blk if (kind == .toString)
                std.fmt.bufPrint(&out, "{s} {s} {d:0>2} {s} {d:0>2}:{d:0>2}:{d:0>2} GMT{s}{d:0>2}{d:0>2}", .{ day, month, n[2], ys, n[3], n[4], n[5], sign, a / 60, a % 60 })
            else
                std.fmt.bufPrint(&out, "{d:0>2}:{d:0>2}:{d:0>2} GMT{s}{d:0>2}{d:0>2}", .{ n[3], n[4], n[5], sign, a / 60, a % 60 });
        },
    } catch "";
    return strings.latin(vm, s);
}
fn textOf(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const kind: Text = @enumFromInt(vm.callee.d.native.magic);
    return Value.str(try text(vm, timeOf(try of(vm, this)), kind));
}
fn toJson(vm: *Vm, this: Value, _: []const Value) Error!Value {
    const v = try vm.toPrimitive(this, .number);
    if (v.isNumber() and !std.math.isFinite(v.asNum())) return Value.nil;
    return vm.invoke(this, "toISOString", &.{});
}
fn toPrimitive(vm: *Vm, this: Value, args: []const Value) Error!Value {
    if (!this.isObject()) return vm.throw(.TypeError, "Date.prototype[Symbol.toPrimitive] called on a non-object", .{});
    const hint = if (arg(args, 0).isString()) (try vm.text(args[0])).chars() else val.Chars{ .a = "" };
    const number = hint.is("number");
    if (!number and !hint.is("string") and !hint.is("default")) return vm.throw(.TypeError, "Invalid hint", .{});
    const order = if (number) [_][]const u8{ "valueOf", "toString" } else [_][]const u8{ "toString", "valueOf" };
    for (order) |n| {
        const f = try vm.getName(this, n);
        if (!f.isCallable()) continue;
        const r = try vm.call(f, this, &.{});
        if (!r.isObject()) return r;
    }
    return vm.throw(.TypeError, "Cannot convert object to primitive value", .{});
}
pub fn install(vm: *Vm) Error!void {
    const p = vm.proto.date;
    const c = try b.constructor(vm, "Date", create, 7, p);
    try b.methods(vm, c, &.{ .{ "now", now, 0 }, .{ "parse", parseText, 1 }, .{ "UTC", makeUtc, 7 } });
    try b.family(vm, p, get, Get, 0);
    try b.family(vm, p, set, Set, 1);
    _ = try object.delete(vm, p, try vm.key("_seven"), false);
    inline for (.{ .{ 3, "FullYear" }, .{ 2, "Month" }, .{ 4, "Hours" }, .{ 3, "Minutes" }, .{ 2, "Seconds" } }) |x| {
        inline for (.{ "set", "setUTC" }) |g| (try vm.getName(Value.obj(p), g ++ x[1])).asObj().d.native.len = x[0];
    }
    try vm.method(p, "setYear", setYear, 1);
    try b.family(vm, p, textOf, Text, 0);
    try b.methods(vm, p, &.{ .{ "getTime", getTime, 0 }, .{ "valueOf", getTime, 0 }, .{ "setTime", setTime, 1 }, .{ "getYear", getYear, 0 }, .{ "getTimezoneOffset", zoneOffset, 0 }, .{ "toJSON", toJson, 1 } });
    try object.set(vm, p, Value.sym(vm.sym.toPrimitive), Value.obj(try vm.native("[Symbol.toPrimitive]", toPrimitive, 1)), .{ .writable = false, .enumerable = false });
    try vm.setHidden(p, "toGMTString", try vm.getName(Value.obj(p), "toUTCString"));
}
